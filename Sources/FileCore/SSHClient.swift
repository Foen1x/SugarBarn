import Foundation

public struct SSHLaunchOptions: Sendable {
    public var knownHosts: URL?
    public var acceptNewHostThroughAskPass: Bool
    public var askPassExecutable: URL?
    public var askPassSocket: String?
    public var controlSocket: URL?
    public var resolvedEndpoint: SSHResolvedEndpoint?
    public var configurationFile: URL?
    public var proxy: SSHProxyRoute?

    public init(knownHosts: URL? = nil, acceptNewHostThroughAskPass: Bool = false, askPassExecutable: URL? = nil,
                askPassSocket: String? = nil, controlSocket: URL? = nil, resolvedEndpoint: SSHResolvedEndpoint? = nil,
                configurationFile: URL? = nil, proxy: SSHProxyRoute? = nil) {
        self.knownHosts = knownHosts
        self.acceptNewHostThroughAskPass = acceptNewHostThroughAskPass
        self.askPassExecutable = askPassExecutable
        self.askPassSocket = askPassSocket
        self.controlSocket = controlSocket
        self.resolvedEndpoint = resolvedEndpoint
        self.configurationFile = configurationFile
        self.proxy = proxy
    }
}

public struct SSHProbe: Sendable {
    public struct Capability: Sendable {
        public let available: Bool
        public let detail: String

        init(_ available: Bool, _ detail: String) {
            self.available = available
            self.detail = detail
        }
    }

    public let endpoint: SSHResolvedEndpoint
    public let login: Capability
    public let sftp: Capability
    public let root: Capability
    public let home: RemotePath?
    public let extensions: [String: String]
}

public extension SSHConnection {
    func probe(root: RemotePath?, options: SSHLaunchOptions = .init(), cancel: CancellationFlag) throws -> SSHProbe {
        let endpoint = try options.resolvedEndpoint ?? resolve(configurationFile: options.configurationFile, cancel: cancel)
        let login: SSHProbe.Capability
        do { login = try testShell(options: options, cancel: cancel) }
        catch is CancellationError { throw CancellationError() }
        catch { login = SSHProbe.Capability(false, error.localizedDescription) }
        var client: SFTPClient?
        var sftp: SSHProbe.Capability
        do {
            client = try connectSFTP(options: options, cancel: cancel)
            sftp = SSHProbe.Capability(false, "已连接 SFTP，尚未确认目录读取权限。")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            sftp = SSHProbe.Capability(false, "无法列目录（SFTP） · " + error.localizedDescription)
        }
        defer { client?.close() }
        let home = client.flatMap { try? $0.home(cancel: cancel) }
        let access: SSHProbe.Capability
        if let client, let folder = root ?? home {
            do {
                try client.checkDirectory(folder, cancel: cancel)
                access = SSHProbe.Capability(true, folder.absolute)
            } catch is CancellationError {
                throw CancellationError()
            } catch let issue as SFTPStatus where issue.code == 2 {
                access = SSHProbe.Capability(false, "目录不存在 · \(folder.absolute)")
            } catch let issue as SFTPStatus where issue.code == 3 {
                access = SSHProbe.Capability(false, "无读取权限 · \(folder.absolute)")
            } catch {
                access = SSHProbe.Capability(false, error.localizedDescription)
            }
        } else {
            access = SSHProbe.Capability(false, client == nil ? "无法通过 SFTP 检查目录。" : "服务器未返回默认目录。")
        }
        if let client {
            if access.available {
                sftp = SSHProbe.Capability(true, "可通过 SFTP 浏览")
            } else if let home, root != home {
                do {
                    try client.checkDirectory(home, cancel: cancel)
                    sftp = SSHProbe.Capability(true, "可通过 SFTP 浏览登录目录")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    sftp = SSHProbe.Capability(false, "已连接 SFTP，无法列目录 · " + error.localizedDescription)
                }
            } else {
                sftp = SSHProbe.Capability(false, "已连接 SFTP，无法列目录 · " + access.detail)
            }
        }
        try cancel.check()
        let shell = !login.available && client != nil
            ? SSHProbe.Capability(false, "SSH 认证成功，Shell 不可用 · " + login.detail)
            : login
        return SSHProbe(endpoint: endpoint, login: shell, sftp: sftp, root: access, home: home, extensions: client?.extensions ?? [:])
    }

    func connectSFTP(options: SSHLaunchOptions = .init(), cancel: CancellationFlag) throws -> SFTPClient {
        try SFTPClient(arguments: launchArguments(options: options, intent: .sftp), environment: launchEnvironment(options),
                       cancel: cancel)
    }

    func sftpArguments(options: SSHLaunchOptions) throws -> [String] { try launchArguments(options: options, intent: .sftp) }

    func testShell(options: SSHLaunchOptions = .init(), requirePTY: Bool = false, cancel: CancellationFlag) throws -> SSHProbe.Capability {
        let marker = "macosplorer-login-" + UUID().uuidString.lowercased()
        let command = "printf '%s' " + marker
        let result = try CommandExecution.run(OpenSSH.executable, arguments: launchArguments(options: options,
            intent: requirePTY ? .terminal(command) : .command(command)), environment: launchEnvironment(options), timeout: 20, cancel: cancel)
        let messages = result.error + result.output
        let missingTTY = requirePTY && String(decoding: messages, as: UTF8.self).contains("PTY allocation request failed")
        if !missingTTY, result.code == 0, String(decoding: result.output, as: UTF8.self).contains(marker) {
            return SSHProbe.Capability(true, "SSH 登录成功")
        }
        return SSHProbe.Capability(false, OpenSSH.diagnostic(messages, fallback: "服务器未开放交互 shell。"))
    }

    func launchEnvironment(_ options: SSHLaunchOptions) -> [String: String] {
        var environment = OpenSSH.environment
        if let helper = options.askPassExecutable, let socket = options.askPassSocket {
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["SSH_ASKPASS"] = helper.path
            environment["MACOSPLORER_ASKPASS_SOCKET"] = socket
        }
        return environment
    }

    func terminalArguments(at directory: RemotePath, options: SSHLaunchOptions) throws -> [String] {
        try launchArguments(options: options, intent: .terminal(RemoteTerminalBootstrap.command(directory: directory)))
    }

    func transferLegacySCP(local: URL, remote: RemotePath, uploading: Bool, options: SSHLaunchOptions,
                           cancel: CancellationFlag) throws {
        guard permitsLegacySCP else { throw FileProblem("此连接未启用旧 SCP 已知路径传输。") }
        let host = try destination()
        let destination = (host.contains(":") ? "[\(host)]" : host) + ":" + TerminalQuoting.word(remote.absolute)
        let staging: URL?
        if uploading { staging = nil }
        else {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Macosplorer-SCP-incoming-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            staging = directory
        }
        defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
        // The legacy client's filename matcher interprets the shell-escaped operand as a pattern.
        // Receive into a private directory and check the actual filename before moving it out.
        let arguments = (uploading ? ["-O"] : ["-O", "-T"]) + (try commonArguments(options: options)) + ["--"]
            + (uploading ? [local.path, destination] : [destination, staging!.path])
        let result = try CommandExecution.run(URL(fileURLWithPath: "/usr/bin/scp"), arguments: arguments,
                                              environment: launchEnvironment(options), timeout: 3600, cancel: cancel)
        guard result.code == 0 else { throw FileProblem(OpenSSH.diagnostic(result.error, fallback: "旧 SCP 传输失败。")) }
        if let staging {
            let names = try FileManager.default.contentsOfDirectory(atPath: staging.path)
            guard names == [remote.name] else { throw FileProblem("旧 SCP 服务器返回了与请求不同的文件名。") }
            let received = staging.appendingPathComponent(remote.name)
            let identity = try FileIdentity(received)
            guard identity.mode & 0o170000 == 0o100000 else { throw FileProblem("旧 SCP 返回的项目不是普通文件。") }
            try cancel.check()
            try FileManager.default.moveItem(at: received, to: local)
        }
    }

    func checkLegacyPath(_ path: RemotePath, options: SSHLaunchOptions, cancel: CancellationFlag) throws -> Bool {
        let quoted = TerminalQuoting.word(path.absolute)
        let result = try legacyCommand("if [ -e \(quoted) ] || [ -L \(quoted) ]; then printf exists; else printf missing; fi",
                                       options: options, cancel: cancel)
        let output = String(decoding: result.output, as: UTF8.self)
        if result.code == 0, output.hasSuffix("exists") { return true }
        if result.code == 0, output.hasSuffix("missing") { return false }
        throw FileProblem(OpenSSH.diagnostic(result.error, fallback: "服务器未允许核对已知路径。"))
    }

    func publishLegacyFile(_ staging: RemotePath, as destination: RemotePath, options: SSHLaunchOptions,
                           cancel: CancellationFlag) throws {
        let source = TerminalQuoting.word(staging.absolute)
        let target = TerminalQuoting.word(destination.absolute)
        let result = try legacyCommand("link " + source + " " + target + " && rm " + source, options: options, cancel: cancel)
        guard result.code == 0 else {
            throw FileProblem(OpenSSH.diagnostic(result.error, fallback: "服务器未能完整提交已校验文件。"))
        }
    }

    private func legacyCommand(_ command: String, options: SSHLaunchOptions, cancel: CancellationFlag) throws -> CommandExecution {
        guard permitsLegacySCP else { throw FileProblem("此连接未启用旧 SCP 已知路径传输。") }
        return try CommandExecution.run(OpenSSH.executable, arguments: launchArguments(options: options, intent: .command(command)),
                                        environment: launchEnvironment(options), timeout: 30, cancel: cancel)
    }

    private enum Intent {
        case sftp
        case command(String)
        case terminal(String)
    }

    private func launchArguments(options: SSHLaunchOptions, intent: Intent) throws -> [String] {
        let target = try destination()
        let args = try commonArguments(options: options)
        switch intent {
        case .sftp: return args + ["-T", "-s", "--", target, "sftp"]
        case .command(let command): return args + ["-T", "--", target, command]
        case .terminal(let command): return args + ["-tt", "--", target, command]
        }
    }

    private func commonArguments(options: SSHLaunchOptions) throws -> [String] {
        var args = [
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=2",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "PermitLocalCommand=no",
            "-o", "VerifyHostKeyDNS=no",
            "-o", "FingerprintHash=sha256",
            "-o", "UpdateHostKeys=no",
            "-o", "StrictHostKeyChecking=" + (options.acceptNewHostThroughAskPass ? "ask" : "yes"),
            "-o", "NumberOfPasswordPrompts=1"
        ]
        if let known = options.knownHosts {
            args += ["-o", "UserKnownHostsFile=\"" + known.path.replacingOccurrences(of: "\"", with: "\\\"") + "\"",
                     "-o", "GlobalKnownHostsFile=/dev/null", "-o", "KnownHostsCommand=none"]
        }
        if let proxy = options.proxy {
            guard let endpoint = options.resolvedEndpoint else { throw FileProblem("缺少代理目标地址。") }
            guard endpoint.proxyJump == nil else { throw FileProblem("此 SSH 别名配置了 ProxyJump。请为应用代理使用单独的连接配置。") }
            args += ["-o", "ProxyCommand=" + (try proxy.command(endpoint: endpoint))]
        }
        if let socket = options.controlSocket, options.proxy == nil {
            args += ["-o", "ControlPath=" + socket.path, "-o", "ControlMaster=auto", "-o", "ControlPersist=60"]
        } else {
            args += ["-o", "ControlPath=none", "-o", "ControlMaster=no"]
        }
        if let endpoint = options.resolvedEndpoint {
            args += ["-o", "HostName=" + endpoint.host, "-o", "User=" + endpoint.account, "-o", "Port=" + String(endpoint.port)]
            if let alias = endpoint.hostKeyAlias { args += ["-o", "HostKeyAlias=" + alias] }
            if let jump = endpoint.proxyJump { args += ["-J", jump] }
        }
        if options.askPassExecutable == nil {
            args += ["-o", "BatchMode=yes"]
        } else {
            args += ["-o", "BatchMode=no"]
        }
        args += try arguments(configurationFile: options.configurationFile)
        return args
    }
}

enum TerminalQuoting {
    static func word(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
}

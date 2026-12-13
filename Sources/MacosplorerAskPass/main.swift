import Darwin
import FileCore
import Foundation

let args = CommandLine.arguments
if args.count == 6, args[1] == "--proxy-connect" {
    do {
        guard let encoded = Data(base64Encoded: args[2]), let port = Int(args[4]) else { exit(1) }
        let settings = try JSONDecoder().decode(NetworkProxySettings.self, from: encoded)
        var password: String?
        if !settings.username.isEmpty {
            guard !args[5].isEmpty, let socket = ProcessInfo.processInfo.environment["MACOSPLORER_ASKPASS_SOCKET"] else {
                throw FileProblem("代理认证通道不可用。")
            }
            password = try String(data: SSHAskPassBroker.ask(at: socket, prompt: args[5]), encoding: .utf8)
        }
        exit(try ProxyTunnel(settings: settings, password: password, target: args[3], port: port).run())
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
    }
}

guard CommandLine.arguments.count == 2,
      let socket = ProcessInfo.processInfo.environment["MACOSPLORER_ASKPASS_SOCKET"] else { exit(1) }

do {
    let response = try SSHAskPassBroker.ask(at: socket, prompt: CommandLine.arguments[1])
    guard !response.isEmpty else { exit(1) }
    FileHandle.standardOutput.write(response)
    FileHandle.standardOutput.write(Data([10]))
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}

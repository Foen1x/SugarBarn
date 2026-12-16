import FileCore
import Foundation
import Network
import Security

enum AppNetworkProxy {
    private static let key = "networkProxy"
    // Keep the service name so imported proxy settings can still find their Keychain password.
    private static let service = "io.github.llmstudy.macosplorer.proxy"
    static let testURL = FileIconThemeDownloads.catalogURL

    static var settings: NetworkProxySettings {
        UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(NetworkProxySettings.self, from: $0) } ?? NetworkProxySettings()
    }

    static func session() throws -> URLSession {
        let settings = settings
        guard settings.enabled else { return URLSession(configuration: .ephemeral) }
        return try session(for: settings, password: password(for: settings))
    }

    private static func session(for settings: NetworkProxySettings, password: String?) throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [try settings.configuration(password: password)]
        return URLSession(configuration: configuration)
    }

    static func test(_ settings: NetworkProxySettings, enteredPassword: String) async throws {
        let password = try credential(for: settings, enteredPassword: enteredPassword)
        let session = try session(for: settings, password: password)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: testURL, timeoutInterval: 12)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode) else {
            throw FileProblem("已连接代理，但 GitHub 返回 HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)。")
        }
    }

    @MainActor
    static func save(_ draft: NetworkProxySettings, enteredPassword: String) throws {
        let previous = settings
        if draft.enabled {
            let secret = try credential(for: draft, enteredPassword: enteredPassword)
            _ = try draft.configuration(password: secret)
            if let secret, !enteredPassword.isEmpty { try store(secret, for: draft) }
        }
        let data = try JSONEncoder().encode(draft)
        UserDefaults.standard.set(data, forKey: key)
        if !previous.username.isEmpty, account(previous) != account(draft) {
            SecItemDelete(query(previous) as CFDictionary)
        }
        if previous != draft || !enteredPassword.isEmpty { RemoteSessions.shared.proxyChanged() }
    }

    struct PreparedImport {
        fileprivate let data: Data
        let notice: String?
        let changesSettings: Bool
    }

    static func prepareImport(_ settings: NetworkProxySettings, replacing previous: NetworkProxySettings,
                              passwordLookup: (NetworkProxySettings) throws -> String? = password(for:)) throws -> PreparedImport? {
        guard settings != previous else { return nil }
        var restored = settings
        var notice: String?
        guard (1...65535).contains(settings.port) else { throw FileProblem("请输入有效的代理端口 · 1 到 65535。") }
        if settings.enabled {
            _ = try NetworkProxySettings.endpoint(host: settings.host, port: settings.port)
            let secret = try settings.username.isEmpty ? nil : passwordLookup(settings)
            if !settings.username.isEmpty, secret?.isEmpty != false {
                restored.enabled = false
                notice = "已恢复代理地址和账号。请填写代理密码后启用代理。"
            } else {
                _ = try settings.configuration(password: secret)
            }
        }
        return PreparedImport(data: try JSONEncoder().encode(restored), notice: notice, changesSettings: restored != previous)
    }

    @MainActor
    static func applyImport(_ imported: PreparedImport) {
        let previous = settings
        UserDefaults.standard.set(imported.data, forKey: key)
        if settings != previous { RemoteSessions.shared.proxyChanged() }
    }

    static func sshRoute(helper: URL, broker: SSHAskPassBroker) throws -> SSHProxyRoute? {
        let settings = settings
        guard settings.enabled else { return nil }
        let secret = try password(for: settings)
        _ = try settings.configuration(password: secret)
        return SSHProxyRoute(helper: helper, settings: settings, credentialToken: secret.map(broker.setProxyPassword))
    }

    private static func credential(for settings: NetworkProxySettings, enteredPassword: String) throws -> String? {
        if settings.username.isEmpty {
            guard enteredPassword.isEmpty else { throw FileProblem("请填写代理用户名。") }
            return nil
        }
        return try enteredPassword.isEmpty ? password(for: settings) : enteredPassword
    }

    private static func password(for settings: NetworkProxySettings) throws -> String? {
        guard !settings.username.isEmpty else { return nil }
        var search = query(settings)
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func store(_ password: String, for settings: NetworkProxySettings) throws {
        let key = query(settings)
        let data = Data(password.utf8)
        var item = key
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary))
        } else {
            try check(status)
        }
    }

    private static func account(_ settings: NetworkProxySettings) -> String {
        [settings.kind.rawValue, settings.host.lowercased(), String(settings.port), settings.username].joined(separator: "/")
    }

    private static func query(_ settings: NetworkProxySettings) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account(settings)]
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
            throw FileProblem("无法访问代理凭据的钥匙串 · " + detail)
        }
    }
}

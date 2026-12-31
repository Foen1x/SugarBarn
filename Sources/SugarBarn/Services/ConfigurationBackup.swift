import CoreFoundation
import FileCore
import Foundation
import TOMLKit

struct ConfigurationBackup: Codable {
    var general = Preferences()
    var pins: [LocationReference] = []
    var favorites: [LocationReference] = []
    var smartFolders: [SmartFolder] = []
    var resourceLibraries: [ResourceLibrary] = []
    var namedWorkspaces: [NamedWorkspace] = []
    var archivePresets: [ArchivePreset] = []
    var toolbar: ToolbarLayout?
    var menus: [MenuObject: [MenuPlacement]] = [:]
    var sshConnections: [SSHConnection] = []
    var remoteMappings: [RemoteMapping] = []
    var remoteActions: [RemoteAction] = []
    var proxy = NetworkProxySettings()
    var launchAtLogin = false

    enum CodingKeys: String, CodingKey, CaseIterable {
        case general, pins, favorites, toolbar, menus, proxy
        case smartFolders = "smart_folders"
        case resourceLibraries = "resource_libraries"
        case namedWorkspaces = "named_workspaces"
        case archivePresets = "archive_presets"
        case sshConnections = "ssh_connections"
        case remoteMappings = "remote_mappings"
        case remoteActions = "remote_actions"
        case launchAtLogin = "launch_at_login"
    }

    struct Import {
        var configuration: ConfigurationBackup
        var fields: Set<CodingKeys>
        var notices: [String]

        var includesLoginItem: Bool { fields.contains(.launchAtLogin) }
    }

    private typealias Table = [String: Any]
    private static let format = "sugarbarn-config"
    private static let schemaVersion = 1
    private static let generalKeys = Dictionary(uniqueKeysWithValues: Preferences.CodingKeys.allCases.map {
        let wireKey = $0.rawValue.flatMap { $0.isUppercase ? ["_", $0.lowercased()] : [String($0)] }.joined()
        return (wireKey, $0.rawValue)
    })
    private static let requiredGeneralKeys: Set<String> = ["startup", "keys", "terminalShortcut", "hidden", "extensions", "checkboxes"]

    static func filename(on date: Date = .now, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd"
        return "\(format)-\(formatter.string(from: date)).toml"
    }

    func encoded() throws -> Data {
        var object = try Self.object(for: portable)
        let general = object["general"] as? Table ?? [:]
        let clear = Self.generalKeys.filter { general[$0.value] == nil }.keys.sorted()
        var wireGeneral = Table()
        for (wireKey, key) in Self.generalKeys { wireGeneral[wireKey] = general[key] }
        if !clear.isEmpty { wireGeneral["clear"] = clear }
        object["general"] = wireGeneral
        if toolbar == nil { object["clear"] = ["toolbar"] }

        var header = "format = \"\(Self.format)\"\nschema_version = \(Self.schemaVersion)\n"
        for key in object.keys.sorted() {
            guard let value = object[key], !(value is Table) else { continue }
            header += "\(key) = \(try Self.tomlValue(value, at: [key]))\n"
        }
        for key in object.keys.sorted() {
            guard let table = object[key] as? Table else { continue }
            header += "\n[\(key)]\n"
            for field in table.keys.sorted() {
                guard let value = table[field] else { continue }
                header += "\(field) = \(try Self.tomlValue(value, at: [key, field]))\n"
            }
        }
        return Data(header.utf8)
    }

    static func decode(_ data: Data, over current: Self) throws -> Import {
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else {
            throw FileProblem("配置文件须使用 UTF-8 TOML 格式。")
        }
        let table: TOMLTable
        do {
            table = try TOMLTable(string: text)
        } catch let error as TOMLParseError {
            throw FileProblem("TOML 格式有误 · 第 \(error.source.begin.line) 行，第 \(error.source.begin.column) 列")
        }
        // The formatter preserves embedded escaped characters and handles all TOML value types.
        let json = table.convert(to: .json, options: [.quoteDateAndTimes, .quoteInfinitesAndNaNs, .allowUnicodeStrings])
        guard let fields = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Table else {
            throw FileProblem("配置文件内容无效。")
        }
        guard fields["format"] as? String == format else { throw FileProblem("请选择 SugarBarn 配置文件。") }
        guard let version = table["schema_version"]?.int, version > 0 else {
            throw FileProblem("配置缺少有效的 schema_version。")
        }
        // Add a migration here when a later version changes the meaning or type of an existing field.
        guard version == schemaVersion else { throw FileProblem("此配置使用格式版本 \(version)，请更新 SugarBarn 后重试。") }

        let keys = Set(CodingKeys.allCases.map(\.rawValue))
        let metadata = Set(["format", "schema_version", "clear"])
        var unknown = Array(Set(fields.keys).subtracting(keys).subtracting(metadata))
        var received = Table()
        for key in keys.union(["clear"]) {
            guard let value = fields[key] else { continue }
            received[key] = decodedValue(value, at: [key])
        }

        if var connections = received["ssh_connections"] as? [Table] {
            for index in connections.indices {
                for key in ["credentialID", "credentialEndpoint"] where connections[index].removeValue(forKey: key) != nil {
                    unknown.append("ssh_connections[\(index + 1)].\(key)")
                }
            }
            received["ssh_connections"] = connections
        }
        var merged = try object(for: current.portable)
        let clear = try clearFields(in: &received, at: "")
        for key in clear {
            if key == "toolbar" { merged.removeValue(forKey: key) }
            else if keys.contains(key) { throw FileProblem("配置字段 \(key) 无法清除。") }
            else { unknown.append("clear.\(key)") }
        }

        var suppliedGeneral = Table()
        if let value = received["general"] {
            guard var general = value as? Table else { throw FileProblem("general 必须是 TOML 表。") }
            let clear = try clearFields(in: &general, at: "general.")
            var preferences = merged["general"] as? Table ?? [:]
            let defaults = try object(for: Preferences())
            for key in clear {
                guard let property = generalKeys[key] else { unknown.append("general.clear.\(key)"); continue }
                guard !requiredGeneralKeys.contains(property) else { throw FileProblem("配置字段 general.\(key) 无法清除。") }
                preferences[property] = defaults[property]
            }
            for (key, value) in general {
                guard let property = generalKeys[key] else { unknown.append("general.\(key)"); continue }
                preferences[property] = value
                suppliedGeneral[key] = value
            }
            received["general"] = nil
            merged["general"] = preferences
        }
        if let value = received["proxy"] {
            guard let proxy = value as? Table else { throw FileProblem("proxy 必须是 TOML 表。") }
            var previous = merged["proxy"] as? Table ?? [:]
            previous.merge(proxy) { _, imported in imported }
            merged["proxy"] = previous
            received["proxy"] = nil
            unknown += unknownFields(in: proxy, comparedTo: try object(for: NetworkProxySettings()), at: "proxy")
        }
        merged.merge(received) { _, imported in imported }
        let configuration: Self
        do {
            configuration = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: merged))
        } catch let DecodingError.typeMismatch(_, context) {
            throw FileProblem("配置字段类型有误 · \(context.codingPath.map(\.stringValue).joined(separator: "."))")
        } catch let DecodingError.keyNotFound(key, context) {
            throw FileProblem("配置缺少字段 · \((context.codingPath.map(\.stringValue) + [key.stringValue]).joined(separator: "."))")
        } catch let DecodingError.dataCorrupted(context) {
            throw FileProblem("配置字段值无效 · \(context.codingPath.map(\.stringValue).joined(separator: "."))")
        }
        let known = try object(for: configuration)
        unknown += unknownFields(in: received, comparedTo: known, at: "")
        if let preferences = known["general"] as? Table {
            let knownGeneral = generalKeys.reduce(into: Table()) { result, pair in result[pair.key] = preferences[pair.value] }
            unknown += unknownFields(in: suppliedGeneral, comparedTo: knownGeneral, at: "general")
        }
        let included = Set(CodingKeys.allCases.filter { fields[$0.rawValue] != nil || clear.contains($0.rawValue) })
        let notices = unknown.sorted().map { "已跳过未知字段 \($0)。" }
        return Import(configuration: configuration, fields: included, notices: notices)
    }

    private static func clearFields(in object: inout Table, at prefix: String) throws -> [String] {
        guard let value = object.removeValue(forKey: "clear") else { return [] }
        guard let keys = value as? [String] else { throw FileProblem("\(prefix)clear 必须是字符串列表。") }
        if let key = keys.first(where: { object[$0] != nil }) {
            throw FileProblem("配置字段 \(prefix)\(key) 同时设置了值和清除指令。")
        }
        return keys
    }

    private static func object<T: Encodable>(for value: T) throws -> Table {
        let encoder = JSONEncoder()
        return try JSONSerialization.jsonObject(with: encoder.encode(value)) as? Table ?? [:]
    }

    private var portable: Self {
        var result = self
        for index in result.sshConnections.indices {
            result.sshConnections[index].credentialID = nil
            result.sshConnections[index].credentialEndpoint = nil
        }
        return result
    }

    private static func unknownFields(in received: Any, comparedTo known: Any, at path: String) -> [String] {
        if let input = received as? Table, let reference = known as? Table {
            return input.flatMap { key, value in
                let child = path.isEmpty ? key : "\(path).\(key)"
                guard let knownValue = reference[key] else { return [child] }
                return unknownFields(in: value, comparedTo: knownValue, at: child)
            }
        }
        if let input = received as? [Any], let reference = known as? [Any] {
            if usesEnumKeys(path: path.components(separatedBy: ".")) {
                return unknownFields(in: enumTable(input), comparedTo: enumTable(reference), at: path)
            }
            return zip(input, reference).enumerated().flatMap { index, pair in
                unknownFields(in: pair.0, comparedTo: pair.1, at: "\(path)[\(index + 1)]")
            }
        }
        return []
    }

    private static func tomlValue(_ value: Any, at path: [String]) throws -> String {
        if let table = value as? Table {
            let fields = try table.keys.sorted().map { key in
                try "\(quoted(key)) = \(tomlValue(table[key]!, at: path + [key]))"
            }
            return "{\(fields.joined(separator: ", "))}"
        }
        if let array = value as? [Any] {
            if usesEnumKeys(path: path) { return try tomlValue(enumTable(array), at: path) }
            var members = try array.map { try tomlValue($0, at: path) }
            let sets = ["detail_columns", "hidden_quick_access", "hidden_sidebar_sections", "visibleColumns"]
            if let key = path.last, sets.contains(key) { members.sort() }
            return "[\(members.joined(separator: ", "))]"
        }
        if let string = value as? String {
            let names = enumNames(at: path)
            return try quoted(names.first { $0.value == string }?.key ?? string)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            // TOML integers are signed. Preserve a full-width file inode as decimal text.
            if path.last == "inode", UInt64(number.stringValue).map({ $0 > UInt64(Int64.max) }) == true {
                return try quoted(number.stringValue)
            }
            return number.stringValue
        }
        throw FileProblem("无法导出配置字段 \(path.joined(separator: "."))。")
    }

    private static func quoted(_ string: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\u{7f}", with: "\\u007F")
    }

    private static func decodedValue(_ value: Any, at path: [String]) -> Any {
        if let table = value as? Table {
            let decoded = Dictionary(uniqueKeysWithValues: table.map { key, value in
                (key, decodedValue(value, at: path + [key]))
            })
            if usesEnumKeys(path: path) { return decoded.keys.sorted().flatMap { [$0, decoded[$0]!] } }
            return decoded
        }
        if let array = value as? [Any] { return array.map { decodedValue($0, at: path) } }
        if let string = value as? String {
            if path.last == "inode", let inode = UInt64(string) { return NSNumber(value: inode) }
            return enumNames(at: path)[string] ?? string
        }
        return value
    }

    private static func usesEnumKeys(path: [String]) -> Bool {
        // Swift Codable stores dictionaries with enum keys as alternating keys and values.
        guard let key = path.last else { return false }
        return key == "menus" || key == "menuOverrides" || key == "widths"
    }

    private static func enumTable(_ pairs: [Any]) -> Table {
        var table = Table()
        for index in stride(from: 0, to: pairs.count - pairs.count % 2, by: 2) {
            if let key = pairs[index] as? String { table[key] = pairs[index + 1] }
        }
        return table
    }

    private static func enumNames(at path: [String]) -> [String: String] {
        guard !path.starts(with: ["general", "sidebar_item_icons"]) else { return [:] }
        switch path.last {
        case "startup": return ["folder": Startup.folder.rawValue, "workspace": Startup.workspace.rawValue]
        case "new_tab_location": return ["previous_tab": NewTabLocation.previousTab.rawValue, "folder": NewTabLocation.folder.rawValue]
        case "keys": return ["mac": KeyPreset.mac.rawValue, "windows": KeyPreset.windows.rawValue]
        case "terminal_shortcut": return ["grave": TerminalShortcut.grave.rawValue, "t": TerminalShortcut.t.rawValue, "j": TerminalShortcut.j.rawValue]
        case "action_search_shortcut":
            return ["command_shift_p": ActionSearchShortcut.commandShiftP.rawValue,
                    "command_option_p": ActionSearchShortcut.commandOptionP.rawValue,
                    "control_option_p": ActionSearchShortcut.controlOptionP.rawValue]
        case "style": return ["icons": ToolbarLayout.Style.icons.rawValue, "labeled": ToolbarLayout.Style.labeled.rawValue]
        case "section": return ["primary": MenuSection.primary.rawValue, "more": MenuSection.more.rawValue, "hidden": MenuSection.hidden.rawValue]
        case "source" where path.first == "ssh_connections":
            return ["openssh": SSHConnection.Source.openSSH.rawValue, "direct": SSHConnection.Source.direct.rawValue]
        case "authentication":
            return ["automatic": SSHConnection.Authentication.automatic.rawValue, "key": SSHConnection.Authentication.key.rawValue,
                    "password": SSHConnection.Authentication.password.rawValue]
        case "trigger":
            return ["on_access": RemoteMapping.Trigger.onAccess.rawValue, "startup": RemoteMapping.Trigger.startup.rawValue,
                    "workspace": RemoteMapping.Trigger.workspace.rawValue, "manual": RemoteMapping.Trigger.manual.rawValue]
        case "format" where path.first == "archive_presets":
            return ["zip": ArchiveFormat.zip.rawValue, "encrypted_zip": ArchiveFormat.encryptedZIP.rawValue,
                    "tar": ArchiveFormat.tar.rawValue, "7z": ArchiveFormat.sevenZip.rawValue]
        case "kind" where path.first == "smart_folders":
            return ["any": AdvancedSearch.Kind.any.rawValue, "folder": AdvancedSearch.Kind.folder.rawValue,
                    "document": AdvancedSearch.Kind.document.rawValue, "text": AdvancedSearch.Kind.text.rawValue,
                    "pdf": AdvancedSearch.Kind.pdf.rawValue, "image": AdvancedSearch.Kind.image.rawValue, "audio": AdvancedSearch.Kind.audio.rawValue,
                    "video": AdvancedSearch.Kind.video.rawValue, "archive": AdvancedSearch.Kind.archive.rawValue]
        case "kind" where path.first == "proxy":
            return ["http": NetworkProxySettings.Kind.http.rawValue, "socks5": NetworkProxySettings.Kind.socks5.rawValue]
        case "mode":
            return ["dual_browse": PaneViewMode.dualBrowse.rawValue, "directory_tree": PaneViewMode.directoryTree.rawValue,
                    "details": PaneViewMode.details.rawValue, "icons": PaneViewMode.icons.rawValue, "columns": PaneViewMode.columns.rawValue]
        case "sort":
            return ["name": DirectorySort.name.rawValue, "type": DirectorySort.type.rawValue, "size": DirectorySort.size.rawValue,
                    "modified": DirectorySort.modified.rawValue, "location": DirectorySort.location.rawValue]
        case "file_sort":
            return ["name": DirectorySort.name.rawValue, "type": DirectorySort.type.rawValue, "size": DirectorySort.size.rawValue,
                    "modified": DirectorySort.modified.rawValue, "location": DirectorySort.location.rawValue]
        case "file_sort_column":
            return Dictionary(uniqueKeysWithValues: DetailColumn.allCases.map { ($0.rawValue, $0.rawValue) })
        case "grouping": return ["none": FileGrouping.none.rawValue, "type": FileGrouping.type.rawValue]
        case "right" where path.contains("moduleLayout"), "bottom" where path.contains("moduleLayout"):
            return ["preview": WorkspaceModule.preview.rawValue, "inspector": WorkspaceModule.inspector.rawValue,
                    "terminal": WorkspaceModule.terminal.rawValue]
        default: return [:]
        }
    }
}

import Foundation
import FileCore

struct RemoteMapping: Identifiable, Codable, Equatable, Sendable {
    enum Trigger: String, CaseIterable, Codable, Identifiable, Sendable {
        case onAccess = "访问时"
        case startup = "应用启动时"
        case workspace = "打开指定工作区时"
        case manual = "仅手动"
        var id: Self { self }
    }

    var id = UUID()
    var name: String
    var connectionID: UUID
    var remoteRoot: RemotePath
    var localRoot: LocationReference?
    var trigger = Trigger.onAccess
    var triggerWorkspaceID: UUID?
    var readOnly = false
    var enabled = true
    var mount: RemoteMountConfiguration? = nil

    func relativeComponents(_ localURL: URL) -> [String]? {
        guard let localRoot = localRoot?.availableURL else { return nil }
        let root = localRoot.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let target = localURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard target.starts(with: root) else { return nil }
        return Array(target.dropFirst(root.count))
    }

    func remotePath(for localURL: URL) throws -> RemotePath? {
        guard let components = relativeComponents(localURL) else { return nil }
        return try components.reduce(remoteRoot) { try $0.appending($1) }
    }

    func localPath(for remotePath: RemotePath) -> URL? {
        guard let base = localRoot?.availableURL, let relative = remotePath.relative(to: remoteRoot) else { return nil }
        let url = relative.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
        let root = base.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: root) ? url : nil
    }

    static func deepestMatches(_ mappings: [Self], containing path: URL) -> [Self] {
        let matches = mappings.compactMap { mapping -> (Self, Int)? in
            guard mapping.enabled, let relative = mapping.relativeComponents(path) else { return nil }
            return (mapping, relative.count)
        }
        guard let depth = matches.map(\.1).min() else { return [] }
        return matches.filter { $0.1 == depth }.map(\.0)
    }
}

struct RemoteLocation: Codable, Equatable, Hashable, Sendable {
    let mappingID: UUID
    let path: RemotePath
    var independent: Bool? = nil
}

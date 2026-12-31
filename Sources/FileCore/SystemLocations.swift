import CryptoKit
import Darwin
import Foundation

public enum CloudFileStatus: String, Hashable, Sendable {
    case placeholder = "云端占位", downloading = "正在下载", downloaded = "已下载", current = "已下载 · 最新"
    case failed = "下载失败"

    public static func metadata(at url: URL) throws -> Self? {
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey])
        if values.isUbiquitousItem == true, let status = read(url, ubiquitous: true) { return status }
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0 else { throw posixError(errno, url) }
        guard info.st_mode & UInt16(S_IFMT) != UInt16(S_IFLNK) else { return nil }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { return .placeholder }
        return CloudLocations.contains(url) ? .downloaded : nil
    }

    static func read(_ url: URL, ubiquitous: Bool) -> Self? {
        let cloud = ubiquitous || CloudLocations.contains(url)
        guard cloud else { return nil }
        if ubiquitous, let values = try? url.resourceValues(forKeys: [.ubiquitousItemIsDownloadingKey,
                .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey]),
            let state = ubiquitousState(downloading: values.ubiquitousItemIsDownloading == true,
                                        failed: values.ubiquitousItemDownloadingError != nil,
                                        status: values.ubiquitousItemDownloadingStatus) {
            return state
        }
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0,
              info.st_mode & UInt16(S_IFMT) != UInt16(S_IFLNK) else { return nil }
        return info.st_flags & UInt32(SF_DATALESS) != 0 ? .placeholder : .downloaded
    }

    static func ubiquitousState(downloading: Bool, failed: Bool, status: URLUbiquitousItemDownloadingStatus?) -> Self? {
        if downloading { return .downloading }
        if failed { return .failed }
        switch status {
        case .current?: return .current
        case .downloaded?: return .downloaded
        case .notDownloaded?: return .placeholder
        default: return nil
        }
    }
}

public enum CloudLocations {
    public static let iCloudDrive = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    public static let providerDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/CloudStorage", isDirectory: true)

    public static func contains(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path == iCloudDrive.path || path.hasPrefix(iCloudDrive.path + "/") || path.hasPrefix(providerDirectory.path + "/")
    }

    public static func enabled() -> [URL] {
        let manager = FileManager.default
        var roots: [URL] = []
        if (try? FileIdentity(iCloudDrive))?.directory == true { roots.append(iCloudDrive) }
        let providers = (try? manager.contentsOfDirectory(at: providerDirectory, includingPropertiesForKeys: nil,
                                                           options: .skipsHiddenFiles)) ?? []
        roots += providers.filter { (try? FileIdentity($0))?.directory == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return roots
    }
}

public struct SMBMount: Sendable {
    public let root: URL
    public let serverURL: URL?
    public let readOnly: Bool
    public let accountID: String?

    public static func mounted() -> [Self] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard let buffer else { return [] }
        defer { free(buffer) }
        return UnsafeBufferPointer(start: buffer, count: Int(max(0, count))).compactMap { info in
            guard string(info.f_fstypename) == "smbfs" else { return nil }
            let root = URL(fileURLWithPath: string(info.f_mntonname), isDirectory: true)
            let source = string(info.f_mntfromname)
            let account = URLComponents(string: "smb:" + source)?.user.flatMap { $0.isEmpty ? nil : $0 }
            let accountID = account.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
            return Self(root: root, serverURL: connectionURL(source),
                        readOnly: info.f_flags & UInt32(MNT_RDONLY) != 0, accountID: accountID)
        }
    }

    public static func covering(_ url: URL) -> Self? {
        mounted().filter { url.pathComponents.starts(with: $0.root.pathComponents) }
            .max { $0.root.pathComponents.count < $1.root.pathComponents.count }
    }

    static func connectionURL(_ mountedFrom: String) -> URL? {
        guard mountedFrom.hasPrefix("//"),
              var components = URLComponents(string: "smb:" + mountedFrom),
              components.host?.isEmpty == false, !components.path.isEmpty else { return nil }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public static func connectionInterrupted(_ error: Error) -> Bool {
        hasPOSIXError(error, among: [ENOTCONN, ENETDOWN, ENETUNREACH, ECONNRESET, EHOSTDOWN, EHOSTUNREACH, ETIMEDOUT])
    }

    public static func directoryMissing(_ error: Error) -> Bool {
        hasPOSIXError(error, among: [ENOENT, ENOTDIR])
    }

    private static func hasPOSIXError(_ error: Error, among codes: Set<Int32>) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain, codes.contains(Int32(clamping: error.code)) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying !== error {
            return hasPOSIXError(underlying, among: codes)
        }
        return false
    }

    private static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { bytes in
            let contents = bytes.prefix { $0 != 0 }
            return String(decoding: contents, as: UTF8.self)
        }
    }
}

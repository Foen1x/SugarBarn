import Foundation

public struct FolderSize: Sendable {
    public let bytes: Int64
    public let incomplete: Bool

    public static func measure(_ folder: URL, cancel: CancellationFlag) throws -> Self {
        try cancel.check()
        let root = try FileIdentity(folder)
        guard root.directory, !root.symbolicLink else { throw FileProblem("请选择实际目录。") }
        var incomplete = false
        guard let contents = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [],
            errorHandler: { _, _ in incomplete = true; return !cancel.isCancelled }) else {
            throw FileProblem("无法读取目录。")
        }

        var bytes: Int64 = 0
        for case let url as URL in contents {
            try cancel.check()
            let identity: FileIdentity
            do { identity = try FileIdentity(url) }
            catch { incomplete = true; continue }
            if identity.symbolicLink {
                contents.skipDescendants()
            } else if identity.device != root.device {
                contents.skipDescendants()
                incomplete = true
            } else if !identity.directory {
                let (sum, overflow) = bytes.addingReportingOverflow(max(0, identity.size))
                bytes = overflow ? Int64.max : sum
                incomplete = incomplete || overflow
            }
        }
        try cancel.check()
        guard try FileIdentity(folder) == root else { throw FileProblem("计算期间文件夹已更改。") }
        return Self(bytes: bytes, incomplete: incomplete)
    }
}

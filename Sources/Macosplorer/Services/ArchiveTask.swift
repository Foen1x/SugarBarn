import FileCore
import Foundation

struct ArchiveTask: Sendable {
    enum Work: Sendable {
        case create(name: String, format: ArchiveFormat, includeHidden: Bool)
        case extract
    }

    let work: Work
    let sources: [FileReference]
    let password: String

    var acceptsPassword: Bool {
        switch work {
        case .extract, .create(_, .encryptedZIP, _): true
        default: false
        }
    }

    var title: String {
        switch work {
        case .create: "创建归档"
        case .extract: "解压归档"
        }
    }

    func prepare(cancel: CancellationFlag, onFileBoundary: () -> Void = {},
                 progress: (Int64) -> Void) throws -> ArchiveStaging {
        let staging = try ArchiveStaging()
        switch work {
        case .create(let name, let format, let includeHidden):
            let output = staging.directory.appendingPathComponent(try FileOperations.validatedName(name))
            try FileArchive.create(sources, output: output, format: format, password: password,
                                   includeHidden: includeHidden, cancel: cancel, onFileBoundary: onFileBoundary, onProgress: progress)
            staging.entries = [output]
        case .extract:
            guard let archive = sources.first else { throw FileProblem("请选择归档文件。") }
            staging.entries = try FileArchive.extract(archive, into: staging.directory, password: password,
                                                      cancel: cancel, onFileBoundary: onFileBoundary, onProgress: progress)
        }
        try cancel.check()
        return staging
    }
}

final class ArchiveStaging: @unchecked Sendable {
    let directory: URL
    fileprivate(set) var entries: [URL] = []

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("Macosplorer-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

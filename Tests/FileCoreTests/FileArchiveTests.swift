import Foundation
import XCTest
@testable import FileCore

final class FileArchiveTests: XCTestCase {
    func testArchiveFormatsRoundTripAndHiddenOptions() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try FileOperations.create(in: root, name: "材料", isDirectory: true)
        try Data("合同内容".utf8).write(to: folder.appendingPathComponent("合同 1.txt"))
        try Data("hidden".utf8).write(to: folder.appendingPathComponent(".hidden"))
        for format in ArchiveFormat.allCases {
            let hidden = format == .tar
            let archive = root.appendingPathComponent("\(format.fileExtension)-\(UUID()).\(format.fileExtension)")
            let password = format == .encryptedZIP ? "passphrase for archive test" : ""
            try FileArchive.create([FileReference(folder)], output: archive, format: format, password: password,
                                   includeHidden: hidden, cancel: CancellationFlag())
            if format == .encryptedZIP {
                let invalid = try FileOperations.create(in: root, name: "invalidPassword", isDirectory: true)
                XCTAssertThrowsError(try FileArchive.extract(FileReference(archive), into: invalid,
                                                              password: "wrong", cancel: CancellationFlag()))
            }
            let target = try FileOperations.create(in: root, name: UUID().uuidString, isDirectory: true)
            let entries = try FileArchive.extract(FileReference(archive), into: target, password: password,
                                                  cancel: CancellationFlag())
            let restored = try XCTUnwrap(entries.first)
            XCTAssertEqual(entries.map(\.lastPathComponent), ["材料"])
            XCTAssertEqual(try String(contentsOf: restored.appendingPathComponent("合同 1.txt"), encoding: .utf8), "合同内容")
            XCTAssertEqual(FileManager.default.fileExists(atPath: restored.appendingPathComponent(".hidden").path), hidden)
        }
    }

    func testExclusiveArchiveWritePreservesExistingFile() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try FileOperations.create(in: root, name: "file.txt", isDirectory: false)
        let output = root.appendingPathComponent("already.zip")
        try Data("original".utf8).write(to: output)
        XCTAssertThrowsError(try FileArchive.create([FileReference(source)], output: output, format: .zip, password: "",
                                                     includeHidden: true, cancel: CancellationFlag()))
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "original")
    }
}

import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FileCore

final class FileMetadataTests: XCTestCase {
    func testInspectorReadsImageDimensionsAndMultiSelectionSize() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let imageURL = root.appendingPathComponent("picture.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 7, height: 3, bitsPerComponent: 8,
                                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(imageURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let reference = FileReference(imageURL)
        XCTAssertEqual(FileMetadata.inspect([reference]).imageDimensions, [7, 3])

        let notes = root.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: notes)
        let combined = FileMetadata.inspect([reference, FileReference(notes)])
        XCTAssertEqual(combined.totalBytes, try FileIdentity(imageURL).size + FileIdentity(notes).size)
        XCTAssertTrue(combined.failures.isEmpty)
    }

    func testRecursivePermissionPreviewUsesSnapshotAndSkipsLinks() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = try FileOperations.create(in: root, name: "child", isDirectory: true)
        let selected = try makeFile("selected.txt", in: child)
        let replaced = try makeFile("replace.txt", in: child)
        let link = child.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: selected)

        let preview = FileMetadata.previewPermissions([FileReference(child)], recursive: true)
        XCTAssertEqual(preview.targets.count, 3)
        XCTAssertEqual(preview.failures.count, 1)
        XCTAssertTrue(preview.failures[0].path.hasSuffix("/link"))

        let newcomer = try makeFile("new.txt", in: child)
        _ = try FileOperations.rename(replaced, name: "previous.txt")
        _ = try makeFile("replace.txt", in: child)
        var change = PermissionChange()
        change.enabledBits = 0o010
        let result = FileMetadata.applyPermissions(change, preview: preview)
        XCTAssertEqual(result.completed, 2)
        XCTAssertEqual(result.failures.count, 2)
        XCTAssertEqual(try FileIdentity(selected).mode & 0o010, 0o010)
        XCTAssertEqual(try FileIdentity(replaced).mode & 0o010, 0)
        XCTAssertEqual(try FileIdentity(newcomer).mode & 0o010, 0)
    }

    func testTagsLockAndUnlockRealFile() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try makeFile("report.txt", in: root)
        let references = [FileReference(url)]
        let preview = FileMetadata.previewPermissions(references, recursive: false)
        var change = PermissionChange()
        defer { var unlock = PermissionChange(); unlock.locked = false; _ = FileMetadata.applyPermissions(unlock, preview: preview) }

        XCTAssertEqual(FileMetadata.editTag("Project", add: true, references: references).completed, 1)
        XCTAssertEqual(FileMetadata.editTag("Review", add: true, references: references).completed, 1)
        XCTAssertEqual(Set(FileMetadata.inspect(references).tags), ["Project", "Review"])
        XCTAssertEqual(FileMetadata.editTag("Project", add: false, references: references).completed, 1)
        XCTAssertEqual(FileMetadata.inspect(references).tags, ["Review"])

        change.locked = true
        let locked = FileMetadata.applyPermissions(change, preview: preview)
        XCTAssertEqual(locked.completed, 1, "\(locked.failures.map(\.reason))")
        XCTAssertTrue(FileMetadata.inspect(references).permissions?.contains("已锁定") == true)
        change.locked = false
        change.disabledBits = 0o200
        let unlocked = FileMetadata.applyPermissions(change, preview: preview)
        XCTAssertEqual(unlocked.completed, 1, "\(unlocked.failures.map(\.reason))")
        XCTAssertEqual(try FileIdentity(url).mode & 0o200, 0)
        XCTAssertFalse(FileMetadata.inspect(references).permissions?.contains("已锁定") == true)
    }

    private func makeDirectory() throws -> URL {
        try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
    }

    private func makeFile(_ name: String, in directory: URL) throws -> URL {
        try FileOperations.create(in: directory, name: name, isDirectory: false)
    }
}

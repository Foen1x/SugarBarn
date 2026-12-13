import Darwin
import FileCore
import Foundation
import XCTest
@testable import Macosplorer

final class FileDetailMetadataTests: XCTestCase {
    func testReadsFilePermissionsAndFinderCommentWithoutAnIndex() throws {
        let directory = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try FileOperations.create(in: directory, name: "report.txt", isDirectory: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let comment = "归档前确认"
        let data = try PropertyListSerialization.data(fromPropertyList: comment, format: .binary, options: 0)
        let wrote = data.withUnsafeBytes { buffer in
            setxattr(file.path, "com.apple.metadata:kMDItemFinderComment", buffer.baseAddress, buffer.count, 0, XATTR_NOFOLLOW)
        }
        XCTAssertEqual(wrote, 0)

        let details = FileDetailMetadata(entry: try FileEntry(file), columns: [.owner, .group, .permissions, .comment])
        XCTAssertEqual(details.values[.owner], NSUserName())
        XCTAssertNotNil(details.values[.group])
        XCTAssertEqual(details.values[.permissions], "0640")
        XCTAssertEqual(details.values[.comment], comment)
        XCTAssertNil(details.values[.application])
    }
}

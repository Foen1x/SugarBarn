import FileCore
import Foundation
import XCTest
@testable import Macosplorer

final class ResourceLibraryTests: XCTestCase {
    @MainActor
    func testOldDraftsCannotOverwriteOrRecreateSavedLocations() throws {
        let library = Library.shared
        let root = LocationReference(FileManager.default.temporaryDirectory)
        let collection = ResourceLibrary(name: "Concurrent test", members: [root], defaultMemberID: root.id)
        let smartFolder = SmartFolder(id: UUID(), name: "Concurrent test", root: root, criteria: AdvancedSearch())
        defer {
            library.resourceLibraries.removeAll { $0.id == collection.id }
            library.smartFolders.removeAll { $0.id == smartFolder.id }
        }
        try library.saveResourceLibrary(collection, replacing: nil)
        var edited = collection
        edited.removeMember(root.id)
        try library.saveResourceLibrary(edited, replacing: collection)
        XCTAssertThrowsError(try library.saveResourceLibrary(collection, replacing: collection))
        XCTAssertEqual(library.resourceLibraries.first { $0.id == collection.id }, edited)

        try library.saveSmartFolder(smartFolder, replacing: nil)
        library.smartFolders.removeAll { $0.id == smartFolder.id }
        XCTAssertThrowsError(try library.saveSmartFolder(smartFolder, replacing: smartFolder))
        XCTAssertFalse(library.smartFolders.contains { $0.id == smartFolder.id })
    }

    func testLibraryAggregatesMemberPathsAndReportsUnavailableRange() throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let first = try FileOperations.create(in: root, name: "first", isDirectory: true)
        let second = try FileOperations.create(in: root, name: "second", isDirectory: true)
        let unavailable = try FileOperations.create(in: root, name: "unavailable", isDirectory: true)
        for directory in [first, second] {
            try Data(directory.lastPathComponent.utf8).write(to: directory.appendingPathComponent("report.txt"))
        }
        let missing = LocationReference(unavailable)
        try manager.removeItem(at: unavailable)
        var library = ResourceLibrary(name: "Project", members: [LocationReference(first), LocationReference(second), missing],
                                      defaultMemberID: second.path)
        library = try JSONDecoder().decode(ResourceLibrary.self, from: JSONEncoder().encode(library))
        let result = library.contents(showHidden: false)
        XCTAssertEqual(result.rows.map(\.name), ["report.txt", "report.txt"])
        XCTAssertEqual(Set(result.rows.map { $0.url.deletingLastPathComponent().lastPathComponent }), ["first", "second"])
        XCTAssertEqual(result.missing.count, 1)
        XCTAssertTrue(result.missing[0].contains("unavailable"))
        XCTAssertEqual(library.destination?.url, second)
        library.removeMember(second.path)
        XCTAssertNil(library.destination)
        XCTAssertTrue(manager.fileExists(atPath: second.appendingPathComponent("report.txt").path))
    }
}

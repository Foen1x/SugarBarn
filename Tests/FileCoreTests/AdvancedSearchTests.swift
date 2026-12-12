import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import FileCore

final class AdvancedSearchTests: XCTestCase {
    func testCombinesFileNameTypeSizeTimeTagAndText() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let subdirectory = try FileOperations.create(in: directory, name: "Nested", isDirectory: true)
        let match = subdirectory.appendingPathComponent("Contract.txt")
        let matchingData = Data("signed by the client".utf8)
        try matchingData.write(to: match)
        try (match as NSURL).setResourceValue(["Review"], forKey: .tagNamesKey)

        let noTag = directory.appendingPathComponent("Contract - untagged.txt")
        try matchingData.write(to: noTag)
        var outdated = directory.appendingPathComponent("Contract - expired.txt")
        try matchingData.write(to: outdated)
        var dates = URLResourceValues()
        dates.contentModificationDate = Date().addingTimeInterval(-300)
        try outdated.setResourceValues(dates)
        try (outdated as NSURL).setResourceValue(["Review"], forKey: .tagNamesKey)

        var criteria = AdvancedSearch()
        criteria.name = "contract"
        criteria.kind = .text
        criteria.minimumSize = Int64(matchingData.count)
        criteria.maximumSize = Int64(matchingData.count)
        criteria.modifiedFrom = Date().addingTimeInterval(-60)
        criteria.modifiedBefore = Date().addingTimeInterval(60)
        criteria.tag = "review"
        criteria.content = "SIGNED BY"
        let decoded = try JSONDecoder().decode(AdvancedSearch.self, from: JSONEncoder().encode(criteria))
        XCTAssertEqual(criteria, decoded)
        XCTAssertEqual(try matches(in: directory, criteria: decoded), [try FileIdentity(match)])

        criteria.minimumSize = Int64(matchingData.count + 1)
        criteria.maximumSize = nil
        XCTAssertTrue(try matches(in: directory, criteria: criteria).isEmpty)
        criteria.minimumSize = nil
        criteria.kind = .image
        XCTAssertTrue(try matches(in: directory, criteria: criteria).isEmpty)
    }

    func testSearchesPDFTextAndLeavesUnsupportedFilesAndLinksOut() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("contract.pdf")
        let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
        var box = CGRect(x: 0, y: 0, width: 250, height: 150)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 20, y: 100)
        let text = NSAttributedString(string: "Project Orion", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        ])
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        context.endPDFPage()
        context.closePDF()

        try Data("Project Orion".utf8).write(to: directory.appendingPathComponent("content.bin"))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("linked.pdf"), withDestinationURL: url)
        var criteria = AdvancedSearch()
        criteria.content = "project orion"
        XCTAssertEqual(try matches(in: directory, criteria: criteria), [try FileIdentity(url)])
    }

    private func makeDirectory() throws -> URL {
        try FileOperations.create(in: FileManager.default.temporaryDirectory.resolvingSymlinksInPath(),
                                  name: UUID().uuidString, isDirectory: true)
    }

    private func matches(in directory: URL, criteria: AdvancedSearch) throws -> [FileIdentity] {
        var entries: [FileEntry] = []
        _ = try DirectoryReader.search(in: directory, criteria: criteria, showHidden: false, cancel: CancellationFlag()) {
            entries.append(contentsOf: $0)
            XCTAssertEqual($1, 0)
        }
        return try entries.map { try FileIdentity($0.url) }
    }
}

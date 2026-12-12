import Foundation
import XCTest
@testable import FileCore

final class SystemLocationsTests: XCTestCase {
    func testSMBDirectoryDisappearanceIsDistinctFromConnectionInterruption() {
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        ])
        let interrupted = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        XCTAssertTrue(SMBMount.directoryMissing(missing))
        XCTAssertFalse(SMBMount.connectionInterrupted(missing))
        XCTAssertFalse(SMBMount.directoryMissing(interrupted))
        XCTAssertTrue(SMBMount.connectionInterrupted(interrupted))
    }

    func testCloudDownloadStateDistinguishesPlaceholderProgressAndLocalData() {
        XCTAssertEqual(CloudFileStatus.ubiquitousState(downloading: false, failed: false, status: .notDownloaded), .placeholder)
        XCTAssertEqual(CloudFileStatus.ubiquitousState(downloading: true, failed: false, status: .notDownloaded), .downloading)
        XCTAssertEqual(CloudFileStatus.ubiquitousState(downloading: false, failed: true, status: .notDownloaded), .failed)
        XCTAssertEqual(CloudFileStatus.ubiquitousState(downloading: false, failed: false, status: .downloaded), .downloaded)
        XCTAssertEqual(CloudFileStatus.ubiquitousState(downloading: false, failed: false, status: .current), .current)
    }

    func testReconnectURLKeepsShareAndDropsAccountDetails() {
        let endpoint = SMBMount.connectionURL("//user:secret@example.invalid:445/Project%20Files")
        XCTAssertEqual(endpoint?.absoluteString, "smb://example.invalid:445/Project%20Files")
        XCTAssertNil(SMBMount.connectionURL("/dev/disk1"))
    }

    func testCloudScopeUsesFullPathComponents() {
        let cloud = CloudLocations.iCloudDrive
        XCTAssertTrue(CloudLocations.contains(cloud.appendingPathComponent("file.txt")))
        let other = cloud.deletingLastPathComponent().appendingPathComponent(cloud.lastPathComponent + "-old")
        XCTAssertFalse(CloudLocations.contains(other.appendingPathComponent("file.txt")))
        XCTAssertTrue(CloudLocations.contains(CloudLocations.providerDirectory.appendingPathComponent("Provider/file.txt")))
    }
}

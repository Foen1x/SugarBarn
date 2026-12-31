import Foundation
import os

enum DirectoryMetrics {
    private static let enabled = ProcessInfo.processInfo.environment["SUGARBARN_DIRECTORY_METRICS"] == "1"
    private static let signposter = OSSignposter(subsystem: "com.sugarbarn", category: "Directory")

    static func event(_ name: StaticString, count: Int = 0) {
        guard enabled else { return }
        signposter.emitEvent(name, "\(count, privacy: .public)")
    }

    static func begin(_ name: StaticString, count: Int = 0) -> OSSignpostIntervalState? {
        guard enabled else { return nil }
        return signposter.beginInterval(name, id: signposter.makeSignpostID(), "\(count, privacy: .public)")
    }

    static func end(_ name: StaticString, _ state: OSSignpostIntervalState?) {
        if let state { signposter.endInterval(name, state) }
    }
}

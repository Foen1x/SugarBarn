import Darwin
import Foundation

public struct CommandExecution: Sendable {
    public let code: Int32
    public let output: Data
    public let error: Data

    public static func run(_ executable: URL, arguments: [String], environment: [String: String],
                    timeout: TimeInterval, cancel: CancellationFlag) throws -> Self {
        try cancel.check()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Macosplorer-command-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let stdout = try FileOperations.create(in: directory, name: "stdout", isDirectory: false)
        let stderr = try FileOperations.create(in: directory, name: "stderr", isDirectory: false)
        let output = try FileHandle(forWritingTo: stdout)
        defer { try? output.close() }
        let diagnostic = try FileHandle(forWritingTo: stderr)
        defer { try? diagnostic.close() }
        let task = Process()
        task.executableURL = executable
        task.arguments = arguments
        task.environment = environment
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = diagnostic
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        try task.run()
        let deadline = DispatchTime.now() + timeout
        while finished.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            if cancel.isCancelled || DispatchTime.now() >= deadline {
                task.terminate()
                if finished.wait(timeout: .now() + .milliseconds(250)) == .timedOut, task.isRunning {
                    kill(task.processIdentifier, SIGKILL)
                    task.waitUntilExit()
                }
                try cancel.check()
                throw FileProblem("运行 \(executable.lastPathComponent) 超时。")
            }
        }
        try cancel.check()
        return Self(code: task.terminationStatus, output: try Data(contentsOf: stdout), error: try Data(contentsOf: stderr))
    }
}

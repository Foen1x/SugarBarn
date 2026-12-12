import Darwin
import FileCore
import Foundation

guard CommandLine.arguments.count == 2,
      let socket = ProcessInfo.processInfo.environment["MACOSPLORER_ASKPASS_SOCKET"] else { exit(1) }

do {
    let response = try SSHAskPassBroker.ask(at: socket, prompt: CommandLine.arguments[1])
    guard !response.isEmpty else { exit(1) }
    FileHandle.standardOutput.write(response)
    FileHandle.standardOutput.write(Data([10]))
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}

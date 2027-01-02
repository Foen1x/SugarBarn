import CryptoKit
import Foundation

public enum FileChecksum: String, CaseIterable, Identifiable, Sendable {
    case sha256 = "SHA-256"
    case sha512 = "SHA-512"
    public var id: Self { self }

    public func compute(_ reference: FileReference, cancel: CancellationFlag) throws -> String {
        try computeVersioned(reference, cancel: cancel).digest
    }

    public func computeVersioned(_ reference: FileReference, cancel: CancellationFlag) throws -> (digest: String, identity: FileIdentity) {
        let file = try reference.resolve()
        let expected = try FileIdentity(file)
        let digest: Data
        switch self {
        case .sha256: digest = try Self.digest(SHA256(), file: file, expected: expected, cancel: cancel)
        case .sha512: digest = try Self.digest(SHA512(), file: file, expected: expected, cancel: cancel)
        }
        return (digest.map { String(format: "%02x", $0) }.joined(), expected)
    }

    static func sha256(_ file: URL, expected: FileIdentity, cancel: CancellationFlag) throws -> Data {
        try digest(SHA256(), file: file, expected: expected, cancel: cancel)
    }

    static func resourceForkSHA256(_ file: URL, expected: FileIdentity, cancel: CancellationFlag) throws -> Data? {
        let size = try DirectoryComparison.resourceForkSize(file)
        guard size > 0 else { return nil }
        let handle = try FileHandle(forReadingFrom: file.appendingPathComponent("..namedfork/rsrc"))
        defer { try? handle.close() }
        var digest = SHA256()
        var bytes = 0
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try cancel.check()
            bytes += chunk.count
            digest.update(data: chunk)
        }
        guard bytes == size, try DirectoryComparison.resourceForkSize(file) == size, try FileIdentity(file) == expected else {
            throw FileProblem("校验资源分支期间文件已变更 · \(file.path)")
        }
        return Data(digest.finalize())
    }

    private static func digest<H: HashFunction>(_ algorithm: H, file: URL, expected: FileIdentity, cancel: CancellationFlag) throws -> Data {
        try cancel.check()
        let handle = try DirectoryComparison.openRegularFile(file, expected: expected)
        defer { try? handle.close() }
        var algorithm = algorithm
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try cancel.check()
            algorithm.update(data: chunk)
        }
        try cancel.check()
        guard try FileIdentity(file) == expected else { throw FileProblem("校验期间文件已变更 · \(file.path)") }
        return Data(algorithm.finalize())
    }
}

import CoreServices
import Darwin
import FileCore
import Foundation

struct DirectoryEventRoot: Sendable {
    let display: URL
    let physical: URL

    init?(_ url: URL) {
        let display = url.standardizedFileURL
        guard let resolved = display.withUnsafeFileSystemRepresentation({ path in
            path.flatMap { realpath($0, nil) }
        }) else { return nil }
        defer { free(resolved) }
        self.display = display
        physical = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    func relativeComponents(of path: String) -> [String]? {
        let components = (path as NSString).pathComponents
        for root in [physical, display] where components.starts(with: root.pathComponents) {
            return Array(components.dropFirst(root.pathComponents.count))
        }
        return nil
    }

    func displayedPath(_ path: String) -> URL? {
        relativeComponents(of: path)?.reduce(display) { $0.appendingPathComponent($1, isDirectory: false) }
    }

    static func verify(_ url: URL, matches identity: FileIdentity) throws {
        guard try FileIdentity(url, follow: true).sameObject(as: identity) else {
            throw FileProblem("目录已被替换，请重试。")
        }
        let accessError = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return EINVAL }
            return Darwin.access(path, R_OK | X_OK) == 0 ? 0 : errno
        }
        if accessError != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(accessError), userInfo: [NSFilePathErrorKey: url.path])
        }
    }
}

struct DirectoryEvent: Sendable {
    let path: String
    let flags: UInt32

    var needsRescan: Bool {
        let mask = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        return flags & UInt32(mask) != 0
    }

    var rootChanged: Bool { flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 }

    var isFile: Bool { flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 }
    var changesAttributes: Bool {
        let mask = kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemFinderInfoMod
            | kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemXattrMod
        return flags & UInt32(mask) != 0
    }

    var changesStructure: Bool {
        let mask = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
        return flags & UInt32(mask) != 0
    }

    var changesContent: Bool {
        let mask = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified
        return flags & UInt32(mask) != 0
    }
}

final class DirectoryEvents {
    private var stream: FSEventStreamRef?

    init?(root: DirectoryEventRoot, events change: @escaping ([DirectoryEvent]) -> Void) {
        let handler = Unmanaged.passRetained(Handler(change))
        var context = FSEventStreamContext(version: 0, info: handler.toOpaque(), retain: nil, release: { info in
            if let info { Unmanaged<Handler>.fromOpaque(info).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            handler.change((0..<count).map { DirectoryEvent(path: String(cString: paths[$0]), flags: flags[$0]) })
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root.physical.path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.24,
                                               UInt32(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)) else {
            handler.release()
            return nil
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        if !FSEventStreamStart(stream) { return nil }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private final class Handler {
        let change: ([DirectoryEvent]) -> Void
        init(_ change: @escaping ([DirectoryEvent]) -> Void) { self.change = change }
    }
}

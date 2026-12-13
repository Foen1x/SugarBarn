import CoreServices
import Foundation

final class DirectoryEvents {
    private var stream: FSEventStreamRef?

    convenience init?(path: String, change: @escaping () -> Void) {
        self.init(path: path, events: { _ in change() })
    }

    init?(path: String, events change: @escaping ([String]?) -> Void) {
        let handler = Unmanaged.passRetained(Handler(change))
        var context = FSEventStreamContext(version: 0, info: handler.toOpaque(), retain: nil, release: { info in
            if let info { Unmanaged<Handler>.fromOpaque(info).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            if (0..<count).contains(where: { flags[$0] & rescan != 0 }) { handler.change(nil); return }
            let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            handler.change((0..<count).map { String(cString: paths[$0]) })
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [path] as CFArray,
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
        let change: ([String]?) -> Void
        init(_ change: @escaping ([String]?) -> Void) { self.change = change }
    }
}

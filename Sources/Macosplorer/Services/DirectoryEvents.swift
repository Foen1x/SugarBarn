import CoreServices
import Foundation

final class DirectoryEvents {
    private var stream: FSEventStreamRef?

    init?(path: String, change: @escaping () -> Void) {
        let handler = Unmanaged.passRetained(Handler(change))
        var context = FSEventStreamContext(version: 0, info: handler.toOpaque(), retain: nil, release: { info in
            if let info { Unmanaged<Handler>.fromOpaque(info).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            if let info { Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().change() }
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
        let change: () -> Void
        init(_ change: @escaping () -> Void) { self.change = change }
    }
}

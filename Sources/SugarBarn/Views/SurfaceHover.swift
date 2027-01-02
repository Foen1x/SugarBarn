import AppKit

@MainActor
protocol SurfaceHoverTarget: AnyObject {
    var hovered: Bool { get set }
}

/// One tracking area per document view, regardless of the directory size.
/// Update only the two affected reusable views, without publishing pointer moves to SwiftUI.
final class SurfaceHover: NSResponder {
    private weak var host: NSView?
    private weak var target: (any SurfaceHoverTarget)?
    private var area: NSTrackingArea?
    private var hit: ((NSPoint) -> (any SurfaceHoverTarget)?)?

    func track(_ view: NSView, hit: @escaping (NSPoint) -> (any SurfaceHoverTarget)?) {
        stop()
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
                                  owner: self, userInfo: nil)
        host = view
        self.area = area
        self.hit = hit
        view.addTrackingArea(area)
    }

    func stop() {
        if let area { host?.removeTrackingArea(area) }
        area = nil
        host = nil
        hit = nil
        clear()
    }

    func clear() {
        target?.hovered = false
        target = nil
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { clear() }

    override func mouseMoved(with event: NSEvent) {
        guard let host, let hit else { return }
        let next = hit(host.convert(event.locationInWindow, from: nil))
        guard next !== target || target?.hovered == false else { return }
        clear()
        target = next
        target?.hovered = true
    }
}

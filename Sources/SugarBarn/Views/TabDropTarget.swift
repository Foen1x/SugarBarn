import AppKit
import FileCore
import SwiftUI

struct TabDropTarget: NSViewRepresentable {
    static let selectedFont = NSFont.systemFont(ofSize: 12, weight: .bold)

    let browser: Browser
    let tab: BrowserTab
    let sleeping: Bool
    let selected: Bool
    @Environment(\.appTheme) private var theme

    func makeNSView(context: Context) -> Control { Control() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Control, context: Context) -> CGSize? {
        // Keep the button inside the space reserved for the label, even for long titles.
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateNSView(_ button: Control, context: Context) {
        button.browser = browser
        button.tab = tab
        button.sleeping = sleeping
        button.selected = selected
        button.theme = theme
        button.updateLabel()
    }

    final class Control: NSButton {
        weak var browser: Browser?
        weak var tab: BrowserTab?
        var sleeping = false
        var selected = false
        var theme = AppTheme.standard
        private var sources: [FileReference] = []
        private var destinations: [FileReference?] = []
        private var proposal: NSStackView?
        private var preview: NSPopover?
        private var previewText = ""

        init() {
            super.init(frame: .zero)
            isBordered = false
            imagePosition = .imageLeading
            cell?.usesSingleLineMode = true
            lineBreakMode = .byTruncatingTail
            alignment = .left
            target = self
            action = #selector(activate)
            registerForDraggedTypes([.fileURL])
        }

        required init?(coder: NSCoder) { nil }

        func updateLabel() {
            guard let tab else { return }
            title = proposal == nil ? tab.label : ""
            image = proposal == nil ? NSImage(systemSymbolName: sleeping ? "moon" : tab.split ? "rectangle.split.2x1" : tab.left.isRecentFiles ? "clock" : "folder",
                                              accessibilityDescription: nil) : nil
            let labelFont = selected ? TabDropTarget.selectedFont : NSFont.systemFont(ofSize: 12)
            font = labelFont
            contentTintColor = theme.palette?.buttonText
            if let color = theme.palette?.buttonText {
                attributedTitle = NSAttributedString(string: title, attributes: [.font: labelFont, .foregroundColor: color])
            }
            toolTip = tab.left.location?.url.path ?? tab.label
            setAccessibilityLabel(tab.label)
            setAccessibilityValue(selected ? "活动标签" : sleeping ? "休眠标签，点按恢复" : "标签")
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                browser?.toggleWindowMaximized()
            } else {
                super.mouseDown(with: event)
            }
        }

        @objc private func activate() {
            if let tab { browser?.activateTab(tab) }
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard let tab, let browser, tab.id != browser.activeID else { return [] }
            guard let captured = FileDragSelection.sources(for: sender), !captured.isEmpty else { return [] }
            sources = captured
            destinations = [tab.left.directory.map { FileReference($0, follow: true) }]
            if tab.split {
                destinations.append(tab.right?.directory.map { FileReference($0, follow: true) })
                showSides()
            }
            return draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard !sources.isEmpty, !destinations.isEmpty else { return [] }
            let index = hoveredSide(sender)
            let transfer = proposedTransfer(index, sender: sender)
            let rows = destinations.indices.map { offset -> String in
                let direction = destinations.count > 1 ? (offset == 0 ? "左侧 · " : "右侧 · ") : ""
                let arrow = offset == index && destinations.count > 1 ? "▸ " : ""
                if let option = proposedTransfer(offset, sender: sender) {
                    return "\(arrow)\(direction)\(option.kind.title)到 \(option.url.path)"
                }
                return "\(arrow)\(direction)\(destinations[offset]?.location.url.path ?? "没有可用目录") · 无法接收"
            }
            if let labels = proposal?.arrangedSubviews.compactMap({ $0 as? NSTextField }) {
                for (offset, label) in labels.enumerated() {
                    label.textColor = offset == index ? .controlAccentColor : .secondaryLabelColor
                }
            }
            showPreview(rows.joined(separator: "\n"))
            return transfer.map { $0.kind == .move ? .move : .copy } ?? []
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { clearDrag() }
        override func draggingEnded(_ sender: NSDraggingInfo) { clearDrag() }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            defer { clearDrag() }
            let side = hoveredSide(sender)
            guard let browser, let tab, tab.id != browser.activeID, destinations.indices.contains(side),
                  let destination = destinations[side],
                  let proposal = proposedTransfer(side, sender: sender),
                  (side == 0 ? tab.left.directory : tab.split ? tab.right?.directory : nil)?.path == proposal.url.path else { return false }
            do {
                for source in sources { _ = try source.resolve() }
                browser.operations.enqueue(sources.map { TransferItem(reference: $0) }, target: destination, kind: proposal.kind)
                return true
            } catch {
                showError("无法传输拖放项目", error.localizedDescription)
                return false
            }
        }

        private func hoveredSide(_ sender: NSDraggingInfo) -> Int {
            let point = convert(sender.draggingLocation, from: nil)
            return destinations.count == 2 && point.x >= bounds.midX ? 1 : 0
        }

        private func proposedTransfer(_ side: Int, sender: NSDraggingInfo) -> (url: URL, kind: TransferKind)? {
            guard destinations.indices.contains(side), let reference = destinations[side], let browser,
                  let url = try? reference.resolve(), browser.canWrite(url) else { return nil }
            let urls = sources.map(\.location.url)
            let modifiers = NSEvent.modifierFlags
            let kind: TransferKind
            if modifiers.contains(.option) || !sender.draggingSourceOperationMask.contains(.move) { kind = .copy }
            else if modifiers.contains(.command) { kind = .move }
            else { kind = FileOperations.defaultKind(sources: urls, target: url) }
            guard urls.allSatisfy({ (try? FileOperations.destinationAllowed(source: $0, directory: url)) != nil }),
                  kind != .move || urls.contains(where: { $0.deletingLastPathComponent().path != url.path }) else { return nil }
            return (url, kind)
        }

        private func showSides() {
            guard proposal == nil else { return }
            let stack = NSStackView(views: [NSTextField(labelWithString: "左侧"), NSTextField(labelWithString: "右侧")])
            stack.distribution = .fillEqually
            stack.alignment = .centerY
            stack.spacing = 3
            for case let field as NSTextField in stack.arrangedSubviews { field.alignment = .center; field.font = .systemFont(ofSize: 11) }
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
            proposal = stack
            updateLabel()
        }

        private func showPreview(_ text: String) {
            guard previewText != text, let window else { return }
            previewText = text
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = .systemFont(ofSize: 12)
            field.translatesAutoresizingMaskIntoConstraints = false
            let width = min(590, window.frame.width - 60)
            field.preferredMaxLayoutWidth = width - 24
            let height = max(48, field.fittingSize.height + 22)
            let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            content.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                field.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
                field.centerYAnchor.constraint(equalTo: content.centerYAnchor)
            ])
            if let preview, let controller = preview.contentViewController {
                controller.view = content
                preview.contentSize = content.frame.size
            } else {
                let controller = NSViewController()
                controller.view = content
                let preview = NSPopover()
                preview.behavior = .applicationDefined
                preview.animates = false
                preview.contentViewController = controller
                preview.contentSize = content.frame.size
                self.preview = preview
                preview.show(relativeTo: bounds, of: self, preferredEdge: .minY)
            }
        }

        private func clearDrag() {
            sources = []
            destinations = []
            preview?.close()
            preview = nil
            previewText = ""
            proposal?.removeFromSuperview()
            proposal = nil
            updateLabel()
        }
    }
}

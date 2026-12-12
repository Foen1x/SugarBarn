import AppKit
import FileCore
import Quartz

@MainActor
final class FilePreview: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let entries: [FileEntry]
    private let onClose: () -> Void
    private weak var panel: QLPreviewPanel?
    var visible: Bool { panel?.isVisible == true }

    init(entries: [FileEntry], onClose: @escaping () -> Void) {
        self.entries = entries
        self.onClose = onClose
    }

    func show() -> Bool {
        guard let panel = QLPreviewPanel.shared() else { return false }
        self.panel = panel
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    func close() { panel?.close() }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { entries.count }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        entries[index].url as NSURL
    }

    func windowWillClose(_ notification: Notification) {
        panel?.dataSource = nil
        panel?.delegate = nil
        onClose()
    }
}

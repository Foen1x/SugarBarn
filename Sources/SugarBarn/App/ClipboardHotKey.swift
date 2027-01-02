import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
@Observable
final class ClipboardHotKey {
    static let shared = ClipboardHotKey()
    nonisolated static let action = "clipboardHistory"
    private static let signature: OSType = 0x53424348
    private var handler: EventHandlerRef?
    // Keep reporting the registration outside the temporary recording pause.
    private(set) var isGlobal = false
    private var registration: EventHotKeyRef?
    private var keyboardObserver: NSObjectProtocol?
    private var localMonitor: Any?
    private var isRecordingShortcut = false
    private var binding = ShortcutBinding.unassigned
    private var panel: NSPanel?

    func start(using binding: ShortcutBinding) {
        guard handler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == 0x53424348, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in ClipboardHotKey.shared.show() }
            return noErr
        }, 1, &eventType, nil, &handler)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !isRecordingShortcut, registration == nil, ShortcutBinding(event: event) == self.binding,
                  !event.isARepeat else {
                return event
            }
            // The shortcut editor must receive the keystroke when recording a binding.
            if event.window?.attachedSheet != nil || event.window?.isSheet == true { return event }
            self.show()
            return nil
        }
        keyboardObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.register() }
        }
        update(binding)
    }

    func update(_ binding: ShortcutBinding) {
        self.binding = binding
        register()
    }

    private func register() {
        if let registration { UnregisterEventHotKey(registration); self.registration = nil }
        guard !isRecordingShortcut else { return }
        defer { isGlobal = registration != nil }
        guard handler != nil, binding.isAssignable, let code = keyCode(for: binding.key) else { return }
        let flags = NSEvent.ModifierFlags(rawValue: binding.modifiers)
        let modifiers = [(NSEvent.ModifierFlags.command, cmdKey), (.option, optionKey), (.control, controlKey), (.shift, shiftKey)]
            .reduce(UInt32(0)) { $0 | (flags.contains($1.0) ? UInt32($1.1) : 0) }
        RegisterEventHotKey(code, modifiers, EventHotKeyID(signature: Self.signature, id: 1),
                            GetApplicationEventTarget(), 0, &registration)
    }

    func show() {
        if let panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let reference = NSApp.orderedWindows.first { $0.title == "SugarBarn" }
            ?? NSApp.windows.first { $0.title == "SugarBarn" }
        let screen = reference?.screen ?? NSScreen.main
        let size = reference?.contentView?.bounds.size ?? CGSize(width: 910, height: 565)
        let available = screen?.visibleFrame.size ?? size
        let referenceSize = CGSize(width: min(size.width, available.width), height: min(size.height, available.height))
        let frame = CGRect(origin: .zero, size: CGSize(width: referenceSize.width * 0.8, height: referenceSize.height * 0.8))
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false, screen: screen)
        panel.title = "剪贴板历史"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: WindowContent(size: referenceSize) { [weak panel] in
            panel?.close()
        })
        self.panel = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func setRecordingShortcut(_ recording: Bool) {
        isRecordingShortcut = recording
        register()
    }

    private struct WindowContent: View {
        let size: CGSize
        let closePanel: () -> Void

        var body: some View {
            ClipboardHistoryPanel(windowSize: size, closePanel: closePanel)
                .appTheme(Library.shared.settings.selectedTheme)
        }
    }

    private func keyCode(for key: String) -> UInt32? {
        if let special = ShortcutBinding.specialKeys.first(where: { $0.value == key }) { return UInt32(special.key) }
        guard let input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        for code in UInt16(0)...127 {
            var deadKey: UInt32 = 0
            var count = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let result = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKey, chars.count, &count, &chars)
            if result == noErr, String(decoding: chars.prefix(count), as: UTF16.self).lowercased() == key { return UInt32(code) }
        }
        return nil
    }
}

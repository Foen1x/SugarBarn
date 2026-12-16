import AppKit
import CoreServices
import Darwin
import FileCore
import SwiftUI

enum DefaultFileBrowser {
    private static let key = "NSFileViewer" as CFString

    static var isEnabled: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
                                      kCFPreferencesAnyHost) as? String == id
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard let id = Bundle.main.bundleIdentifier, Bundle.main.bundleURL.pathExtension == "app" else {
            throw FileProblem("请从 SugarBarn.app 启动后再设置默认文件浏览器。")
        }
        guard enabled != isEnabled else { return }
        CFPreferencesSetValue(key, enabled ? id as CFString : nil, kCFPreferencesAnyApplication,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
              isEnabled == enabled else {
            throw FileProblem("无法更新系统默认文件浏览器。")
        }
    }
}

@MainActor
final class FileBrowserRequests {
    static let shared = FileBrowserRequests()

    private let browsers = NSMapTable<NSWindow, Browser>.weakToWeakObjects()
    private var openWindow: OpenWindowAction?
    private var openingWindow = false
    private var pending: [(urls: [URL], reveal: Bool)] = []

    func attach(_ window: NSWindow, browser: Browser, openWindow: OpenWindowAction?) {
        browsers.setObject(browser, forKey: window)
        self.openWindow = openWindow
        openingWindow = false
        scheduleDelivery()
    }

    func detach(_ window: NSWindow) {
        browsers.removeObject(forKey: window)
    }

    func enqueue(_ urls: [URL], reveal: Bool = false) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        pending.append((files, reveal))
        scheduleDelivery()
    }

    @objc func reveal(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let value = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return }
        let items = value.descriptorType == DescType(typeAEList)
            ? (0..<value.numberOfItems).compactMap { value.atIndex($0 + 1)?.fileURLValue }
            : [value.fileURLValue].compactMap { $0 }
        enqueue(items, reveal: true)
    }

    private func scheduleDelivery() {
        guard !pending.isEmpty else { return }
        DispatchQueue.main.async { self.deliver() }
    }

    private func deliver() {
        guard !pending.isEmpty else { return }
        let windows = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 } + NSApp.orderedWindows
        let window = windows.first { browsers.object(forKey: $0) != nil }
            ?? browsers.keyEnumerator().nextObject() as? NSWindow
        guard let window, let browser = browsers.object(forKey: window) else {
            if let openWindow, !openingWindow {
                openingWindow = true
                openWindow(id: "browser", value: UUID())
            }
            return
        }
        let requests = pending
        pending.removeAll()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        for request in requests {
            let targets = Self.destinations(for: request.urls, reveal: request.reveal)
            for (index, target) in targets.enumerated() {
                let location = LocationReference(target.directory)
                if index > 0 { browser.openTab(location) }
                browser.navigate(location, selecting: target.selection)
            }
        }
    }

    static func destinations(for urls: [URL], reveal: Bool) -> [(directory: URL, selection: Set<String>)] {
        var directories: [URL] = []
        var selections: [URL: Set<String>] = [:]
        for item in urls where item.isFileURL {
            let url = item.standardizedFileURL
            let attributes = reveal ? nil : try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let opensDirectory = url.path == "/" || (attributes?.isDirectory == true && attributes?.isPackage != true)
            let parent = opensDirectory ? url : url.deletingLastPathComponent()
            let directory = directoryURL(for: parent)
            if selections[directory] == nil {
                directories.append(directory)
                selections[directory] = []
            }
            if !opensDirectory { selections[directory]?.insert(directory.appendingPathComponent(url.lastPathComponent).path) }
        }
        return directories.map { ($0, selections[$0] ?? []) }
    }

    private static func directoryURL(for url: URL) -> URL {
        // Directory enumeration reports resolved parents, including /private/tmp for /tmp.
        let resolved = url.withUnsafeFileSystemRepresentation { path in path.flatMap { realpath($0, nil) } }
        guard let resolved else { return url }
        defer { free(resolved) }
        return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
    }
}

import AppKit
import CoreServices
import Darwin
import FileCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum DefaultFileBrowser {
    private static let key = "NSFileViewer" as CFString

    private static var fileViewer: String? {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
                                      kCFPreferencesAnyHost) as? String
    }

    private static var folderHandler: String? {
        NSWorkspace.shared.urlForApplication(toOpen: UTType.folder)
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
    }

    static var isEnabled: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return fileViewer == id && folderHandler == id
    }

    static func setEnabled(_ enabled: Bool) async throws {
        guard let id = Bundle.main.bundleIdentifier, Bundle.main.bundleURL.pathExtension == "app" else {
            throw FileProblem("请从 SugarBarn.app 启动后再设置默认文件浏览器。")
        }
        if enabled, folderHandler != id {
            try await setFolderHandler(Bundle.main.bundleURL)
            guard folderHandler == id else { throw FileProblem("无法将 SugarBarn 设为目录默认打开方式。") }
        } else if !enabled, folderHandler == id {
            guard let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                throw FileProblem("无法找到访达。")
            }
            try await setFolderHandler(finder)
            guard folderHandler == "com.apple.finder" else { throw FileProblem("无法恢复访达为目录默认打开方式。") }
        }
        if enabled ? fileViewer != id : fileViewer == id {
            CFPreferencesSetValue(key, enabled ? id as CFString : nil, kCFPreferencesAnyApplication,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            guard CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
                throw FileProblem("无法更新系统文件定位设置。")
            }
        }
        guard enabled ? isEnabled : (fileViewer != id && folderHandler != id) else {
            throw FileProblem("无法更新系统默认文件浏览器。")
        }
    }

    private static func setFolderHandler(_ application: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.setDefaultApplication(at: application, toOpen: .folder) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
}

@MainActor
enum FinderInformation {
    static func show(_ urls: [URL]) throws {
        let source = """
        on run targets
            repeat with targetItem in targets
                if (count of targetItem) is 1 then
                    set targetFile to POSIX file (item 1 of targetItem) as alias
                    tell application id "com.apple.finder" to open information window of targetFile
                else
                    set parentFolder to POSIX file (item 1 of targetItem) as alias
                    set itemName to item 2 of targetItem
                    tell application id "com.apple.finder" to open information window of item itemName of folder parentFolder
                end if
            end repeat
            tell application id "com.apple.finder" to activate
        end run
        """
        guard let script = NSAppleScript(source: source) else {
            throw FileProblem("无法创建访达简介请求。")
        }
        let targets = NSAppleEventDescriptor.list()
        for (index, url) in urls.enumerated() {
            let target = NSAppleEventDescriptor.list()
            let isLink = try FileIdentity(url).symbolicLink
            let isAlias = (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true
            if isLink || isAlias {
                // Resolve the parent so Finder inspects the link's directory entry.
                target.insert(NSAppleEventDescriptor(string: url.deletingLastPathComponent().path), at: 1)
                target.insert(NSAppleEventDescriptor(string: url.lastPathComponent.replacingOccurrences(of: ":", with: "/")), at: 2)
            } else {
                target.insert(NSAppleEventDescriptor(string: url.path), at: 1)
            }
            targets.insert(target, at: index + 1)
        }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(targets, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        script.executeAppleEvent(event, error: &error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == Int(errAEEventNotPermitted) {
                throw FileProblem("请在系统设置 → 隐私与安全性 → 自动化中允许 SugarBarn 控制访达。")
            }
            throw FileProblem(error[NSAppleScript.errorMessage] as? String ?? "访达无法显示项目简介。")
        }
    }
}

@MainActor
final class FileBrowserRequests {
    static let shared = FileBrowserRequests()

    private weak var window: NSWindow?
    var visibleBrowser: Browser? { window?.isVisible == true ? browser : nil }
    private weak var browser: Browser?
    private var openWindow: OpenWindowAction?
    private var openingWindow = false
    private var pending: [(urls: [URL], reveal: Bool, opensNewTab: Bool)] = []

    func attach(_ window: NSWindow, browser: Browser, openWindow: OpenWindowAction?) {
        self.window = window
        self.browser = browser
        self.openWindow = openWindow
        openingWindow = false
        scheduleDelivery()
    }

    func show(_ source: Browser) {
        if browser === source { window?.makeKeyAndOrderFront(nil) }
    }

    func detach(_ window: NSWindow) {
        guard self.window === window else { return }
        self.window = nil
        browser = nil
    }

    func enqueue(_ urls: [URL], reveal: Bool = false) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        pending.append((files, reveal, window != nil))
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
        guard let window, let browser else {
            if let openWindow, !openingWindow {
                openingWindow = true
                openWindow(id: SugarBarnApp.browserWindowID)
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
                if request.opensNewTab || index > 0 { browser.openTab(location) }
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

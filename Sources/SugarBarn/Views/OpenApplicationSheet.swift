import AppKit
import FileCore
import SwiftUI
import UniformTypeIdentifiers

struct OpenApplicationRequest: Identifiable {
    let id = UUID()
    let entry: FileEntry
    let reference: FileReference
    let setsDefault: Bool

    init(entry: FileEntry, setsDefault: Bool) {
        self.entry = entry
        self.reference = FileReference(entry.url)
        self.setsDefault = setsDefault
    }

    func resolveFile() throws -> URL {
        let url = try reference.resolve()
        if setsDefault {
            let resolved = url.resolvingSymlinksInPath()
            guard !(try FileEntry(resolved).browsable) else { throw FileProblem("请选择文件。") }
        }
        return url
    }
}

enum OpenApplicationScope: String, CaseIterable, Identifiable {
    case file = "仅此文件"
    case type = "所有同类型文件"
    var id: Self { self }
}

struct OpenApplicationSheet: View {
    let browser: Browser
    let request: OpenApplicationRequest
    @Environment(\.dismiss) private var dismiss
    @State private var applications: [URL] = []
    @State private var selected: URL?
    @State private var fileDefault: URL?
    @State private var typeDefault: URL?
    @State private var contentType: UTType?
    @State private var scope: OpenApplicationScope = .file
    @State private var applying = false
    @State private var issue: String?

    private var currentDefault: URL? {
        request.setsDefault && scope == .type ? typeDefault : fileDefault
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.setsDefault ? "选择类型打开方式" : "选择本次打开方式").font(.title2)
            HStack(spacing: 9) {
                Image(nsImage: IconCache.icon(for: request.entry)).resizable().frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.entry.name).font(.headline).lineLimit(1)
                    Text(request.entry.type).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if request.setsDefault {
                Picker("生效范围", selection: $scope) {
                    ForEach(OpenApplicationScope.allCases) { choice in
                        Text(choice.rawValue).tag(choice).disabled(choice == .type && contentType == nil)
                    }
                }
                .pickerStyle(.radioGroup)
                Text(scope == .file ? "仅修改此文件的默认打开应用。" : "修改系统中此文件类型的默认打开应用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            List(selection: $selected) {
                ForEach(applications, id: \.self) { application in
                    HStack(spacing: 8) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: application.path))
                            .resizable().frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(applicationName(application))
                            Text(application.deletingLastPathComponent().path)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if application == currentDefault {
                            Text("当前默认").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(application)
                }
            }
            .overlay {
                if applications.isEmpty {
                    Text("没有找到兼容应用，请选择其他应用。").foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            if let issue {
                Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("其他应用…", action: chooseOther)
                Spacer()
                if applying { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.setsDefault ? "设置默认应用" : "打开", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == nil || applying || (request.setsDefault && scope == .type && contentType == nil))
            }
        }
        .padding(20)
        .frame(width: 530, height: request.setsDefault ? 460 : 375)
        .disabled(applying)
        .interactiveDismissDisabled(applying)
        .task { loadApplications() }
    }

    private func applicationName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path)
    }

    private func loadApplications() {
        do {
            let file = try request.resolveFile()
            let workspace = NSWorkspace.shared
            contentType = try file.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType
            fileDefault = workspace.urlForApplication(toOpen: file)
            typeDefault = contentType.flatMap { workspace.urlForApplication(toOpen: $0) }
            var choices = Set(workspace.urlsForApplications(toOpen: file))
            if let fileDefault { choices.insert(fileDefault) }
            if request.setsDefault, let contentType {
                choices.formUnion(workspace.urlsForApplications(toOpen: contentType))
                if let typeDefault { choices.insert(typeDefault) }
            }
            applications = choices.sorted { lhs, rhs in
                let order = applicationName(lhs).localizedStandardCompare(applicationName(rhs))
                return order == .orderedSame ? lhs.path < rhs.path : order == .orderedAscending
            }
            selected = fileDefault ?? applications.first
        } catch { issue = error.localizedDescription }
    }

    private func chooseOther() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择打开「\(request.entry.name)」的应用"
        guard panel.runModal() == .OK, let application = panel.url else { return }
        if !applications.contains(application) { applications.append(application) }
        selected = application
        issue = nil
    }

    private func apply() {
        guard !applying, let application = selected else { return }
        applying = true
        issue = nil
        let chosenScope = scope
        Task { @MainActor in
            defer { applying = false }
            do {
                let file = try request.resolveFile()
                let workspace = NSWorkspace.shared
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let completion: @Sendable (Error?) -> Void = { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                    if request.setsDefault {
                        if chosenScope == .type {
                            workspace.setDefaultApplication(at: application, toOpenContentTypeOfFileAt: file.resolvingSymlinksInPath(), completion: completion)
                        } else {
                            workspace.setDefaultApplication(at: application, toOpenFileAt: file, completion: completion)
                        }
                    } else {
                        workspace.open([file], withApplicationAt: application, configuration: .init()) { _, error in completion(error) }
                    }
                }
                if request.setsDefault {
                    if chosenScope == .type, let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType {
                        FileDetailCache.shared.invalidateApplications(type: type.identifier)
                        var change = DirectoryChange()
                        change.applications = [type.identifier]
                        DirectoryChanges.shared.submit(change)
                    } else {
                        DirectoryChanges.shared.submit(DirectoryChange(paths: [file], effect: .attributes, immediate: true))
                    }
                    browser.operations.notice = OperationNotice(title: "已将\(chosenScope.rawValue)的默认应用设为 \(applicationName(application))")
                } else {
                    browser.library.recordOpened(file)
                }
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

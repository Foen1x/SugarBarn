import AppKit
import FileCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct RemoteTransferDrop: DropDelegate {
    let browser: Browser
    let pane: Pane
    let location: RemoteLocation

    private var kind: TransferKind {
        !FileDragSelection.references.isEmpty && NSEvent.modifierFlags.contains(.command) ? .move : .copy
    }

    func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let current = kind
        let issue = restriction(for: current)
        let message = issue ?? label(for: current)
        if browser.dragMessage != message { browser.dragMessage = message }
        return DropProposal(operation: issue == nil ? (current == .move ? .move : .copy) : .forbidden)
    }

    func dropExited(info: DropInfo) { browser.dragMessage = nil }

    func performDrop(info: DropInfo) -> Bool {
        let current = kind
        browser.dragMessage = nil
        if let issue = restriction(for: current) {
            browser.dragMessage = issue
            return false
        }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        guard let mapping = pane.remoteMapping, let endpoint = RemoteSessions.shared.endpoint(for: mapping)?.peer else { return false }
        let dragSources = FileDragSelection.references
        let collector = DroppedFileURLs(count: providers.count) { result in
            do {
                let urls = try result.get()
                guard pane.remoteLocation == location, pane.remoteMapping == mapping,
                      RemoteSessions.shared.endpoint(for: mapping)?.peer == endpoint else {
                    throw FileProblem("远程拖放目标已改变")
                }
                _ = browser.enqueueUpload(urls, to: location, kind: current, dragSources: dragSources)
            } catch { showError("无法开始上传", error.localizedDescription) }
        }
        for (index, provider) in providers.enumerated() {
            _ = provider.loadDataRepresentation(for: .fileURL) { data, error in
                Task { @MainActor in
                    if let error { collector.receive(.failure(error), at: index) }
                    else if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                        collector.receive(.success(url), at: index)
                    } else {
                        collector.receive(.failure(FileProblem("拖入选区含无法读取的本机项目")), at: index)
                    }
                }
            }
        }
        return true
    }

    private func restriction(for kind: TransferKind) -> String? {
        guard pane.remoteLocation == location, let mapping = pane.remoteMapping,
              RemoteSessions.shared.endpoint(for: mapping) != nil else { return "远程目标未连接" }
        if mapping.readOnly { return "远程目标为只读" }
        do {
            for reference in FileDragSelection.references.values {
                let url = reference.location.url
                _ = try browser.uploadSourceIdentity(url, kind: kind, reference: reference)
            }
            return nil
        } catch { return error.localizedDescription }
    }

    private func label(for kind: TransferKind) -> String {
        let host = pane.remoteMapping.flatMap { RemoteSessions.shared.endpoint(for: $0)?.host } ?? ""
        return (kind == .move ? "移动到 " : "上传副本到 ") + host + " · " + location.path.absolute
    }
}

@MainActor
private final class DroppedFileURLs {
    private var urls: [URL?]
    private var remaining: Int
    private var completion: ((Result<[URL], any Error>) -> Void)?

    init(count: Int, completion: @escaping (Result<[URL], any Error>) -> Void) {
        urls = Array(repeating: nil, count: count)
        remaining = count
        self.completion = completion
    }

    func receive(_ item: Result<URL, any Error>, at index: Int) {
        guard let completion else { return }
        switch item {
        case .failure(let error):
            self.completion = nil
            completion(.failure(error))
        case .success(let url):
            urls[index] = url
            remaining -= 1
            if remaining == 0 {
                self.completion = nil
                completion(.success(urls.compactMap { $0 }))
            }
        }
    }
}

@MainActor
enum RemoteDragSession {
    private(set) static var current: RemoteDrag?

    static func begin(_ payload: RemoteDrag) -> NSItemProvider {
        current = payload
        let provider = NSItemProvider()
        provider.suggestedName = payload.id.uuidString
        if let data = try? JSONEncoder().encode(payload) {
            provider.registerDataRepresentation(forTypeIdentifier: RemoteDrag.type.identifier, visibility: .ownProcess) { callback in
                callback(data, nil)
                return nil
            }
        }
        return provider
    }

    static func claim(_ id: UUID) -> Bool {
        guard current?.id == id else { return false }
        current = nil
        return true
    }
}

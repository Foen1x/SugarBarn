import CoreServices
import Foundation
import FileCore

@MainActor
final class RecentFilesQuery {
    private let query = NSMetadataQuery()
    private var observer: NSObjectProtocol?
    private var timeout: Task<Void, Never>?
    private var completion: ((Result<[URL], Error>) -> Void)?
    private static let dateKey = kMDItemLastUsedDate as String
    private static let pathKey = kMDItemPath as String

    func start(completion: @escaping (Result<[URL], Error>) -> Void) {
        self.completion = completion
        let cutoff = Date.now.addingTimeInterval(-30 * 24 * 60 * 60)
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        query.predicate = NSPredicate(format: "%K >= %@ AND NOT (ANY %K == %@)",
                                     Self.dateKey, cutoff as NSDate, kMDItemContentTypeTree as String, "public.folder")
        query.sortDescriptors = [NSSortDescriptor(key: Self.dateKey, ascending: false)]
        observer = NotificationCenter.default.addObserver(forName: .NSMetadataQueryDidFinishGathering,
                                                          object: query, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.completion != nil else { return }
                var paths: [URL] = []
                self.query.enumerateResults { result, index, stop in
                    if let item = result as? NSMetadataItem,
                       let path = item.value(forAttribute: Self.pathKey) as? String {
                        paths.append(URL(fileURLWithPath: path))
                    }
                    if index == 499 { stop.pointee = true }
                }
                self.finish(.success(paths))
            }
        }
        if !query.start() {
            finish(.failure(FileProblem("无法读取 Spotlight 的最近访问记录。")))
        } else if self.completion != nil {
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.finish(.failure(FileProblem("读取 Spotlight 的最近访问记录超时，可刷新重试。")))
            }
        }
    }

    private func finish(_ result: Result<[URL], Error>) {
        guard let completion else { return }
        cancel()
        completion(result)
    }

    func cancel() {
        completion = nil
        timeout?.cancel()
        timeout = nil
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        query.stop()
    }

    deinit {
        timeout?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        query.stop()
    }
}

import Foundation
import SwiftData

/// 自动换源：由用户点击「书籍来源」触发，系统自己找源、比书、比章节，最后只提交一个结果。
///
/// 换源事务完全复用 M16：`RemoteSourceSwitchService.prepare` 负责拉详情、拉目录、
/// 匹配章节，`RemoteSourceSwitchCoordinator.commit` 负责写入与回滚。
/// 这里只做「挑哪个源」，不做任何匹配或进度迁移的实现。
@MainActor
final class AutoSourceSwitchViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case searching
        case matching(String)
        case chapters(String)
        case migrating(String)
        case succeeded(source: String, chapterCount: Int)
        case notFound(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isRunning = false

    var isFailure: Bool {
        switch phase {
        case .notFound, .failed: return true
        default: return false
        }
    }

    /// 状态文案，nil 表示还没开始过，界面维持原样。
    var statusText: String? {
        switch phase {
        case .idle: return nil
        case .searching: return "正在寻找可用书源…"
        case .matching(let name): return "正在匹配书籍：\(name)"
        case .chapters(let name): return "正在读取目录：\(name)"
        case .migrating(let name): return "正在迁移阅读进度：\(name)"
        case .succeeded(let name, let count): return "已切换到 \(name)（\(count) 章）"
        case .notFound(let reason): return reason
        case .failed(let reason): return reason
        }
    }

    func reset() {
        guard !isRunning else { return }
        phase = .idle
    }

    func run(book: Book, context: ModelContext) async {
        guard !isRunning, let link = book.remoteLink else { return }
        isRunning = true
        phase = .searching
        defer { isRunning = false }

        let originCount = max(book.remoteChapterCount, 1)
        let origin = SourceSwitchOrigin(link: link,
                                        chapterKey: book.remoteChapterKey,
                                        chapterIndex: book.lastReadChapter,
                                        chapterCount: originCount,
                                        characterOffset: book.lastReadCharOffset)

        // 候选：启用、可搜索、且不是当前来源。
        let sources = BookSourceStore.shared.enabledSources.filter {
            AutoSourceSwitchPolicy.isSelectableSource(url: $0.sourceURL,
                                                      currentURL: link.sourceURL,
                                                      enabled: $0.enabled,
                                                      searchable: BookSourceMaintenance.canSearch($0))
        }
        guard !sources.isEmpty else {
            phase = .notFound("没有其他可用书源，已保留原书源")
            return
        }

        let searchResults = await searchAll(keyword: link.bookName, sources: sources)
        guard !Task.isCancelled else { return }

        var matched: [(source: BookSource, book: RemoteBook)] = []
        for (source, books) in searchResults {
            for hit in books where AutoSourceSwitchPolicy.sameBook(title: link.bookName,
                                                                   author: link.author,
                                                                   otherTitle: hit.name,
                                                                   otherAuthor: hit.author) {
                matched.append((source, hit))
            }
        }
        guard !matched.isEmpty else {
            phase = .notFound("没有找到同名书籍，已保留原书源")
            return
        }

        // 书名完全一致的排前面，减少无谓的目录请求。
        let targetTitle = AutoSourceSwitchPolicy.normalizeTitle(link.bookName)
        matched.sort { lhs, rhs in
            let l = AutoSourceSwitchPolicy.normalizeTitle(lhs.book.name) == targetTitle
            let r = AutoSourceSwitchPolicy.normalizeTitle(rhs.book.name) == targetTitle
            return l && !r
        }

        var candidates: [(plan: RemoteSourceSwitchPlan, score: Double, name: String)] = []
        var lastReason = ""
        for (source, hit) in matched.prefix(AutoSourceSwitchPolicy.maxCandidatesToInspect) {
            guard !Task.isCancelled else { return }
            phase = .chapters(source.name)
            do {
                let plan = try await RemoteSourceSwitchService.prepare(origin: origin,
                                                                       book: hit,
                                                                       targetSource: source)
                guard !Task.isCancelled else { return }
                phase = .matching(source.name)
                let candidate = AutoSourceSwitchPolicy.Candidate(sourceName: source.name,
                                                                 sourceURL: source.sourceURL,
                                                                 chapterCount: plan.targetChapterCount,
                                                                 matchKind: plan.match.kind,
                                                                 confidence: plan.match.confidence)
                if AutoSourceSwitchPolicy.accepts(candidate, originChapterCount: originCount) {
                    candidates.append((plan,
                                       AutoSourceSwitchPolicy.score(candidate, originChapterCount: originCount),
                                       source.name))
                } else {
                    lastReason = "《\(source.name)》章节匹配不足（\(plan.match.kind.rawValue)），已跳过"
                }
            } catch {
                lastReason = "《\(source.name)》暂时不可用，已跳过"
            }
        }

        guard let best = candidates.max(by: { $0.score < $1.score }) else {
            phase = .notFound(lastReason.isEmpty
                              ? "没有找到匹配度足够高的书源，已保留原书源"
                              : "\(lastReason)；已保留原书源")
            return
        }

        phase = .migrating(best.name)
        do {
            try RemoteSourceSwitchCoordinator.commit(plan: best.plan,
                                                     book: book,
                                                     oldLink: link,
                                                     context: context)
            phase = .succeeded(source: best.name, chapterCount: best.plan.targetChapterCount)
        } catch {
            phase = .failed("换源失败，已保留原书源：\(error.localizedDescription)")
        }
    }

    /// 限流并发搜索：一次最多 4 个书源，避免把 20 多个站点同时打满。
    private func searchAll(keyword: String, sources: [BookSource]) async -> [(BookSource, [RemoteBook])] {
        let limit = 4
        return await withTaskGroup(of: (BookSource, [RemoteBook]).self) { group in
            var results: [(BookSource, [RemoteBook])] = []
            var iterator = sources.makeIterator()

            func addNext() {
                guard let source = iterator.next() else { return }
                group.addTask {
                    let hits = (try? await BookSourceService.shared.search(keyword: keyword,
                                                                           source: source)) ?? []
                    return (source, hits)
                }
            }

            for _ in 0..<limit { addNext() }
            for await result in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                results.append(result)
                addNext()
            }
            return results
        }
    }
}

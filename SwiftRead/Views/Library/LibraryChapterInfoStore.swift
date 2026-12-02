import Foundation

/// 书架列表视图的章节信息缓存：每本书只解析一次目录，滚动时不再重复读取 EPUB。
@MainActor
final class LibraryChapterInfoStore: ObservableObject {
    struct Info: Equatable {
        /// 完整章节标题列表，索引与 Book.lastReadChapter 对应。
        let titles: [String]
        let lastTitle: String?
    }

    @Published private(set) var infos: [UUID: Info] = [:]
    @Published private(set) var loading: Set<UUID> = []
    private var failed: Set<UUID> = []

    func info(for id: UUID) -> Info? { infos[id] }
    func isLoading(_ id: UUID) -> Bool { loading.contains(id) }
    func hasFailed(_ id: UUID) -> Bool { failed.contains(id) }

    /// 只在首次出现时解析一次；失败也会记录，避免滚动时反复尝试。
    func load(for book: Book) {
        let id = book.id
        guard infos[id] == nil, !loading.contains(id), !failed.contains(id) else { return }
        loading.insert(id)
        Task { @MainActor in
            defer { loading.remove(id) }
            do {
                let document = try BookDocumentFactory.makeDocument(for: book)
                let chapters = document.chapters
                let lastTitle = chapters.last(where: { !$0.isContinuation })?.title
                    ?? chapters.last?.title
                infos[id] = Info(titles: chapters.map(\.title), lastTitle: lastTitle)
            } catch {
                failed.insert(id)
            }
        }
    }

    func clear() {
        infos.removeAll()
        loading.removeAll()
        failed.removeAll()
    }
}

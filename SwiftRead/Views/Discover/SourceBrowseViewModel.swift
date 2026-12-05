import Foundation
import Combine

/// 单个书源的分类 + 书籍浏览状态。
///
/// 每个书源页面一个实例：分类、选中分类、书籍、分页都只属于当前书源，
/// 不同书源之间不共享任何状态；同时用代次令牌保证「旧请求不覆盖新页面」。
@MainActor
final class SourceBrowseViewModel: ObservableObject {
    typealias CategoriesLoader = (BookSource) async -> [BookSourceCategory]
    typealias BooksLoader = (BookSourceCategory, BookSource, Int, Bool) async throws -> [RemoteBook]

    /// 当前书源（页面打开时的快照；是否仍启用由外部 `markSourceUnavailable()` 通知）。
    let source: BookSource

    @Published private(set) var categories: [BookSourceCategory] = []
    @Published private(set) var selectedCategory: BookSourceCategory?
    @Published private(set) var books: [RemoteBook] = []
    @Published private(set) var isLoading = false
    @Published private(set) var categoriesLoading = false
    @Published private(set) var errorMessage: String?
    /// 分类本身取不到（与「分类下没有书」是两件事）。
    @Published private(set) var categoriesFailed = false
    /// 书源在使用过程中被禁用：停止请求、清空数据，由页面提示并返回。
    @Published private(set) var sourceUnavailableReason: String?

    private let categoriesLoader: CategoriesLoader
    private let booksLoader: BooksLoader
    private let defaults: UserDefaults
    /// 分类选择按书源稳定键记住，返回同一书源时恢复。
    private let categoryKey: String
    /// 每次加载自增；旧请求回来时代次不符，直接丢弃。
    private var generation = 0

    init(source: BookSource,
         defaults: UserDefaults = .standard,
         categoriesLoader: @escaping CategoriesLoader = { source in
             await BookSourceService.shared.categoriesAsync(for: source)
         },
         booksLoader: @escaping BooksLoader = { category, source, page, force in
             try await BookSourceService.shared.books(in: category,
                                                       source: source,
                                                       page: page,
                                                       forceRefresh: force)
         }) {
        self.source = source
        self.defaults = defaults
        self.categoriesLoader = categoriesLoader
        self.booksLoader = booksLoader
        self.categoryKey = "discover.category.\(source.dedupeKey)"
    }

    var sourceID: UUID { source.id }
    var isUnavailable: Bool { sourceUnavailableReason != nil }

    // MARK: - 加载

    /// 首次进入：先取分类，再取选中分类的书。
    func start() async {
        guard !isUnavailable else { return }
        generation += 1
        let token = generation
        categoriesLoading = true
        errorMessage = nil
        categoriesFailed = false

        let loaded = await categoriesLoader(source)
        guard token == generation, !isUnavailable else { return }
        categoriesLoading = false
        categories = loaded

        guard !loaded.isEmpty else {
            selectedCategory = nil
            books = []
            return
        }
        // 分组标题（url 为空）只作分隔，不能作为请求分类。
        let requestable = loaded.filter { !$0.url.isEmpty }
        let storedName = defaults.string(forKey: categoryKey)
        let restored = storedName.flatMap { name in loaded.first { $0.name == name } }
        selectedCategory = restored ?? requestable.first ?? loaded.first
        await loadBooks(reset: true, force: false)
    }

    /// 分类切换：只换当前分类，不动书源。
    func select(_ category: BookSourceCategory) async {
        guard !isUnavailable, selectedCategory?.name != category.name else { return }
        selectedCategory = category
        defaults.set(category.name, forKey: categoryKey)
        books = []
        errorMessage = nil
        await loadBooks(reset: true, force: false)
    }

    /// 下拉刷新 / 失败重试。
    func reload() async {
        guard !isUnavailable else { return }
        if categories.isEmpty {
            await start()
            return
        }
        await loadBooks(reset: true, force: true)
    }

    private func loadBooks(reset: Bool, force: Bool) async {
        guard let category = selectedCategory else { return }
        generation += 1
        let token = generation
        if reset { books = [] }
        isLoading = true
        errorMessage = nil

        do {
            let result = try await booksLoader(category, source, 1, force)
            guard token == generation, !isUnavailable else { return }
            books = result
            isLoading = false
        } catch {
            guard token == generation, !isUnavailable else { return }
            isLoading = false
            if books.isEmpty {
                if categories.isEmpty { categoriesFailed = true }
                errorMessage = error.localizedDescription
            } else {
                // 已有内容时保留页面，只提示失败，不把整页清空。
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - 书源状态

    /// 书源被禁用或删除：立刻让在途请求失效，不再发送新请求。
    func markSourceUnavailable(reason: String = "该书源已停用，已停止加载。") {
        guard !isUnavailable else { return }
        generation += 1
        sourceUnavailableReason = reason
        isLoading = false
        categoriesLoading = false
        errorMessage = nil
        books = []
        categories = []
        selectedCategory = nil
    }
}

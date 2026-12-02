import Foundation
import SwiftUI
import SwiftData
import UIKit
import Combine

struct PageSnapshot: Identifiable {
    let chapterIndex: Int
    let chapterCount: Int
    let pageIndex: Int
    let pageCount: Int
    let chapterTitle: String
    let attributed: NSAttributedString
    let version: String

    var overallProgress: Double {
        let chapterFraction = Double(pageIndex) / Double(max(pageCount, 1))
        return min(max((Double(chapterIndex) + chapterFraction) / Double(max(chapterCount, 1)), 0), 1)
    }

    var id: String { "\(chapterIndex)-\(pageIndex)-\(version)" }
}

struct ReaderNoteDraft: Identifiable {
    let id = UUID()
    let range: NSRange
    let text: String
    var note: String = ""
}

@MainActor
final class ReaderViewModel: ObservableObject {
    let book: Book

    @Published var settings: ReadingSettings
    @Published var systemIsDark: Bool = false
    @Published private(set) var isLoading = true
    @Published private(set) var errorMessage: String?
    @Published private(set) var chapters: [Chapter] = []
    @Published private(set) var currentSnapshot: PageSnapshot?
    @Published private(set) var nextSnapshot: PageSnapshot?
    @Published private(set) var previousSnapshot: PageSnapshot?
    @Published private(set) var chapterPageCount = 0
    @Published private(set) var progress: Double = 0
    @Published var currentChapter = 0
    @Published var currentPage = 0
    @Published var showChrome = false
    @Published var searchHighlight: NSRange?
    @Published private(set) var highlights: [Highlight] = []
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published var toast: String?
    @Published private(set) var pageSize: CGSize = .zero
    /// 当前生效的替换净化规则指纹，用于页面缓存与滚动内容刷新。
    @Published private(set) var purificationVersion = "none"
    /// 替换净化开关（全局持久化）。
    @Published private(set) var purificationEnabled: Bool
    /// 阅读设置面板的统一数据适配层（与设置 Tab 共用同一模型）。
    private(set) var settingsModel: ReaderSettingsModel?

    private(set) var document: BookDocument?
    private var context: ModelContext?
    private var themeManager: ThemeManager?
    private var appSettings: AppSettings?
    private let initialChapter: Int?
    private let initialOffset: Int?

    private var contents: [Int: ChapterContent] = [:]
    private var styledContents: [Int: NSAttributedString] = [:]
    private var pageRanges: [Int: [NSRange]] = [:]
    private var currentPageRange: NSRange?
    private var pendingAnchor: Int?
    private var availableSize: CGSize = .zero
    private var layoutSignature = ""
    private var neighborTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var hasLoaded = false
    private var sessionStart = Date()
    private var savedTime: TimeInterval = 0
    private var settingsCancellable: AnyCancellable?

    init(book: Book, startChapter: Int? = nil, startOffset: Int? = nil) {
        self.book = book
        self.settings = ReadingSettings()
        self.initialChapter = startChapter
        self.initialOffset = startOffset
        self.purificationEnabled = UserDefaults.standard.object(forKey: Self.purificationEnabledKey) as? Bool ?? true
    }

    static let purificationEnabledKey = "swiftread.purification.enabled"

    var theme: ReadingTheme {
        guard let themeManager, let appSettings else { return ReadingTheme.builtIn[1] }
        let id = appSettings.resolvedThemeID(for: settings, systemIsDark: systemIsDark)
        return themeManager.theme(withID: id)
    }

    var chapterTitle: String {
        guard chapters.indices.contains(currentChapter) else { return book.title }
        return chapters[currentChapter].title
    }

    var headerHeight: CGFloat {
        settings.headerBarHeight
    }

    var footerHeight: CGFloat {
        settings.footerBarHeight
    }

    var hasNextChapter: Bool { currentChapter + 1 < chapters.count }
    var hasPreviousChapter: Bool { currentChapter > 0 }

    var progressPercentText: String {
        "\(Int((progress * 100).rounded()))%"
    }

    var pageIndicator: String {
        guard chapterPageCount > 0 else { return "" }
        return "第 \(currentPage + 1) / \(chapterPageCount) 页"
    }

    // MARK: - 生命周期

    func attach(context: ModelContext, themeManager: ThemeManager, appSettings: AppSettings) {
        self.context = context
        self.themeManager = themeManager
        self.appSettings = appSettings
        // 统一数据源：所有书籍使用同一套阅读设置。
        settings = appSettings.defaults
        let model = ReaderSettingsModel(settings: settings,
                                        systemIsDark: systemIsDark,
                                        appSettings: appSettings,
                                        themeManager: themeManager,
                                        onCommit: { [weak self] newSettings in
                                            self?.applyUnifiedSettings(newSettings)
                                        },
                                        onRefresh: { [weak self] in
                                            self?.refreshForThemeChange()
                                        })
        settingsModel = model
        // 统一设置源变化时同步阅读器，保证任何入口修改后立即生效。
        settingsCancellable = appSettings.$defaults
            .dropFirst()
            .sink { [weak self] newSettings in
                Task { @MainActor in
                    self?.applyUnifiedSettings(newSettings)
                }
            }
    }

    /// 打开设置面板前同步系统外观状态。
    func prepareSettingsModel() -> ReaderSettingsModel? {
        settingsModel?.systemIsDark = systemIsDark
        return settingsModel
    }

    func load() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        isLoading = true
        do {
            let document = try BookDocumentFactory.makeDocument(for: book)
            self.document = document
            refreshPurificationRules(force: true)
            chapters = document.chapters
            if let initialChapter {
                currentChapter = min(max(initialChapter, 0), max(chapters.count - 1, 0))
            } else {
                currentChapter = min(max(book.lastReadChapter, 0), max(chapters.count - 1, 0))
            }
            if let initialOffset {
                pendingAnchor = max(0, initialOffset)
            } else if book.lastReadCharOffset > 0 {
                pendingAnchor = book.lastReadCharOffset
            }
            loadAnnotations()
            sessionStart = Date()
            isLoading = false
            if pageSize.width > 1 {
                await relayout(anchor: pendingAnchor, chapter: currentChapter)
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            isLoading = false
        }
    }

    /// 关闭阅读器：保存进度与阅读时长。
    func close() {
        neighborTask?.cancel()
        saveTask?.cancel()
        settingsCancellable?.cancel()
        persistReadingTime()
        saveProgress(immediate: true)
    }

    private func persistReadingTime() {
        guard let context else { return }
        let elapsed = Date().timeIntervalSince(sessionStart) - savedTime
        savedTime += elapsed
        LibraryStore.recordReadingTime(elapsed, for: book, context: context)
    }

    // MARK: - 布局与分页

    func updateLayout(availableSize: CGSize) {
        guard availableSize.width > 80, availableSize.height > 80 else { return }
        self.availableSize = availableSize
        let size = computePageSize(available: availableSize)
        let signature = settings.layoutSignature + "|\(Int(size.width))x\(Int(size.height))"
        guard signature != layoutSignature else { return }
        let anchor = pendingAnchor ?? currentPageRange?.location
        layoutSignature = signature
        pageSize = size
        invalidatePagination(clearContent: true)
        guard document != nil else { return }
        Task { await relayout(anchor: anchor, chapter: currentChapter) }
    }

    private func computePageSize(available: CGSize) -> CGSize {
        let horizontal = CGFloat(settings.leftMargin) + CGFloat(settings.rightMargin)
        let vertical = CGFloat(settings.topMargin) + CGFloat(settings.bottomMargin)
        let width = max(80, min(available.width - horizontal, CGFloat(settings.maxContentWidth)))
        let height = max(80, available.height - vertical - headerHeight - footerHeight)
        return CGSize(width: width, height: height)
    }

    private func invalidatePagination(clearContent: Bool) {
        pageRanges.removeAll()
        styledContents.removeAll()
        if clearContent { contents.removeAll() }
    }

    private func relayout(anchor: Int?, chapter: Int) async {
        guard document != nil, pageSize.width > 1 else { return }
        let targetChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        guard await ensureChapter(targetChapter) else { return }
        guard let ranges = pageRanges(for: targetChapter), !ranges.isEmpty else { return }

        var pageIndex = 0
        if let anchor {
            if let index = ranges.firstIndex(where: { NSLocationInRange(anchor, $0) }) {
                pageIndex = index
            } else if let index = ranges.firstIndex(where: { $0.location > anchor }) {
                pageIndex = max(0, index - 1)
            } else {
                pageIndex = ranges.count - 1
            }
        }
        currentChapter = targetChapter
        currentPage = min(max(pageIndex, 0), ranges.count - 1)
        pendingAnchor = nil
        refreshCurrentPage()
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    private func ensureChapter(_ index: Int) async -> Bool {
        guard let document, index >= 0, index < max(chapters.count, 1) else { return false }
        if contents[index] != nil, styledContents[index] != nil { return true }
        do {
            let content = try await document.content(of: index, includeChapterTitle: settings.showChapterTitle)
            contents[index] = content
            styledContents[index] = TypographyRenderer(settings: settings,
                                                       contentWidth: pageSize.width,
                                                       contentHeight: pageSize.height).styled(content.attributed)
            return true
        } catch {
            if !Task.isCancelled {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            return false
        }
    }

    private func pageRanges(for chapter: Int) -> [NSRange]? {
        if let cached = pageRanges[chapter] { return cached }
        guard pageSize.width > 1, let styled = styledContents[chapter] else { return nil }
        let ranges = Paginator.pageRanges(for: styled, pageSize: pageSize)
        guard !ranges.isEmpty else { return nil }
        pageRanges[chapter] = ranges
        return ranges
    }

    // MARK: - 页面构建

    private func refreshCurrentPage() {
        guard let ranges = pageRanges(for: currentChapter), !ranges.isEmpty else {
            currentSnapshot = nil
            chapterPageCount = 0
            return
        }
        currentPage = min(max(currentPage, 0), ranges.count - 1)
        chapterPageCount = ranges.count
        currentPageRange = ranges[currentPage]
        currentSnapshot = makeSnapshot(chapter: currentChapter, page: currentPage, ranges: ranges)
        updateProgress()
    }

    private func makeSnapshot(chapter: Int, page: Int, ranges: [NSRange]) -> PageSnapshot? {
        guard ranges.indices.contains(page),
              let content = contents[chapter],
              let styled = styledContents[chapter] else { return nil }
        let range = ranges[page]
        let chapterHighlights = highlights
            .filter { $0.chapterIndex == chapter }
            .map { (range: $0.range, colorHex: $0.colorHex) }
        let attributed = PageComposer.compose(pageRange: range,
                                              chapter: content,
                                              styled: styled,
                                              settings: settings,
                                              theme: theme,
                                              highlights: chapterHighlights,
                                              searchHighlight: searchHighlight)
        let highlightKey = highlights.filter { $0.chapterIndex == chapter }.map { "\($0.location)-\($0.length)" }.joined(separator: ",")
        let searchKey = searchHighlight.map { "\($0.location)-\($0.length)" } ?? ""
        let version = "\(chapter)-\(page)|\(settings.layoutSignature)|\(theme.id)|\(chapterHighlights.count)|\(highlightKey)|\(searchKey)|\(purificationVersion)"
        return PageSnapshot(chapterIndex: chapter,
                            chapterCount: chapters.count,
                            pageIndex: page,
                            pageCount: ranges.count,
                            chapterTitle: content.title,
                            attributed: attributed,
                            version: version)
    }

    private func updateProgress() {
        let chapterCount = max(chapters.count, 1)
        let pageFraction = chapterPageCount > 1 ? Double(currentPage) / Double(chapterPageCount) : 0
        progress = min(max((Double(currentChapter) + pageFraction) / Double(chapterCount), 0), 1)
    }

    // MARK: - 翻页

    func turnPage(forward: Bool) async {
        guard !chapters.isEmpty else { return }
        if forward {
            if currentPage + 1 < chapterPageCount {
                await jumpTo(chapter: currentChapter, page: currentPage + 1)
            } else if currentChapter + 1 < chapters.count {
                await jumpTo(chapter: currentChapter + 1, page: 0)
            }
        } else {
            if currentPage > 0 {
                await jumpTo(chapter: currentChapter, page: currentPage - 1)
            } else if currentChapter > 0 {
                guard await ensureChapter(currentChapter - 1) else { return }
                let count = pageRanges(for: currentChapter - 1)?.count ?? 1
                await jumpTo(chapter: currentChapter - 1, page: max(0, count - 1))
            }
        }
    }

    func jumpTo(chapter: Int, page: Int) async {
        let targetChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        guard await ensureChapter(targetChapter) else { return }
        guard let ranges = pageRanges(for: targetChapter), !ranges.isEmpty else { return }
        currentChapter = targetChapter
        currentPage = min(max(page, 0), ranges.count - 1)
        if searchHighlight != nil { searchHighlight = nil }
        refreshCurrentPage()
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    func jumpToLocation(chapter: Int, characterOffset: Int) async {
        let targetChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        guard await ensureChapter(targetChapter) else { return }
        guard let ranges = pageRanges(for: targetChapter), !ranges.isEmpty else { return }
        let index = ranges.firstIndex(where: { NSLocationInRange(characterOffset, $0) })
            ?? ranges.firstIndex(where: { $0.location >= characterOffset })
            ?? (ranges.count - 1)
        currentChapter = targetChapter
        currentPage = min(max(index, 0), ranges.count - 1)
        refreshCurrentPage()
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    func jumpToTOCItem(_ item: TOCItem) async {
        if let chapter = item.chapterIndex {
            let offset = document?.location(forHref: item.href)?.characterOffset ?? 0
            await jumpToLocation(chapter: chapter, characterOffset: offset)
        }
    }

    func jumpToChapter(offset: Int) async {
        let target = currentChapter + offset
        guard target >= 0, target < chapters.count else { return }
        await jumpTo(chapter: target, page: 0)
    }

    func jumpToProgress(_ value: Double) async {
        guard !chapters.isEmpty else { return }
        let clamped = min(max(value, 0), 0.9999)
        let chapter = min(Int(clamped * Double(chapters.count)), chapters.count - 1)
        await jumpTo(chapter: chapter, page: 0)
    }

    func jump(to result: SearchResult) async {
        searchHighlight = NSRange(location: result.location, length: result.length)
        await jumpToLocation(chapter: result.chapterIndex, characterOffset: result.location)
    }

    private func prefetchNeighbors() {
        neighborTask?.cancel()
        neighborTask = Task { [weak self] in
            guard let self else { return }
            await self.buildNeighborSnapshots()
        }
    }

    private func buildNeighborSnapshots() async {
        // 下一页
        if let ranges = pageRanges(for: currentChapter), currentPage + 1 < ranges.count {
            nextSnapshot = makeSnapshot(chapter: currentChapter, page: currentPage + 1, ranges: ranges)
        } else if currentChapter + 1 < chapters.count {
            if await ensureChapter(currentChapter + 1),
               let ranges = pageRanges(for: currentChapter + 1), !ranges.isEmpty {
                nextSnapshot = makeSnapshot(chapter: currentChapter + 1, page: 0, ranges: ranges)
            } else {
                nextSnapshot = nil
            }
        } else {
            nextSnapshot = nil
        }

        if Task.isCancelled { return }

        // 上一页
        if currentPage > 0, let ranges = pageRanges(for: currentChapter) {
            previousSnapshot = makeSnapshot(chapter: currentChapter, page: currentPage - 1, ranges: ranges)
        } else if currentChapter > 0 {
            if await ensureChapter(currentChapter - 1),
               let ranges = pageRanges(for: currentChapter - 1), !ranges.isEmpty {
                previousSnapshot = makeSnapshot(chapter: currentChapter - 1, page: ranges.count - 1, ranges: ranges)
            } else {
                previousSnapshot = nil
            }
        } else {
            previousSnapshot = nil
        }

        if Task.isCancelled { return }

        // 进一步预取下一章，保证快速连续翻页
        if currentChapter + 2 < chapters.count {
            _ = await ensureChapter(currentChapter + 1)
        }
    }

    // MARK: - 进度保存

    private func saveProgress(immediate: Bool) {
        guard let context else { return }
        let location = ReadingLocation(chapterIndex: currentChapter,
                                       pageIndex: currentPage,
                                       characterOffset: currentPageRange?.location ?? 0,
                                       scrollRatio: scrollRatio)
        let overall = progress
        saveTask?.cancel()
        if immediate {
            LibraryStore.saveProgress(location: location, progress: overall, in: book, context: context)
            progress = overall
        } else {
            saveTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled, let self else { return }
                LibraryStore.saveProgress(location: location, progress: overall, in: self.book, context: context)
                self.progress = overall
            }
        }
    }

    // MARK: - 设置

    func applySettings(_ mutate: (inout ReadingSettings) -> Void) {
        var updated = settings
        mutate(&updated)
        appSettings?.defaults = updated
        applyUnifiedSettings(updated)
    }

    /// 统一设置源变更后同步到阅读器并按需重排。
    private func applyUnifiedSettings(_ newSettings: ReadingSettings) {
        guard newSettings != settings else { return }
        let oldSignature = settings.layoutSignature
        settings = newSettings
        if newSettings.layoutSignature != oldSignature {
            invalidatePagination(clearContent: true)
            layoutSignature = ""
            if availableSize.width > 1 {
                let anchor = pendingAnchor ?? currentPageRange?.location
                pendingAnchor = anchor
                updateLayout(availableSize: availableSize)
            }
        } else {
            refreshCurrentPage()
            prefetchNeighbors()
        }
    }

    func refreshForThemeChange() {
        refreshCurrentPage()
        prefetchNeighbors()
    }

    /// 设置面板直接修改 `settings` 后的提交：写入唯一数据源并按需重新排版。
    func commitLiveSettings() {
        appSettings?.defaults = settings
        let signature = settings.layoutSignature + "|\(Int(pageSize.width))x\(Int(pageSize.height))"
        if signature != layoutSignature {
            let anchor = pendingAnchor ?? currentPageRange?.location
            pendingAnchor = anchor
            layoutSignature = ""
            invalidatePagination(clearContent: true)
            if availableSize.width > 1 {
                updateLayout(availableSize: availableSize)
            }
        } else {
            refreshCurrentPage()
            prefetchNeighbors()
        }
    }

    /// 滚动模式：返回当前章节带主题颜色的富文本与起始字符偏移。
    func loadScrollChapter() async -> (content: NSAttributedString, offset: Int)? {
        guard await ensureChapter(currentChapter), let styled = styledContents[currentChapter] else { return nil }
        let mutable = NSMutableAttributedString(attributedString: styled)
        PageComposer.applyColors(mutable, theme: theme)
        let offset = pendingAnchor ?? book.lastReadCharOffset
        return (mutable, max(0, offset))
    }

    // MARK: - 替换净化

    /// 重新读取规则并应用到原始正文。返回规则指纹是否发生变化。
    @discardableResult
    private func refreshPurificationRules(force: Bool = false) -> Bool {
        guard let context else { return false }
        let payloads = purificationEnabled
            ? ReplacementRuleStore.enabledPayloads(bookID: book.id, context: context)
            : []
        let token = purificationEnabled ? ReplacementRuleStore.versionToken(payloads) : "disabled"
        guard force || token != purificationVersion else { return false }
        purificationVersion = token
        guard let document else { return false }
        if payloads.isEmpty {
            document.setTextPurifier(nil)
        } else {
            let engine = TextPurifierEngine(rules: payloads)
            document.setTextPurifier { text in engine.apply(to: text).text }
        }
        return true
    }

    /// 阅读页更多菜单中的「替换净化」开关：全局生效，并从原始内容重新排版。
    func setPurificationEnabled(_ enabled: Bool) {
        guard enabled != purificationEnabled else { return }
        purificationEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.purificationEnabledKey)
        let anchor = currentPageRange?.location ?? pendingAnchor
        refreshPurificationRules(force: true)
        invalidatePagination(clearContent: true)
        layoutSignature = ""
        pendingAnchor = anchor
        if settings.readingMode == .paged, availableSize.width > 1 {
            Task { await relayout(anchor: anchor, chapter: currentChapter) }
        }
    }

    /// 规则增删改后调用：从原始内容重新净化，并尽量停留在原章节与相近位置。
    func reloadPurification() {
        let anchor = currentPageRange?.location ?? pendingAnchor
        guard refreshPurificationRules() else { return }
        invalidatePagination(clearContent: true)
        layoutSignature = ""
        pendingAnchor = anchor
        guard settings.readingMode == .paged, availableSize.width > 1 else { return }
        Task { await relayout(anchor: anchor, chapter: currentChapter) }
    }

    // MARK: - 批注

    func loadAnnotations() {
        guard let context else { return }
        let bookID = book.id
        highlights = (try? context.fetch(FetchDescriptor<Highlight>(predicate: #Predicate { $0.bookID == bookID }))) ?? []
        bookmarks = (try? context.fetch(FetchDescriptor<Bookmark>(predicate: #Predicate { $0.bookID == bookID }))) ?? []
        bookmarks.sort { $0.createdAt > $1.createdAt }
    }

    func addHighlight(localRange: NSRange, text: String, note: String = "") {
        guard let context, let pageRange = currentPageRange else { return }
        let global = NSRange(location: pageRange.location + localRange.location, length: localRange.length)
        let chapterText = contents[currentChapter]?.plainText as NSString?
        let selected = chapterText?.substring(with: global) ?? text
        LibraryStore.addHighlight(book: book,
                                  chapterIndex: currentChapter,
                                  location: global.location,
                                  length: global.length,
                                  text: selected,
                                  colorHex: theme.accent.hexString,
                                  note: note,
                                  context: context)
        loadAnnotations()
        refreshCurrentPage()
        showToast("已高亮")
    }

    func addBookmark() {
        guard let context, let snapshot = currentSnapshot, let pageRange = currentPageRange else { return }
        if bookmarks.contains(where: { $0.chapterIndex == currentChapter && abs($0.location - pageRange.location) < 2 }) {
            showToast("当前页已添加书签")
            return
        }
        let preview = snapshot.attributed.string
            .replacingOccurrences(of: "\n", with: " ")
            .trimmed
            .prefix(60)
        LibraryStore.addBookmark(book: book,
                                 chapterIndex: currentChapter,
                                 pageIndex: currentPage,
                                 location: pageRange.location,
                                 chapterTitle: snapshot.chapterTitle,
                                 preview: String(preview),
                                 context: context)
        loadAnnotations()
        showToast("已添加书签")
    }

    func deleteBookmark(_ bookmark: Bookmark) {
        guard let context else { return }
        context.delete(bookmark)
        try? context.save()
        loadAnnotations()
    }

    func deleteHighlight(_ highlight: Highlight) {
        guard let context else { return }
        context.delete(highlight)
        try? context.save()
        loadAnnotations()
        refreshCurrentPage()
    }

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // 滚动模式进度（由 ScrollReader 回写）
    var scrollRatio: Double = 0

    func updateScrollProgress(chapter: Int, ratio: Double) {
        scrollRatio = ratio
        currentChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        let chapterCount = max(chapters.count, 1)
        let overall = (Double(currentChapter) + ratio) / Double(chapterCount)
        progress = min(max(overall, 0), 1)
        saveProgress(immediate: false)
    }

    // MARK: - 搜索

    func search(_ query: String, progress: @escaping (Double) -> Void) async -> [SearchResult] {
        guard let document else { return [] }
        return await document.search(query: query, progress: progress)
    }
}

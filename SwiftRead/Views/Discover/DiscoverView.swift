import SwiftUI
import SwiftData

/// 发现页：按书源浏览真实分类与书籍列表。
struct DiscoverView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared

    @AppStorage("discover.sourceID") private var storedSourceID: String = ""
    @AppStorage("discover.layout") private var storedLayout: String = "grid"

    @State private var currentSource: BookSource?
    @State private var categories: [BookSourceCategory] = []
    @State private var selectedCategory: BookSourceCategory?
    @State private var books: [RemoteBook] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showSourcePicker = false
    @State private var detailBook: RemoteBook?
    @State private var showSearch = false
    @State private var loadToken = UUID()

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var isGrid: Bool { storedLayout == "grid" }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

                if store.enabledSources.isEmpty {
                    noSourceState
                } else if let source = currentSource {
                    content(source: source)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("发现")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSourcePicker = true
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("切换书源")
                }

                ToolbarItem(placement: .principal) {
                    Button {
                        showSourcePicker = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(currentSource?.name ?? "选择书源")
                                .font(.system(size: 16, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: 200)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("当前书源，点击切换")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSearch = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("搜索书籍")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            storedLayout = isGrid ? "list" : "grid"
                        }
                    } label: {
                        Image(systemName: isGrid ? "list.bullet" : "square.grid.2x2")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(isGrid ? "切换为列表视图" : "切换为网格视图")
                }
            }
            .sheet(isPresented: $showSourcePicker) {
                sourcePicker
            }
            .sheet(item: $detailBook) { book in
                RemoteBookDetailView(book: book, source: currentSource)
                    .environmentObject(appSettings)
            }
            .sheet(isPresented: $showSearch) {
                MultiSourceSearchView()
                    .environmentObject(appSettings)
            }
            .task { await bootstrap() }
            .onChange(of: store.sources) { _, _ in
                Task { await bootstrap() }
            }
        }
        .tint(accent)
    }

    // MARK: - 主体

    @ViewBuilder
    private func content(source: BookSource) -> some View {
        VStack(spacing: 0) {
            categoryBar
            Divider().opacity(0.5)
            bookArea
        }
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if categories.isEmpty {
                    Text(isLoading ? "正在读取分类…" : "该书源没有可用分类")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                } else {
                    ForEach(categories) { category in
                        let selected = selectedCategory?.name == category.name
                        Button {
                            guard selectedCategory?.name != category.name else { return }
                            selectedCategory = category
                            Task { await loadBooks(reset: true) }
                        } label: {
                            Text(category.name)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.white : Color.primary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(selected ? accent : Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    @ViewBuilder
    private var bookArea: some View {
        if isLoading && books.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(accent)
                Text("正在加载书籍…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, books.isEmpty {
            errorState(errorMessage)
        } else if books.isEmpty {
            emptyState
        } else if isGrid {
            gridView
        } else {
            listView
        }
    }

    private var gridView: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 148), spacing: 22, alignment: .top)],
                      alignment: .leading,
                      spacing: 22) {
                ForEach(books) { book in
                    Button {
                        detailBook = book
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            RemoteCoverView(urlString: book.coverURL, sourceID: book.sourceID, referer: book.bookURL)
                                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                            Text(book.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(book.intro.isEmpty ? book.author : book.intro)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 96)
        }
        .refreshable { await loadBooks(reset: true, force: true) }
    }

    private var listView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(books) { book in
                    Button {
                        detailBook = book
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            RemoteCoverView(urlString: book.coverURL, compact: true, sourceID: book.sourceID, referer: book.bookURL)
                                .frame(width: 68, height: 96)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(book.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(book.author)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !book.kind.isEmpty {
                                    Text(book.kind)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Text(book.intro.isEmpty ? "暂无简介" : book.intro)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .padding(.top, 1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Divider().padding(.leading, 96)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 96)
        }
        .refreshable { await loadBooks(reset: true, force: true) }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.orange)
            Text("加载失败")
                .font(.system(size: 15, weight: .medium))
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task { await loadBooks(reset: true, force: true) }
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "books.vertical")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text("这个分类暂时没有书籍")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Button("刷新") {
                Task { await loadBooks(reset: true, force: true) }
            }
            .font(.system(size: 13))
            .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSourceState: some View {
        VStack(spacing: 14) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(accent)
            Text("还没有启用的书源")
                .font(.system(size: 16, weight: .medium))
            Text("先在「设置 → 书源管理」导入阅读 3.0 书源，\n启用后即可在这里浏览分类与书籍。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            NavigationLink {
                BookSourceManagementView()
                    .environmentObject(appSettings)
            } label: {
                Text("前往书源管理")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 书源选择

    private var sourcePicker: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.enabledSources) { source in
                        Button {
                            storedSourceID = source.id.uuidString
                            currentSource = source
                            showSourcePicker = false
                            Task { await loadCategoriesAndBooks() }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "book.pages")
                                    .font(.system(size: 14))
                                    .foregroundStyle(accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(source.name)
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(.primary)
                                    if !source.group.isEmpty {
                                        Text(source.group)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                if currentSource?.id == source.id {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("只显示已启用的书源。可在设置 → 书源管理中启用或禁用。")
                }
            }
            .navigationTitle("选择书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showSourcePicker = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 数据

    private func bootstrap() async {
        let enabled = store.enabledSources
        guard !enabled.isEmpty else {
            currentSource = nil
            categories = []
            books = []
            return
        }
        if let current = currentSource, let live = store.source(id: current.id), live.enabled {
            if categories.isEmpty { await loadCategoriesAndBooks() }
            return
        }
        let restored = enabled.first { $0.id.uuidString == storedSourceID } ?? enabled[0]
        currentSource = restored
        await loadCategoriesAndBooks()
    }

    private func loadCategoriesAndBooks() async {
        guard let source = currentSource else { return }
        loadToken = UUID()
        categories = await BookSourceService.shared.categoriesAsync(for: source)
        // 分组标题（url 为空）只作分隔，默认选中第一个真实可请求的分类。
        selectedCategory = categories.first { !$0.url.isEmpty } ?? categories.first
        books = []
        errorMessage = nil
        if categories.isEmpty {
            isLoading = false
            return
        }
        await loadBooks(reset: true)
    }

    private func loadBooks(reset: Bool, force: Bool = false) async {
        guard let source = currentSource, let category = selectedCategory else { return }
        let token = UUID()
        loadToken = token
        isLoading = true
        errorMessage = nil
        do {
            let result = try await BookSourceService.shared.books(in: category,
                                                                  source: source,
                                                                  page: 1,
                                                                  forceRefresh: force)
            guard loadToken == token else { return }  // 旧请求不得覆盖新分类
            books = result
            isLoading = false
        } catch {
            guard loadToken == token else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }
}

/// 远程封面：带内存缓存与占位图，避免滚动时反复请求。
struct RemoteCoverView: View {
    let urlString: String
    var compact: Bool = false
    /// 书源上下文：封面请求要带上该书的 UA / Referer，否则会遇到反盗链 HTML。
    var sourceID: UUID? = nil
    var referer: String? = nil
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous))
            } else {
                Image(systemName: failed ? "book.closed" : "photo")
                    .font(.system(size: compact ? 16 : 22, weight: .light))
                    .foregroundStyle(.tertiary)
            }
        }
        .clipped()
        .task(id: urlString) { await load() }
    }

    private func load() async {
        failed = false
        image = nil
        guard !urlString.isEmpty else {
            failed = true
            return
        }
        let loaded = await BookSourceImageLoader.shared
            .image(for: urlString, sourceID: sourceID, referer: referer)
        if let loaded {
            image = loaded
        } else {
            failed = true
        }
    }
}

final class RemoteImageCache {
    static let shared = RemoteImageCache()
    private let cache = NSCache<NSURL, UIImage>()

    private init() { cache.countLimit = 200 }

    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func store(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}

// MARK: - 远程详情

struct RemoteBookDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings

    let book: RemoteBook
    let source: BookSource?

    @State private var detail: RemoteBookDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var shelfBook: Book?
    @State private var readingBook: Book?
    @State private var isPreparing = false
    @State private var notice: String?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    statusArea
                    actionArea
                    Text(detail?.intro ?? book.intro)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                    chapterPreview
                }
                .padding(18)
            }
            .navigationTitle("书籍详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await load()
                shelfBook = findOnShelf()
            }
            .fullScreenCover(item: $readingBook) { target in
                ReaderContainerView(book: target)
            }
        }
        .tint(accent)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteCoverView(urlString: detail?.coverURL ?? book.coverURL, compact: true,
                            sourceID: book.sourceID, referer: book.bookURL)
                .frame(width: 92, height: 130)
            VStack(alignment: .leading, spacing: 6) {
                Text(detail?.name ?? book.name)
                    .font(.system(size: 18, weight: .semibold))
                Text(detail?.author ?? book.author)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                if let kind = detail?.kind ?? Optional(book.kind), !kind.isEmpty {
                    Text(kind)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                if let sourceName = source?.name {
                    Text("书源：\(sourceName)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var statusArea: some View {
        if isLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取详情…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        } else if let errorMessage {
            VStack(alignment: .leading, spacing: 6) {
                Text("详情加载失败").font(.system(size: 13, weight: .medium))
                Text(errorMessage).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Button("重试") { Task { await load() } }
                    .font(.system(size: 12))
                    .foregroundStyle(accent)
            }
        }
        if let notice {
            Text(notice)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }

    private var actionArea: some View {
        HStack(spacing: 10) {
            if shelfBook != nil {
                Label("已在书架", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    Task { await addToShelf(openAfterAdd: false) }
                } label: {
                    Text(isPreparing ? "加入中…" : "加入书架")
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .disabled(isPreparing)
            }

            Button {
                Task { await addToShelf(openAfterAdd: true) }
            } label: {
                Text("开始阅读")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isPreparing || (detail?.chapters.isEmpty ?? true))
        }
    }

    @ViewBuilder
    private var chapterPreview: some View {
        if let chapters = detail?.chapters, !chapters.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("目录（\(chapters.count) 章）")
                    .font(.system(size: 13, weight: .semibold))
                ForEach(chapters.prefix(20)) { chapter in
                    Text(chapter.name)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if chapters.count > 20 {
                    Text("仅展示前 20 章，完整目录请在阅读器中查看")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.top, 4)
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        guard let source else {
            isLoading = false
            return
        }
        do {
            detail = try await BookSourceService.shared.detail(for: book, source: source)
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 书架

    /// 书架里同一书源下的同一本书只保留一条；书源与书籍地址是唯一键。
    private func findOnShelf() -> Book? {
        guard let source else { return nil }
        return RemoteShelfService.existing(source: source, bookURL: book.bookURL, context: context)
    }

    private func addToShelf(openAfterAdd: Bool) async {
        guard !isPreparing else { return }
        if let existing = findOnShelf() {
            shelfBook = existing
            if openAfterAdd { readingBook = existing }
            return
        }
        guard let source else {
            notice = "找不到书源，无法加入书架。"
            return
        }
        isPreparing = true
        notice = nil
        defer { isPreparing = false }

        if let shelf = await RemoteShelfService.add(book: book, detail: detail,
                                                    source: source, context: context) {
            shelfBook = shelf
            if openAfterAdd { readingBook = shelf }
        } else {
            notice = "加入书架失败，请稍后重试。"
        }
    }
}

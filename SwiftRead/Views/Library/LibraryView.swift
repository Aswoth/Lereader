import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings
    @Query(sort: \Book.addedDate, order: .reverse) private var books: [Book]

    @StateObject private var vm = LibraryViewModel()
    @StateObject private var chapterInfoStore = LibraryChapterInfoStore()
    @State private var selectedBook: Book?
    @State private var showImporter = false
    @State private var deleteTarget: Book?
    @State private var renameTarget: Book?
    @State private var renameText = ""
    @State private var showManagement = false

    private var visibleBooks: [Book] { vm.visibleBooks(from: books) }

    private var allowedTypes: [UTType] {
        var types: [UTType] = [.plainText]
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        if let epub = UTType(filenameExtension: "epub") { types.append(epub) }
        return types
    }

    var body: some View {
        NavigationStack {
            ZStack {
                background.ignoresSafeArea()
                content
                if vm.isImporting { importOverlay }
            }
            .navigationTitle("闲阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            // 固定为常显抽屉：`.automatic` 会在切回本 Tab 时沿用一个「已收起」的偏移量，
            // 表现为搜索栏消失、必须下拉才重新出现（TabView 复用 NavigationStack 时的已知行为）。
            .searchable(text: $vm.searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书名、作者")
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: allowedTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    Task { await vm.importFiles(urls, context: context) }
                case .failure(let error):
                    vm.alertMessage = error.localizedDescription
                }
            }
            .fullScreenCover(item: $selectedBook) { book in
                ReaderContainerView(book: book)
                    .environmentObject(themeManager)
                    .environmentObject(appSettings)
            }
            .alert("导入提示", isPresented: Binding(get: { vm.alertMessage != nil },
                                                 set: { if !$0 { vm.alertMessage = nil } })) {
                Button("好") { vm.alertMessage = nil }
            } message: {
                Text(vm.alertMessage ?? "")
            }
            .alert("重命名", isPresented: Binding(get: { renameTarget != nil },
                                               set: { if !$0 { renameTarget = nil } })) {
                TextField("书名", text: $renameText)
                Button("保存") {
                    if let book = renameTarget {
                        LibraryStore.rename(book, to: renameText, context: context)
                    }
                    renameTarget = nil
                }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
            .confirmationDialog(deleteTarget.map { "删除《\($0.title)》？" } ?? "删除",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("删除书籍与阅读记录", role: .destructive) {
                    if let book = deleteTarget {
                        CoverImageCache.clear()
                        LibraryStore.delete(book, context: context)
                    }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("此操作不可撤销，书籍文件也会一并删除。")
            }
            .sheet(isPresented: $showManagement) {
                BookManagementSheet()
                    .environmentObject(themeManager)
                    .environmentObject(appSettings)
            }
            .onOpenURL { url in
                let ext = url.pathExtension.lowercased()
                if ["ttf", "otf", "ttc", "otc"].contains(ext) {
                    if FontRegistry.shared.importFont(from: url) {
                        vm.alertMessage = "字体已导入，可在阅读设置 → 排版 → 字体中选择"
                    } else {
                        vm.alertMessage = "字体导入失败，请确认文件为有效的 TTF/OTF 字体"
                    }
                    return
                }
                Task {
                    guard let book = await vm.importExternalFile(url, context: context) else { return }
                    if let current = selectedBook {
                        // 正在阅读同一本书时不打断；否则先关闭当前阅读再打开新书。
                        if current.id == book.id { return }
                        selectedBook = nil
                        try? await Task.sleep(nanoseconds: 350_000_000)
                    }
                    open(book)
                }
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    // MARK: - 内容

    /// 书架使用与设置页一致的系统分组背景，深色模式下为纯黑，不随阅读主题变化。
    private var background: some View {
        Color(uiColor: .systemGroupedBackground)
    }

    @ViewBuilder
    private var content: some View {
        if books.isEmpty {
            emptyState
        } else if visibleBooks.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.secondary)
                Text(vm.onlyFavorites ? "还没有收藏的书籍" : "没有找到匹配的书籍")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
        } else if vm.layout == .grid {
            gridContent
        } else {
            listContent
        }
    }

    private var gridContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 148), spacing: 22, alignment: .top)],
                      alignment: .leading,
                      spacing: 26) {
                ForEach(visibleBooks) { book in
                    gridCell(book)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 40)
        }
    }

    private func gridCell(_ book: Book) -> some View {
        Button {
            open(book)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                BookCoverView(book: book)
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                Text(book.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Text(book.displayAuthor)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if book.hasStarted {
                        Text(book.progressLabel)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { contextMenu(for: book) }
    }

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(visibleBooks) { book in
                    Button {
                        open(book)
                    } label: {
                        BookListRow(book: book,
                                    chapterInfo: chapterInfoStore.info(for: book.id),
                                    isLoadingChapters: chapterInfoStore.isLoading(book.id),
                                    chapterLoadFailed: chapterInfoStore.hasFailed(book.id))
                            .overlay(alignment: .bottom) {
                                Rectangle()
                                    .fill(Color(uiColor: .separator).opacity(0.5))
                                    .frame(height: 0.5)
                                    .padding(.leading, 104)
                            }
                    }
                    .buttonStyle(.plain)
                    .contextMenu { contextMenu(for: book) }
                    .task { chapterInfoStore.load(for: book) }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 40)
        }
    }

    @ViewBuilder
    private func contextMenu(for book: Book) -> some View {
        Button {
            open(book)
        } label: {
            Label("继续阅读", systemImage: "book")
        }
        Button {
            LibraryStore.toggleFavorite(book, context: context)
        } label: {
            Label(book.isFavorite ? "取消收藏" : "收藏", systemImage: book.isFavorite ? "star.slash" : "star")
        }
        Button {
            renameText = book.title
            renameTarget = book
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Divider()
        Button(role: .destructive) {
            deleteTarget = book
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(hex: appSettings.appAccentHex).opacity(0.08))
                    .frame(width: 108, height: 108)
                Image(systemName: "books.vertical")
                    .font(.system(size: 44, weight: .ultraLight))
                    .foregroundStyle(Color(hex: appSettings.appAccentHex))
            }
            VStack(spacing: 6) {
                Text("书架还是空的")
                    .font(.system(size: 19, weight: .semibold))
                Text("从「文件」App 导入 TXT 或 EPUB 电子书\n开始一段安静的阅读")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            VStack(spacing: 10) {
                Button {
                    showImporter = true
                } label: {
                    Label("导入电子书", systemImage: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 220)
                        .padding(.vertical, 13)
                        .background(Color(hex: appSettings.appAccentHex), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var importOverlay: some View {
        ZStack {
            Color.black.opacity(0.22).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: min(max(vm.importProgress, 0), 1))
                    .tint(Color(hex: appSettings.appAccentHex))
                    .frame(width: 200)
                Text(vm.importStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 200)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
        }
        .transition(.opacity)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    vm.layout = vm.layout == .grid ? .list : .grid
                }
            } label: {
                Image(systemName: vm.layout == .grid ? "list.bullet" : "square.grid.2x2")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(vm.layout == .grid ? "切换为列表视图" : "切换为网格视图")
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Section("书架排序") {
                    ForEach(BookSortOrder.allCases) { order in
                        Button {
                            vm.sortOrder = order
                        } label: {
                            if vm.sortOrder == order {
                                Label(order.title, systemImage: "checkmark")
                            } else {
                                Text(order.title)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        vm.onlyFavorites.toggle()
                    } label: {
                        Label(vm.onlyFavorites ? "显示全部书籍" : "只看收藏",
                              systemImage: vm.onlyFavorites ? "star.slash" : "star")
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入书籍", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        showManagement = true
                    } label: {
                        Label("书籍管理", systemImage: "slider.horizontal.3")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("展开书架菜单")
        }
    }

    private func open(_ book: Book) {
        selectedBook = book
    }
}

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(hex: appSettings.appAccentHex).opacity(0.1))
                    .frame(width: 76, height: 76)
                Image(systemName: "book.pages")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(Color(hex: appSettings.appAccentHex))
            }
            Text("闲阅")
                .font(.system(size: 21, weight: .semibold))
            Text("本地电子书阅读器 · TXT / EPUB")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text("使用 SwiftUI、TextKit 2 与 CoreText 构建，\n所有书籍与阅读记录仅保存在本机。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            Button("好") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: appSettings.appAccentHex))
                .padding(.top, 6)
        }
        .padding(28)
    }
}

import SwiftUI
import SwiftData

/// 单个书源的分类浏览页。
///
/// 分类、书籍、分页全部来自 `SourceBrowseViewModel`，只属于当前书源；
/// 页面不提供切换书源的入口，换书源要返回发现页重新选。
struct SourceBrowseView: View {
    let source: BookSource

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var vm: SourceBrowseViewModel

    @AppStorage("discover.layout") private var storedLayout: String = "grid"
    @State private var detailBook: RemoteBook?
    @State private var showLockedSearch = false
    @State private var showDisabledAlert = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var isGrid: Bool { storedLayout == "grid" }

    init(source: BookSource) {
        self.source = source
        _vm = StateObject(wrappedValue: SourceBrowseViewModel(source: source))
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

            if vm.isUnavailable {
                unavailableState
            } else {
                VStack(spacing: 0) {
                    categoryBar
                    Divider().opacity(0.4)
                    bookArea
                }
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showLockedSearch = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("在《\(source.name)》中搜索")
            }
        }
        .task { await vm.start() }
        .onChange(of: store.sources) { _, _ in
            // 书源被禁用或删除：停止在途请求，提示并退回发现页。
            guard let live = store.source(id: source.id), live.enabled else {
                vm.markSourceUnavailable()
                showDisabledAlert = true
                return
            }
        }
        .alert("书源已停用", isPresented: $showDisabledAlert) {
            Button("返回发现页") { dismiss() }
        } message: {
            Text("《\(source.name)》已被停用或删除，已停止加载，不会自动重新启用。")
        }
        .sheet(item: $detailBook) { book in
            RemoteBookDetailView(book: book, source: source)
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $showLockedSearch) {
            MultiSourceSearchView(lockedSource: source)
                .environmentObject(appSettings)
        }
        .tint(accent)
    }

    // MARK: - 分类

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if vm.categoriesLoading {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在读取分类…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                } else if vm.categories.isEmpty {
                    HStack(spacing: 8) {
                        Text("该书源没有可用分类")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        if vm.categoriesFailed {
                            Button("重试") {
                                Task { await vm.start() }
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(accent)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                } else {
                    ForEach(vm.categories) { category in
                        let selected = vm.selectedCategory?.name == category.name
                        Button {
                            Task { await vm.select(category) }
                        } label: {
                            Text(category.name)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.white : Color.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(selected ? accent : Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    // MARK: - 书籍

    @ViewBuilder
    private var bookArea: some View {
        if vm.isLoading && vm.books.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(accent)
                Text("正在加载书籍…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = vm.errorMessage, vm.books.isEmpty {
            errorState(message)
        } else if vm.books.isEmpty {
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
                ForEach(vm.books) { book in
                    Button {
                        detailBook = book
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            RemoteCoverView(urlString: book.coverURL,
                                            sourceID: book.sourceID,
                                            referer: book.bookURL)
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
        .refreshable { await vm.reload() }
    }

    private var listView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(vm.books) { book in
                    Button {
                        detailBook = book
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            RemoteCoverView(urlString: book.coverURL, compact: true,
                                            sourceID: book.sourceID, referer: book.bookURL)
                                .frame(width: 68, height: 96)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(book.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(book.displayAuthor)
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
        .refreshable { await vm.reload() }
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
                Task { await vm.reload() }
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
                Task { await vm.reload() }
            }
            .font(.system(size: 13))
            .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unavailableState: some View {
        VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text(vm.sourceUnavailableReason ?? "该书源已不可用")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("返回发现页") { dismiss() }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

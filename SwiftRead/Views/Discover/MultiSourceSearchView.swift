import SwiftUI
import SwiftData

/// 多书源搜索页。
///
/// 输入书名或作者后按提交键开始搜索，同时向所有「已启用 + 有搜索规则」的书源发请求；
/// 结果按书源分列，来源名称始终可见，同名书不会跨书源合并。
struct MultiSourceSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var vm = MultiSourceSearchViewModel()

    @State private var detail: SearchDetailTarget?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var sources: [BookSource] { store.sources }
    private var searchableSources: [BookSource] { MultiSourceSearchEngine.candidates(from: sources) }

    var body: some View {
        NavigationStack {
            List {
                if sources.isEmpty {
                    emptySection(icon: "books.vertical",
                                 title: "还没有书源",
                                 message: "请先在「设置 - 书源管理」导入阅读 3.0 书源，再回来搜索。")
                } else if searchableSources.isEmpty {
                    emptySection(icon: "magnifyingglass",
                                 title: "没有可搜索的书源",
                                 message: "已导入 \(sources.count) 个书源，但都没有配置搜索地址或搜索规则。请先启用具备搜索能力的书源。")
                } else {
                    statusSection
                    resultsSection
                    failureSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $vm.keyword,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "书名或作者")
            .onSubmit(of: .search) { startSearch() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        vm.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if vm.phase == .searching {
                        Button("取消搜索") { vm.cancel() }
                            .foregroundStyle(accent)
                    } else {
                        Button {
                            startSearch()
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .disabled(vm.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .sheet(item: $detail) { target in
                RemoteBookDetailView(book: target.book, source: target.source)
                    .environmentObject(appSettings)
            }
            .onDisappear { vm.cancel() }
        }
        .tint(accent)
    }

    // MARK: - 状态

    @ViewBuilder
    private var statusSection: some View {
        switch vm.phase {
        case .idle:
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("将同时搜索 \(searchableSources.count) 个已启用书源")
                        .font(.system(size: 13, weight: .medium))
                    Text("输入书名或作者后按键盘上的「搜索」。结果会标注来源书源，同名书不会合并。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
        case .searching:
            Section {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在搜索…（\(vm.completedCount)/\(vm.totalCount)）")
                            .font(.system(size: 13, weight: .medium))
                        Text("已完成 \(vm.hits.count) 条结果，其余书源仍在请求")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }
        case .finished, .cancelled:
            if let summary = vm.summary {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline(summary))
                            .font(.system(size: 13, weight: .medium))
                        Text(detailLine(summary))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func headline(_ summary: MultiSourceSearchSummary) -> String {
        if vm.phase == .cancelled { return "搜索已取消，以下是已返回的结果" }
        if summary.allFailed { return "所有书源都没有搜到结果" }
        if summary.hitCount == 0 { return "没有找到相关书籍" }
        return "共 \(vm.hits.count) 条结果，来自 \(summary.succeeded) 个书源"
    }

    private func detailLine(_ summary: MultiSourceSearchSummary) -> String {
        var parts: [String] = []
        parts.append("成功 \(summary.succeeded)")
        if summary.failed > 0 { parts.append("失败 \(summary.failed)") }
        if summary.cancelled > 0 { parts.append("取消 \(summary.cancelled)") }
        if summary.total > summary.succeeded + summary.failed + summary.cancelled {
            parts.append("未开始 \(summary.total - summary.succeeded - summary.failed - summary.cancelled)")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 结果

    @ViewBuilder
    private var resultsSection: some View {
        if !vm.sourceGroups.isEmpty {
            ForEach(vm.sourceGroups) { group in
                Section {
                    ForEach(group.hits) { hit in
                        row(hit)
                    }
                } header: {
                    HStack {
                        Text(group.sourceName)
                        Spacer()
                        Text("\(group.hits.count) 条")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func row(_ hit: RemoteSearchHit) -> some View {
        Button {
            open(hit)
        } label: {
            HStack(alignment: .top, spacing: 11) {
                RemoteCoverView(urlString: hit.book.coverURL, compact: true,
                                sourceID: hit.sourceID,
                                referer: hit.book.bookURL.isEmpty ? hit.sourceURL : hit.book.bookURL)
                    .frame(width: 56, height: 80)

                VStack(alignment: .leading, spacing: 4) {
                    Text(hit.book.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(hit.book.displayAuthor)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(hit.sourceName)
                            .font(.system(size: 10.5))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.10), in: Capsule())
                        if !hit.book.kind.isEmpty {
                            Text(hit.book.kind)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if !hit.book.intro.isEmpty {
                        Text(hit.book.intro)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 失败

    @ViewBuilder
    private var failureSection: some View {
        if !vm.failedResults.isEmpty {
            Section {
                ForEach(vm.failedResults) { result in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(result.sourceName)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(result.failure?.label ?? "失败")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                        }
                        if let text = result.errorText, !text.isEmpty {
                            Text(text)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("失败的书源")
            } footer: {
                Text("单个书源失败不影响其他书源；失败原因按网络、站点、规则分开记录，不会当作「没有搜索结果」。")
                    .font(.system(size: 10.5))
            }
        }
    }

    private func emptySection(icon: String, title: String, message: String) -> some View {
        Section {
            VStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(accent)
                Text(title).font(.system(size: 15, weight: .medium))
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    // MARK: - 动作

    private func startSearch() {
        let keyword = vm.keyword
        guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        vm.search(sources: sources)
    }

    private func open(_ hit: RemoteSearchHit) {
        guard let source = vm.source(for: hit) else { return }
        detail = SearchDetailTarget(book: hit.book, source: source)
    }
}

private struct SearchDetailTarget: Identifiable {
    let id = UUID()
    let book: RemoteBook
    let source: BookSource
}

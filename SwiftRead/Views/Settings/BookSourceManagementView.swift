import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 书源管理：列表、搜索、启用禁用、编辑、删除、导入与导出。
struct BookSourceManagementView: View {
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var importer = BookSourceImporter.shared

    @State private var searchText = ""
    @State private var showFileImporter = false
    @State private var showURLInput = false
    @State private var urlText = ""
    @State private var detailSource: BookSource?
    @State private var editingSource: BookSource?
    @State private var deleteTarget: BookSource?
    @State private var exportDocument: BookSourceArchiveDocument?
    @State private var showExporter = false
    @State private var exportMessage: String?
    @State private var exportFilename = "闲阅书源"

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    private var filtered: [BookSource] {
        guard !searchText.isEmpty else { return store.sources }
        return store.sources.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.sourceURL.localizedCaseInsensitiveContains(searchText)
                || $0.group.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List {
            Section {
                importButtons
            } header: {
                Text("添加书源")
            } footer: {
                Text("支持阅读 3.0（Legado）单条书源与书源合集。四种方式共用同一套解析、去重与预览流程。")
            }

            if store.sources.isEmpty {
                Section {
                    emptyState
                }
            } else {
                Section {
                    ForEach(filtered) { source in
                        row(source)
                    }
                    .onDelete { indexes in
                        let targets = indexes.map { filtered[$0] }
                        store.delete(ids: Set(targets.map(\.id)))
                    }
                } header: {
                    HStack {
                        Text("已导入 \(store.sources.count) 个书源")
                        Spacer()
                        Text("已启用 \(store.enabledCount)")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("书源管理")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书源名称 / 地址")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    BookSourceCompatibilityView()
                        .environmentObject(appSettings)
                } label: {
                    Image(systemName: "waveform.path.ecg")
                }
                .accessibilityLabel("兼容性检测")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showFileImporter = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("导入书源")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        export(sources: store.sources)
                    } label: {
                        Label("导出全部（\(store.sources.count)）", systemImage: "square.and.arrow.up")
                    }
                    .disabled(store.sources.isEmpty)

                    if !searchText.isEmpty {
                        Button {
                            export(sources: filtered)
                        } label: {
                            Label("导出当前筛选（\(filtered.count)）", systemImage: "line.3.horizontal.decrease.circle")
                        }
                        .disabled(filtered.isEmpty)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("书源导出")
            }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.json],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await importer.importFromFile(url: url) }
            case .failure(let error):
                importer.alert = .init(title: "选择文件失败", message: error.localizedDescription)
            }
        }
        .sheet(isPresented: $showURLInput) {
            urlInputSheet
        }
        .sheet(item: $detailSource) { source in
            BookSourceDetailView(source: source)
                .environmentObject(appSettings)
        }
        .sheet(item: $editingSource) { source in
            BookSourceEditView(source: source)
                .environmentObject(appSettings)
        }
        .alert("删除书源？", isPresented: Binding(get: { deleteTarget != nil },
                                                set: { if !$0 { deleteTarget = nil } }),
               presenting: deleteTarget) { source in
            Button("删除", role: .destructive) {
                store.delete(id: source.id)
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: { source in
            Text(BookSourceMaintenance.deletionMessage(for: source,
                                                      remoteBookCount: RemoteShelfService.count(sourceURL: source.sourceURL,
                                                                                                context: context)))
        }
        .fileExporter(isPresented: $showExporter,
                      document: exportDocument,
                      contentType: .json,
                      defaultFilename: exportFilename) { result in
            switch result {
            case .success:
                exportMessage = "已导出 \(exportFilename)。导出的 JSON 可以重新导入。"
            case .failure(let error):
                exportMessage = "导出失败：\(error.localizedDescription)"
            }
        }
        .alert("提示", isPresented: Binding(get: { exportMessage != nil },
                                          set: { if !$0 { exportMessage = nil } })) {
            Button("好") { exportMessage = nil }
        } message: {
            Text(exportMessage ?? "")
        }
    }

    // MARK: - 导出

    private func export(sources: [BookSource]) {
        guard !sources.isEmpty else {
            exportMessage = "没有可导出的书源。"
            return
        }
        do {
            let data = try BookSourceMaintenance.exportData(sources: sources)
            exportFilename = BookSourceMaintenance.exportFilename(sources: sources)
            exportDocument = BookSourceArchiveDocument(data: data)
            showExporter = true
        } catch {
            exportMessage = error.localizedDescription
        }
    }

    // MARK: - 添加

    private var importButtons: some View {
        VStack(spacing: 10) {
            importRow(icon: "doc.badge.plus",
                      title: "从文件导入",
                      subtitle: "文件 App / iCloud Drive 中的 .json",
                      action: { showFileImporter = true })
            importRow(icon: "link",
                      title: "从网络地址导入",
                      subtitle: "粘贴单条书源或合集 JSON 地址",
                      action: { showURLInput = true })
            importRow(icon: "square.and.arrow.down.on.square",
                      title: "从其他 App 分享",
                      subtitle: "在微信 / Safari / 文件中「用闲阅打开」JSON",
                      action: { showFileImporter = true })
            importRow(icon: "bolt.horizontal.circle",
                      title: "yuedu:// 一键导入",
                      subtitle: "在浏览器点「3.x 一键导入」即可唤起本 App",
                      action: { showURLInput = true })
        }
    }

    private func importRow(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 15)).foregroundStyle(.primary)
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var urlInputSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://… 或 yuedu://…", text: $urlText, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(2...4)
                        .keyboardType(.URL)
                } header: {
                    Text("书源地址")
                } footer: {
                    Text("单条书源与合集都填同一个入口；也支持 yuedu://booksource/importonline?src=… 形式的一键导入链接。")
                }
            }
            .navigationTitle("网络导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showURLInput = false; urlText = "" }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        let text = urlText
                        showURLInput = false
                        urlText = ""
                        Task { await importer.importFromURL(text) }
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.height(280)])
    }

    // MARK: - 行

    private func row(_ source: BookSource) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: source.enabledExplore ? "book.pages" : "book.closed")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(source.enabled ? accent : Color.secondary)
                .frame(width: 26, height: 26)
                .background((source.enabled ? accent : Color.secondary).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(source.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    tag(source.type == 0 ? "文本" : "其他类型", color: .secondary)
                    if let collection = source.collectionName {
                        tag("集合：\(collection)", color: accent)
                    } else {
                        tag("单条书源", color: .secondary)
                    }
                    if !source.group.isEmpty {
                        tag(source.group, color: .secondary)
                    }
                }

                if !source.sourceURL.isEmpty {
                    Text(source.sourceURL)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Text(statusText(for: source))
                    .font(.system(size: 11))
                    .foregroundStyle(source.enabled ? accent : Color.secondary)
            }

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(
                get: { source.enabled },
                set: { store.setEnabled($0, for: source.id) }
            ))
            .labelsHidden()
            .tint(accent)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { detailSource = source }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTarget = source
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                editingSource = source
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            .tint(.orange)
            Button {
                export(sources: [source])
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .tint(.blue)
        }
    }

    private func statusText(for source: BookSource) -> String {
        let capabilities = BookSourceMaintenance.capabilities(of: source)
        if !source.enabled { return "已禁用 · 不参与发现与搜索" }
        var parts = ["已启用"]
        if capabilities.hasExplore { parts.append("可浏览发现") }
        if capabilities.canSearch { parts.append("可搜索") }
        if parts.count == 1 { parts.append("未配置发现与搜索规则") }
        return parts.joined(separator: " · ")
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.10), in: Capsule())
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "books.vertical")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(accent)
            Text("还没有书源")
                .font(.system(size: 15, weight: .medium))
            Text("从文件、网络地址或 yuedu:// 一键导入链接添加阅读 3.0 书源")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
    }
}

// MARK: - 编辑

struct BookSourceEditView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared

    let source: BookSource
    @State private var name: String
    @State private var group: String
    @State private var url: String
    @State private var errorMessage: String?

    init(source: BookSource) {
        self.source = source
        _name = State(initialValue: source.name)
        _group = State(initialValue: source.group)
        _url = State(initialValue: source.sourceURL)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("书源名称", text: $name)
                    TextField("分组", text: $group)
                    TextField("书源地址", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    Text("只允许修改名称、分组与地址；规则本身来自原始 JSON，不在这里编辑，避免破坏阅读 3.0 字段。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("修改地址时会同步更新书架里来自该书源的书籍，阅读进度不变。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("编辑书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("无法保存", isPresented: Binding(get: { errorMessage != nil },
                                                  set: { if !$0 { errorMessage = nil } })) {
                Button("好") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    private func save() {
        // 校验放在保存时而不是输入时，避免用户边打字边被报错打断。
        if let problem = BookSourceMaintenance.editValidation(name: name,
                                                              url: url,
                                                              existing: store.sources,
                                                              originalID: source.id) {
            errorMessage = problem
            return
        }
        var updated = source
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.group = group.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.sourceURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update(updated)
        // 地址或名称变了，书架里的 RemoteBookLink 要跟着改，否则按 URL 兜底会失效。
        RemoteShelfService.migrateLinks(from: source, to: updated, context: context)
        if source.sourceURL != updated.sourceURL {
            // 变量按地址归档：不迁的话改完地址等于把登录 token / 动态域名丢了。
            BookSourceVariableStore.shared.migrateScope(from: source.sourceURL,
                                                        to: updated.sourceURL)
        }
        dismiss()
    }
}

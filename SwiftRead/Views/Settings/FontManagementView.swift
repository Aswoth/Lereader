import SwiftUI

/// 字体管理：与阅读设置共用 `FontRegistry`，负责导入、预览、删除与默认字体设置。
struct FontManagementView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @ObservedObject private var fontRegistry = FontRegistry.shared

    @State private var showImporter = false
    @State private var message: String?
    @State private var deleteTarget: FontRegistry.FontEntry?

    private var presetFonts: [ReaderFontStyle] {
        ReaderFontStyle.selectablePresets
    }

    /// 强调色跟随「外观 → 主题色」。
    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    var body: some View {
        List {
            Section {
                if fontRegistry.fonts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("还没有导入字体")
                            .font(.system(size: 14, weight: .medium))
                        Text("支持 TTF、OTF、TTC、OTC 文件，导入后可在阅读设置中选择。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(fontRegistry.fonts) { entry in
                        importedRow(entry)
                    }
                }
            } header: {
                Text("已导入字体")
            } footer: {
                Text("左滑删除字体；删除正在使用的字体会自动恢复系统字体，不会导致阅读器崩溃。")
            }

            Section {
                ForEach(presetFonts) { font in
                    presetRow(font)
                }
            } header: {
                Text("系统预设字体")
            } footer: {
                Text("预设字体是否可用取决于系统；缺失时会自动回退到系统字体。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("字体管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showImporter = true
                } label: {
                    Label("导入字体", systemImage: "plus")
                }
            }
        }
        .onAppear { fontRegistry.loadIfNeeded() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: FontRegistry.importContentTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                if fontRegistry.importFont(from: url) {
                    message = "字体已导入，可在阅读设置或本页设为默认阅读字体。"
                } else {
                    message = "字体导入失败，请确认文件为有效的 TTF/OTF 字体。"
                }
            case .failure(let error):
                message = "无法读取字体文件：\(error.localizedDescription)"
            }
        }
        .alert("提示", isPresented: Binding(get: { message != nil },
                                          set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .confirmationDialog(deleteTarget.map { "删除字体「\($0.name)」？" } ?? "删除字体",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let entry = deleteTarget { delete(entry) }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            if let entry = deleteTarget, isCurrent(entry) {
                Text("该字体正在作为默认阅读字体，删除后将自动恢复系统字体。")
            } else {
                Text("字体文件会从本机删除，此操作不可撤销。")
            }
        }
    }

    private func importedRow(_ entry: FontRegistry.FontEntry) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                    if isCurrent(entry) {
                        Text("使用中")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.12), in: Capsule())
                            .foregroundStyle(accent)
                    }
                }
                Text("天地玄黄，宇宙洪荒。字体预览 Aa 123")
                    .font(.custom(entry.postScriptName, size: 17))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Text(entry.postScriptName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                apply(fontID: .custom, postScript: entry.postScriptName)
            } label: {
                Text(isCurrent(entry) ? "已默认" : "设为默认")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(isCurrent(entry) ? accent.opacity(0.12) : Color.primary.opacity(0.06),
                                in: Capsule())
                    .foregroundStyle(isCurrent(entry) ? accent : Color.primary)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTarget = entry
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func presetRow(_ font: ReaderFontStyle) -> some View {
        let available = isAvailable(font)
        let selected = appSettings.defaults.fontID == font
        return Button {
            apply(fontID: font, postScript: nil)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(font.displayName)
                        .font(.system(size: 15))
                        .foregroundStyle(.primary)
                    if !available {
                        Text("系统未安装，将使用回退字体")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func isCurrent(_ entry: FontRegistry.FontEntry) -> Bool {
        appSettings.defaults.fontID == .custom &&
        appSettings.defaults.customFontPostScriptName == entry.postScriptName
    }

    private func isAvailable(_ font: ReaderFontStyle) -> Bool {
        guard font != .system else { return true }
        guard let primary = font.familyCandidates.first else { return false }
        return !UIFont.fontNames(forFamilyName: primary).isEmpty
    }

    private func apply(fontID: ReaderFontStyle, postScript: String?) {
        appSettings.defaults.fontID = fontID
        appSettings.defaults.customFontPostScriptName = postScript
    }

    private func delete(_ entry: FontRegistry.FontEntry) {
        var affected = false
        if isCurrent(entry) {
            appSettings.defaults.fontID = .system
            appSettings.defaults.customFontPostScriptName = nil
            affected = true
        }
        let title = appSettings.defaults.chapterTitle
        if !title.followsBodyFont,
           title.resolvedTitleFontID == .custom,
           title.titleCustomFontPostScriptName == entry.postScriptName {
            appSettings.defaults.chapterTitle.followsBodyFont = true
            appSettings.defaults.chapterTitle.titleCustomFontPostScriptName = nil
            affected = true
        }
        fontRegistry.removeFont(entry)
        message = affected
            ? "字体已删除，正在使用该字体的正文或标题已自动恢复为系统 / 跟随正文字体。"
            : "字体已删除。"
    }
}

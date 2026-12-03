import SwiftUI
import SwiftData

/// 设置首页：外观 + 五个统一功能入口。
/// 阅读设置直接复用阅读器内的同一个面板与同一套配置。
struct SettingsView: View {
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings
    @Query private var rules: [ReplacementRule]

    @State private var showReadingSettings = false
    @State private var showAbout = false
    @StateObject private var sourceStore = BookSourceStore.shared

    var body: some View {
        NavigationStack {
            List {
                // 书源管理固定第一行，位于所有设置项之前。
                Section {
                    NavigationLink {
                        BookSourceManagementView()
                            .environmentObject(appSettings)
                    } label: {
                        entryRow(icon: "server.rack",
                                 title: "书源管理",
                                 subtitle: sourceStore.enabledCount > 0
                                    ? "已启用 \(sourceStore.enabledCount) 个书源"
                                    : "导入阅读 3.0 书源，开启发现页")
                    }
                }

                Section {
                    NavigationLink {
                        AppearanceSettingsView()
                    } label: {
                        entryRow(icon: "circle.lefthalf.filled",
                                 title: "外观",
                                 subtitle: "主题色与白天 / 深色外观")
                    }

                    Button {
                        openReadingSettings()
                    } label: {
                        entryRow(icon: "textformat",
                                 title: "阅读设置",
                                 subtitle: "排版、主题、翻页、页眉页脚与交互",
                                 showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        DirectoryRulesView()
                    } label: {
                        entryRow(icon: "list.bullet.indent",
                                 title: "目录规则",
                                 subtitle: "TXT / EPUB 章节识别与目录修正")
                    }

                    NavigationLink {
                        ReplacementRulesView()
                    } label: {
                        entryRow(icon: "wand.and.stars",
                                 title: "替换净化",
                                 subtitle: rules.isEmpty ? "正文文本替换与正则规则" : "\(rules.count) 条规则 · 文本替换与正则")
                    }

                    NavigationLink {
                        FontManagementView()
                    } label: {
                        entryRow(icon: "character.cursor.ibeam",
                                 title: "字体管理",
                                 subtitle: "导入、预览与删除本地字体")
                    }

                    NavigationLink {
                        CacheManagementView()
                    } label: {
                        entryRow(icon: "internaldrive",
                                 title: "缓存管理",
                                 subtitle: "查看占用并安全清理缓存")
                    }
                }

                Section {
                    Button {
                        showAbout = true
                    } label: {
                        entryRow(icon: "info.circle",
                                 title: "关于 闲阅",
                                 subtitle: "版本、作者与开源仓库")
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .sheet(isPresented: $showReadingSettings) {
                ReadingSettingsSheetHost(appSettings: appSettings, themeManager: themeManager)
            }
            .sheet(isPresented: $showAbout) {
                AboutView()
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    private func openReadingSettings() {
        showReadingSettings = true
    }

    /// 图标底色统一使用 App 主题色，外观中改主题色后整页同步变化。
    private func entryRow(icon: String,
                          title: String,
                          subtitle: String,
                          showsChevron: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color(hex: appSettings.appAccentHex), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

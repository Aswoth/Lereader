import SwiftUI

enum RootTab: String, CaseIterable, Identifiable {
    case library
    case discover
    case bookmarks
    case settings
    /// 全局搜索：独立入口，追加在设置右侧。
    case search

    var id: String { rawValue }

    var title: String {
        switch self {
        case .library: return "书架"
        case .discover: return "发现"
        case .bookmarks: return "书签"
        case .settings: return "设置"
        case .search: return "搜索"
        }
    }

    var symbolName: String {
        switch self {
        case .library: return "books.vertical"
        case .discover: return "safari"
        case .bookmarks: return "bookmark"
        case .settings: return "gearshape"
        case .search: return "magnifyingglass"
        }
    }
}

/// 应用根视图：底部统一 Tab 导航。阅读器以全屏方式呈现，自动覆盖底部导航。
///
/// Tab 顺序：书架 / 发现 / 书签 / 设置 / 搜索。选中状态由 `TabRouter` 持有，
/// 书源页才能在不破坏其他 Tab 导航栈的前提下跳到搜索页并带上书源上下文。
struct RootTabView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var router = TabRouter()
    @StateObject private var openCenter = ExternalOpenCenter.shared
    @StateObject private var sourceImporter = BookSourceImporter.shared

    private var preferredScheme: ColorScheme? {
        switch appSettings.appAppearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// 底部菜单栏实际显示的 Tab。书架与设置固定显示，
    /// 发现 / 书签 / 搜索可在外观设置里隐藏（默认全部显示）。
    private var visibleTabs: [RootTab] {
        RootTab.allCases.filter { tab in
            switch tab {
            case .discover: return !appSettings.hideDiscoverTab
            case .bookmarks: return !appSettings.hideBookmarksTab
            case .search: return !appSettings.hideSearchTab
            case .library, .settings: return true
            }
        }
    }

    /// 隐藏开关组合的签名：任一变化时触发选中项兜底检查。
    private var hiddenTabsSignature: String {
        "\(appSettings.hideDiscoverTab)-\(appSettings.hideBookmarksTab)-\(appSettings.hideSearchTab)"
    }

    var body: some View {
        TabView(selection: $router.selection) {
            ForEach(visibleTabs, id: \.rawValue) { tab in
                tabContent(for: tab)
                    .tabItem { Label(tab.title, systemImage: tab.symbolName) }
                    .tag(tab)
            }
        }
        .environmentObject(openCenter)
        .environmentObject(router)
        .tint(Color(hex: appSettings.appAccentHex))
        .preferredColorScheme(preferredScheme)
        // 程序化跳转可能指向已隐藏的 Tab（如书源页放大镜打开搜索）：
        // 统一兜底回书架，避免 TabView 选中一个不存在的 tag。
        .onChange(of: router.selection) { _, newValue in
            guard !visibleTabs.contains(newValue) else { return }
            router.selection = .library
        }
        .onChange(of: hiddenTabsSignature) { _, _ in
            guard !visibleTabs.contains(router.selection) else { return }
            router.selection = .library
        }
        // 系统「打开方式」/ 分享到本 App：先切回书架，再交给书架页统一的导入服务。
        .onOpenURL { url in
            handleOpenURL(url)
        }
        .sheet(item: $sourceImporter.preview) { preview in
            BookSourceImportPreviewView(preview: preview)
                .environmentObject(appSettings)
        }
        .alert(item: $sourceImporter.alert) { alert in
            Alert(title: Text(alert.title),
                  message: Text(alert.message),
                  dismissButton: .default(Text("好")))
        }
        // 冷启动时系统可能在视图出现前就投递了 URL，这里兜底触发一次。
        .task {
            if !openCenter.pending.isEmpty { router.selection = .library }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "debugCompatReport") {
                await BookSourceDiagnostics.shared.run(sources: BookSourceStore.shared.sources)
            }
            #endif
        }
    }

    /// 各 Tab 的页面内容。搜索页实例仍由 TabView 持有：切走再切回不会重建；
    /// Tab 被隐藏再重新打开时实例会重建，属于隐藏功能的预期行为。
    @ViewBuilder
    private func tabContent(for tab: RootTab) -> some View {
        switch tab {
        case .library: LibraryView()
        case .discover: DiscoverView()
        case .bookmarks: BookmarksView()
        case .settings: SettingsView()
        case .search: GlobalSearchView()
        }
    }

    /// 统一的 URL 入口：
    /// - .json 文件 → 书源导入（不进入书籍导入，避免报「不支持的文件」）
    /// - yuedu:// → 书源一键导入
    /// - 其它文件 → 原有书籍 / 字体导入
    private func handleOpenURL(_ url: URL) {
        if url.isFileURL {
            if url.pathExtension.lowercased() == "json" {
                Task { await sourceImporter.importFromFile(url: url) }
            } else {
                openCenter.enqueue(url)
                router.selection = .library
            }
            return
        }
        let scheme = url.scheme?.lowercased()
        if scheme == "yuedu" || scheme == "legado" {
            Task { await sourceImporter.importFromDeepLink(url) }
        }
    }
}

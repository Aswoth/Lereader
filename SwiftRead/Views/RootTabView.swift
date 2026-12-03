import SwiftUI

enum RootTab: String, CaseIterable, Identifiable {
    case library
    case discover
    case bookmarks
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .library: return "书架"
        case .discover: return "发现"
        case .bookmarks: return "书签"
        case .settings: return "设置"
        }
    }

    var symbolName: String {
        switch self {
        case .library: return "books.vertical"
        case .discover: return "safari"
        case .bookmarks: return "bookmark"
        case .settings: return "gearshape"
        }
    }
}

/// 应用根视图：底部统一三 Tab 导航。阅读器以全屏方式呈现，自动覆盖底部导航。
struct RootTabView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @State private var selection: RootTab = .library
    @StateObject private var openCenter = ExternalOpenCenter.shared
    @StateObject private var sourceImporter = BookSourceImporter.shared

    private var preferredScheme: ColorScheme? {
        switch appSettings.appAppearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var body: some View {
        TabView(selection: $selection) {
            LibraryView()
                .tabItem { Label(RootTab.library.title, systemImage: RootTab.library.symbolName) }
                .tag(RootTab.library)

            DiscoverView()
                .tabItem { Label(RootTab.discover.title, systemImage: RootTab.discover.symbolName) }
                .tag(RootTab.discover)

            BookmarksView()
                .tabItem { Label(RootTab.bookmarks.title, systemImage: RootTab.bookmarks.symbolName) }
                .tag(RootTab.bookmarks)

            SettingsView()
                .tabItem { Label(RootTab.settings.title, systemImage: RootTab.settings.symbolName) }
                .tag(RootTab.settings)
        }
        .environmentObject(openCenter)
        .tint(Color(hex: appSettings.appAccentHex))
        .preferredColorScheme(preferredScheme)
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
            if !openCenter.pending.isEmpty { selection = .library }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "debugCompatReport") {
                await BookSourceDiagnostics.shared.run(sources: BookSourceStore.shared.sources)
            }
            #endif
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
                selection = .library
            }
            return
        }
        let scheme = url.scheme?.lowercased()
        if scheme == "yuedu" || scheme == "legado" {
            Task { await sourceImporter.importFromDeepLink(url) }
        }
    }
}

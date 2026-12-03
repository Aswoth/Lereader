import SwiftUI

enum RootTab: String, CaseIterable, Identifiable {
    case library
    case bookmarks
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .library: return "书架"
        case .bookmarks: return "书签"
        case .settings: return "设置"
        }
    }

    var symbolName: String {
        switch self {
        case .library: return "books.vertical"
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
            openCenter.enqueue(url)
            selection = .library
        }
        // 冷启动时系统可能在视图出现前就投递了 URL，这里兜底触发一次。
        .task {
            if !openCenter.pending.isEmpty { selection = .library }
        }
    }
}

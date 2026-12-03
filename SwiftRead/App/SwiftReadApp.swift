import SwiftUI

@main
struct SwiftReadApp: App {
    @StateObject private var themeManager = ThemeManager()
    @StateObject private var appSettings = AppSettings()
    private let container = PersistenceController.shared

    init() {
        // 自定义字体只在当前进程内注册，冷启动后必须先注册再排版，
        // 否则打开书籍时 UIFont(name:) 取不到字体会被回退成系统字体。
        FontRegistry.shared.loadIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(themeManager)
                .environmentObject(appSettings)
        }
        .modelContainer(container)
    }
}

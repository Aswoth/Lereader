import SwiftUI

@main
struct SwiftReadApp: App {
    @StateObject private var themeManager = ThemeManager()
    @StateObject private var appSettings = AppSettings()
    private let container = PersistenceController.shared

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(themeManager)
                .environmentObject(appSettings)
        }
        .modelContainer(container)
    }
}

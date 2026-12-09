import SwiftUI

/// 应用内更新：查 GitHub 最新 Release，有新版时弹窗，点下载调 LCSign 导入。
///
/// 公开仓库，不用鉴权。启动时每天最多静默查一次；手动点“检查更新”不受此限。
@MainActor
final class AppUpdateChecker: ObservableObject {
    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/Aswoth/Lereader/releases/latest")!
    private static let lastCheckDateKey = "swiftread.appUpdate.lastCheckDate"
    private static let notesLimit = 500

    @Published var presentedAlert: AppUpdateAlert?

    private var isChecking = false

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// 启动时静默查一次，每天最多一次；只有查到新版才弹窗。
    func checkOnLaunchIfNeeded() async {
        let today = Calendar.current.startOfDay(for: Date())
        if let last = UserDefaults.standard.object(forKey: Self.lastCheckDateKey) as? Date,
           Calendar.current.isDate(last, inSameDayAs: today) {
            return
        }
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckDateKey)
        await check(manual: false)
    }

    /// 手动查一次：有新版弹窗，没新版或网络失败给一句提示。
    func check(manual: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            if let info = try await fetchLatestRelease() {
                presentedAlert = .updateAvailable(info)
            } else if manual {
                presentedAlert = .notice("已是最新版本")
            }
        } catch {
            if manual {
                presentedAlert = .notice("检查更新失败，请稍后重试")
            }
        }
    }

    /// 有新版时调 LCSign 导入 IPA；没装 LCSign 时改用 Safari 打开 IPA 直链。
    func downloadUpdate(_ info: AppUpdateInfo) {
        var urlString = "loadcontroller://import?url=\(info.ipaURL.absoluteString)"
        if let sha256 = info.sha256 {
            urlString += "&sha256=\(sha256)"
        }
        if let url = URL(string: urlString), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
            return
        }
        UIApplication.shared.open(info.ipaURL)
    }

    /// 查最新 Release；比当前版新才返回，否则返回 nil。
    private func fetchLatestRelease() async throws -> AppUpdateInfo? {
        var request = URLRequest(url: Self.latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(GitHubRelease.self, from: data)
        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        guard isNewer(version, than: currentVersion) else { return nil }
        guard let ipa = release.assets.first(where: { $0.name.hasSuffix(".ipa") }),
              let ipaURL = URL(string: ipa.browserDownloadUrl) else {
            return nil
        }
        let notes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AppUpdateInfo(
            version: version,
            notes: notes.count > Self.notesLimit ? String(notes.prefix(Self.notesLimit)) + "…" : notes,
            ipaURL: ipaURL,
            sha256: await fetchSHA256(for: ipaURL))
    }

    /// 校验值：取 IPA 直链对应的 .ipa.sha256 文本文件首个 64 位十六进制串；取不到就不要。
    private func fetchSHA256(for ipaURL: URL) async -> String? {
        let shaURL = ipaURL.appendingPathExtension("sha256")
        guard let (data, response) = try? await URLSession.shared.data(from: shaURL),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let candidate = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard candidate.count == 64,
              candidate.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return candidate.lowercased()
    }

    /// 按数字分段比对版本号。
    private func isNewer(_ latest: String, than current: String) -> Bool {
        let a = latest.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

/// 更新信息：新版本号、更新内容、IPA 直链、可选校验值。
struct AppUpdateInfo: Equatable {
    var version: String
    var notes: String
    var ipaURL: URL
    var sha256: String?
}

/// 更新弹窗：有新版（下载更新 / 稍后），或一句提示（好）。
enum AppUpdateAlert: Identifiable {
    case updateAvailable(AppUpdateInfo)
    case notice(String)

    var id: String {
        switch self {
        case .updateAvailable(let info): return "update-\(info.version)"
        case .notice(let message): return "notice-\(message)"
        }
    }
}

private struct GitHubRelease: Decodable {
    var tagName: String
    var body: String?
    var assets: [GitHubAsset]
}

private struct GitHubAsset: Decodable {
    var name: String
    var browserDownloadUrl: String
}

import Foundation
import UIKit
import WebKit

/// 可安全清理的缓存分类。清理范围不包含书籍、阅读进度、书签、规则与字体。
struct CacheCategory: Identifiable {
    let id: String
    let title: String
    let detail: String
    let bytes: Int64
    let clear: () async -> Void
}

enum CacheManager {
    static func categories() -> [CacheCategory] {
        [
            CacheCategory(id: "images",
                          title: "图片缓存",
                          detail: "封面与正文图片的内存缓存",
                          bytes: 0) {
                CoverImageCache.clear()
                URLCache.shared.removeAllCachedResponses()
            },
            CacheCategory(id: "epub",
                          title: "EPUB 解析缓存",
                          detail: "解压后的临时资源，重新打开书籍时自动生成",
                          bytes: directorySize(AppPaths.epubCache)) {
                clearDirectory(AppPaths.epubCache)
            },
            CacheCategory(id: "txtindex",
                          title: "TXT 章节索引",
                          detail: "章节识别结果与分页缓存，清理后下次打开会自动重建",
                          bytes: txtIndexSize()) {
                clearTXTIndexes()
            },
            CacheCategory(id: "tmp",
                          title: "临时文件",
                          detail: "应用运行期间产生的临时文件",
                          bytes: directorySize(FileManager.default.temporaryDirectory)) {
                clearDirectory(FileManager.default.temporaryDirectory)
            },
            CacheCategory(id: "web",
                          title: "Web 缓存",
                          detail: "系统 WebKit 的可清理缓存",
                          bytes: 0) {
                await clearWebCache()
            }
        ]
    }

    static func totalSize(_ categories: [CacheCategory]) -> Int64 {
        categories.reduce(0) { $0 + $1.bytes }
    }

    static func clearAll(_ categories: [CacheCategory]) async {
        for category in categories {
            await category.clear()
        }
    }

    static func formatted(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: max(0, bytes))
    }

    // MARK: - 内部

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url,
                                                             includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                             options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    private static func txtIndexSize() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(at: AppPaths.library,
                                                                        includingPropertiesForKeys: [.fileSizeKey],
                                                                        options: [.skipsHiddenFiles]) else { return 0 }
        return files
            .filter { $0.lastPathComponent.hasSuffix(".txtindex.json") || $0.lastPathComponent.hasSuffix(".pages.json") }
            .reduce(into: Int64(0)) { total, url in
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(size)
                }
            }
    }

    private static func clearDirectory(_ url: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: url,
                                                                        includingPropertiesForKeys: nil,
                                                                        options: []) else { return }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func clearTXTIndexes() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: AppPaths.library,
                                                                        includingPropertiesForKeys: nil,
                                                                        options: [.skipsHiddenFiles]) else { return }
        for file in files where file.lastPathComponent.hasSuffix(".txtindex.json")
            || file.lastPathComponent.hasSuffix(".pages.json") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func clearWebCache() async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }
}

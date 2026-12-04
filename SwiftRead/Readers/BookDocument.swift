import Foundation
import UIKit

@MainActor
protocol BookDocument: AnyObject {
    var bookID: UUID { get }
    var displayTitle: String { get }
    var chapters: [Chapter] { get }
    var format: BookFormat { get }
    var totalCharacters: Int { get }

    func content(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent
    func search(query: String, progress: @escaping (Double) -> Void) async -> [SearchResult]
    /// 目录锚点（EPUB）跳转位置。
    func location(forHref href: String) -> (chapterIndex: Int, characterOffset: Int)?
    /// 设置正文净化转换器。传入 nil 表示恢复原始正文。
    /// 实现方需清空已解析章节缓存，保证从原始内容重新应用规则。
    func setTextPurifier(_ purifier: ((String) -> String)?)
    /// 章节的稳定标识（远程书籍用；本地书可为 nil）。
    /// 目录刷新后章节索引可能变化，恢复阅读位置要靠它。
    func stableKey(forChapter index: Int) -> String?
    /// 按稳定标识反查章节索引。
    func chapterIndex(forStableKey key: String) -> Int?
    /// 按资源标识取更高分辨率的插图（全屏查看用）。不支持时返回 nil。
    func image(forResolvedKey key: String, maxPixelSize: Int) async -> UIImage?
    /// 释放全屏查看用的临时图片缓存。
    func releaseFullScreenImages()
}

extension BookDocument {
    func location(forHref href: String) -> (chapterIndex: Int, characterOffset: Int)? { nil }
    func setTextPurifier(_ purifier: ((String) -> String)?) {}
    func stableKey(forChapter index: Int) -> String? { nil }
    func chapterIndex(forStableKey key: String) -> Int? { nil }
    func image(forResolvedKey key: String, maxPixelSize: Int) async -> UIImage? { nil }
    func releaseFullScreenImages() {}
}

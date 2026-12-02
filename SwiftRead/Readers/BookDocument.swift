import Foundation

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
}

extension BookDocument {
    func location(forHref href: String) -> (chapterIndex: Int, characterOffset: Int)? { nil }
    func setTextPurifier(_ purifier: ((String) -> String)?) {}
}

import Foundation
import UIKit

@MainActor
final class TXTDocument: BookDocument {
    let bookID: UUID
    let displayTitle: String
    let bookAuthor: String
    let totalCharacters: Int
    let chapters: [Chapter]
    let format: BookFormat = .txt

    private let index: TXTIndex
    private let data: Data
    private var contentCache: [String: ChapterContent] = [:]
    private var textPurifier: ((String) -> String)?

    func setTextPurifier(_ purifier: ((String) -> String)?) {
        textPurifier = purifier
        contentCache.removeAll()
    }

    private init(bookID: UUID,
                 title: String,
                 author: String,
                 data: Data,
                 index: TXTIndex) {
        self.bookID = bookID
        self.displayTitle = title
        self.bookAuthor = author
        self.data = data
        self.index = index
        self.totalCharacters = index.totalCharacters
        self.chapters = index.chapters.enumerated().map { offset, record in
            Chapter(index: offset,
                    title: record.title,
                    level: record.level,
                    charCount: record.charCount,
                    isContinuation: record.isContinuation)
        }
    }

    static func open(bookID: UUID,
                     url: URL,
                     title: String,
                     author: String,
                     cachedIndex: TXTIndex?) throws -> TXTDocument {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw BookDocumentError.fileNotFound
        }
        let index: TXTIndex
        if let cachedIndex,
           cachedIndex.byteLength == data.count,
           cachedIndex.version == TXTIndexer.indexVersion,
           cachedIndex.ruleVersion == DirectoryRuleStore.shared.versionToken {
            index = cachedIndex
        } else {
            index = try TXTIndexer.index(data: data)
            TXTIndexStore.save(index, bookID: bookID)
        }
        return TXTDocument(bookID: bookID, title: title, author: author, data: data, index: index)
    }

    func content(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        guard chapterIndex >= 0, chapterIndex < index.chapters.count else {
            throw BookDocumentError.corruptedFile("章节不存在")
        }
        let key = "\(chapterIndex)-\(includeChapterTitle ? 1 : 0)"
        if let cached = contentCache[key] { return cached }

        let record = index.chapters[chapterIndex]
        let start = max(0, min(record.byteStart, data.count))
        let end = max(start, min(record.byteEnd, data.count))
        guard start < end,
              let decoded = TextEncodingDetector.decode(data.subdata(in: start..<end),
                                                         index.encoding,
                                                         trimmingTail: true) else {
            throw BookDocumentError.unsupportedEncoding
        }

        var text = decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        // 净化在切分段落前执行，支持跨行规则；仅处理正文纯文本。
        if let textPurifier {
            text = textPurifier(text)
        }

        var lines = text.components(separatedBy: "\n")
        let builder = SemanticTextBuilder()

        if includeChapterTitle,
           let firstContentIndex = lines.firstIndex(where: { !$0.trimmed.isEmpty }),
           lines[firstContentIndex].trimmed == record.title {
            builder.addParagraph([SemanticRun(text: record.title)],
                                 role: .heading1,
                                 anchor: lines[firstContentIndex].trimmed)
            lines.removeSubrange(0...firstContentIndex)
        }

        for line in lines {
            let trimmed = line.trimmed
            guard !trimmed.isEmpty else { continue }
            builder.addParagraph([SemanticRun(text: trimmed)], role: .body)
        }

        let result = builder.build()
        var attributed = result.attributed
        if includeChapterTitle {
            // 标记阅读器生成的章节标题组件，供标题样式设置使用。
            let marked = NSMutableAttributedString(attributedString: attributed)
            if ChapterHeaderMarker.markExistingHeader(in: marked) {
                attributed = marked
            }
        }
        let content = ChapterContent(chapterIndex: chapterIndex,
                                     title: record.title,
                                     attributed: attributed,
                                     plainText: attributed.string,
                                     anchors: result.anchors)
        if contentCache.count > 24 { contentCache.removeAll() }
        contentCache[key] = content
        return content
    }

    func search(query: String, progress: @escaping (Double) -> Void) async -> [SearchResult] {
        let trimmed = query.trimmed
        guard trimmed.count >= 1 else { return [] }
        var results: [SearchResult] = []
        let total = max(index.chapters.count, 1)

        for (offset, record) in index.chapters.enumerated() {
            if Task.isCancelled { break }
            progress(Double(offset) / Double(total))
            guard let content = try? await content(of: offset, includeChapterTitle: true) else { continue }
            let text = content.plainText as NSString
            guard text.length > 0 else { continue }
            var searchRange = NSRange(location: 0, length: text.length)
            var matchesInChapter = 0
            while searchRange.length > 0, matchesInChapter < 30 {
                let found = text.range(of: trimmed, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound { break }
                let snippet = Self.snippet(in: text, around: found)
                results.append(SearchResult(chapterIndex: offset,
                                            chapterTitle: record.title,
                                            location: found.location,
                                            length: found.length,
                                            snippet: snippet,
                                            matchText: trimmed))
                matchesInChapter += 1
                let next = NSMaxRange(found)
                if next >= text.length { break }
                searchRange = NSRange(location: next, length: text.length - next)
                if results.count >= 300 { break }
            }
            if results.count >= 300 { break }
        }
        progress(1)
        return results
    }

    static func snippet(in text: NSString, around range: NSRange) -> String {
        let context = 28
        let start = max(0, range.location - context)
        let end = min(text.length, NSMaxRange(range) + context)
        var snippet = text.substring(with: NSRange(location: start, length: end - start))
        snippet = snippet.replacingOccurrences(of: "\n", with: " ")
        if start > 0 { snippet = "…" + snippet }
        if end < text.length { snippet += "…" }
        return snippet
    }
}

/// TXT 索引缓存，避免每次打开都重新扫描大文件。
enum TXTIndexStore {
    private static func url(for bookID: UUID) -> URL {
        AppPaths.library.appendingPathComponent("\(bookID.uuidString).txtindex.json")
    }

    static func load(bookID: UUID) -> TXTIndex? {
        guard let data = try? Data(contentsOf: url(for: bookID)),
              let index = try? JSONDecoder().decode(TXTIndex.self, from: data) else { return nil }
        return index
    }

    static func save(_ index: TXTIndex, bookID: UUID) {
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: url(for: bookID), options: .atomic)
        }
    }

    static func remove(bookID: UUID) {
        try? FileManager.default.removeItem(at: url(for: bookID))
    }
}

import Foundation
import SwiftData

@MainActor
enum LibraryStore {
    /// 删除单本书籍（含关联数据与本地文件）。
    static func delete(_ book: Book, context: ModelContext) {
        _ = delete([book], context: context)
    }

    /// 批量删除：与单本删除共用同一套清理逻辑，最后只保存一次，
    /// 避免连续点击或大批量操作时反复提交导致界面与数据库不一致。
    /// 返回是否成功写入本地存储。
    @discardableResult
    static func delete(_ books: [Book], context: ModelContext) -> Bool {
        guard !books.isEmpty else { return true }
        for book in books {
            removeRecords(for: book, context: context)
        }
        do {
            try context.save()
            return true
        } catch {
            return false
        }
    }

    /// 清理单本书籍的关联记录与本地文件（不提交保存，由调用方统一 save）。
    /// 只删除 App 自己保存的副本、封面、章节索引与分页缓存，
    /// 不会触碰用户通过「文件」App 导入的原始文件。
    private static func removeRecords(for book: Book, context: ModelContext) {
        let bookID = book.id
        // 删除前验证：bookID 必须唯一定位到当前这条记录。
        // 出现同 id 多条属于数据异常，终止该书的删除，绝不批量误伤。
        if let matches = try? context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.id == bookID })) {
            guard matches.count == 1, matches.first === book else { return }
        }
        BookFileStore.deleteFiles(for: book)

        if let bookmarks = try? context.fetch(FetchDescriptor<Bookmark>(predicate: #Predicate { $0.bookID == bookID })) {
            for bookmark in bookmarks { context.delete(bookmark) }
        }
        if let highlights = try? context.fetch(FetchDescriptor<Highlight>(predicate: #Predicate { $0.bookID == bookID })) {
            for highlight in highlights { context.delete(highlight) }
        }
        if let progress = try? context.fetch(FetchDescriptor<ReadingProgress>(predicate: #Predicate { $0.bookID == bookID })) {
            for item in progress { context.delete(item) }
        }
        let ruleBookKey = bookID.uuidString
        if let rules = try? context.fetch(FetchDescriptor<ReplacementRule>()) {
            for rule in rules where rule.bookID == ruleBookKey {
                context.delete(rule)
            }
        }
        context.delete(book)
    }

    static func rename(_ book: Book, to title: String, context: ModelContext) {
        let trimmed = title.trimmed
        guard !trimmed.isEmpty else { return }
        book.title = trimmed
        try? context.save()
    }

    static func toggleFavorite(_ book: Book, context: ModelContext) {
        _ = setFavorite(!book.isFavorite, for: [book], context: context)
    }

    /// 批量设置收藏状态（收藏 / 取消收藏共用一个入口），只提交一次。
    /// 返回是否成功写入本地存储；状态本就是目标值时视为成功。
    @discardableResult
    static func setFavorite(_ favorite: Bool, for books: [Book], context: ModelContext) -> Bool {
        guard !books.isEmpty else { return true }
        var changed = false
        for book in books where book.isFavorite != favorite {
            book.isFavorite = favorite
            changed = true
        }
        guard changed else { return true }
        do {
            try context.save()
            return true
        } catch {
            return false
        }
    }

    static func saveProgress(location: ReadingLocation,
                             progress: Double,
                             chapterKey: String? = nil,
                             in book: Book,
                             context: ModelContext) {
        book.lastReadChapter = location.chapterIndex
        if let chapterKey, !chapterKey.isEmpty {
            book.remoteChapterKey = chapterKey
        }
        book.lastReadPage = location.pageIndex
        book.lastReadCharOffset = location.characterOffset
        book.totalProgress = min(max(progress, 0), 1)
        book.lastReadDate = Date()

        let bookID = book.id
        let descriptor = FetchDescriptor<ReadingProgress>(predicate: #Predicate { $0.bookID == bookID })
        if let existing = try? context.fetch(descriptor).first {
            existing.chapterIndex = location.chapterIndex
            existing.pageIndex = location.pageIndex
            existing.characterOffset = location.characterOffset
            existing.scrollOffset = location.scrollRatio
            existing.progress = book.totalProgress
            existing.lastUpdated = Date()
        } else {
            let record = ReadingProgress(bookID: bookID,
                                         chapterIndex: location.chapterIndex,
                                         pageIndex: location.pageIndex,
                                         scrollOffset: location.scrollRatio,
                                         progress: book.totalProgress,
                                         characterOffset: location.characterOffset)
            context.insert(record)
        }
        try? context.save()
    }

    static func addBookmark(book: Book,
                            chapterIndex: Int,
                            pageIndex: Int,
                            location: Int,
                            chapterTitle: String,
                            preview: String,
                            note: String = "",
                            context: ModelContext) -> Bookmark {
        let bookmark = Bookmark(bookID: book.id,
                                chapterIndex: chapterIndex,
                                pageIndex: pageIndex,
                                location: location,
                                chapterTitle: chapterTitle,
                                previewText: preview,
                                note: note)
        context.insert(bookmark)
        try? context.save()
        return bookmark
    }

    static func addHighlight(book: Book,
                             chapterIndex: Int,
                             location: Int,
                             length: Int,
                             text: String,
                             colorHex: String,
                             note: String = "",
                             context: ModelContext) -> Highlight {
        let highlight = Highlight(bookID: book.id,
                                  chapterIndex: chapterIndex,
                                  location: location,
                                  length: length,
                                  text: text,
                                  colorHex: colorHex,
                                  note: note)
        context.insert(highlight)
        try? context.save()
        return highlight
    }

    static func recordReadingTime(_ seconds: TimeInterval, for book: Book, context: ModelContext) {
        guard seconds > 1 else { return }
        book.readingSeconds += seconds
        try? context.save()
    }
}

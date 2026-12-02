import Foundation
import SwiftData

@MainActor
enum LibraryStore {
    static func delete(_ book: Book, context: ModelContext) {
        let bookID = book.id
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
        try? context.save()
    }

    static func rename(_ book: Book, to title: String, context: ModelContext) {
        let trimmed = title.trimmed
        guard !trimmed.isEmpty else { return }
        book.title = trimmed
        try? context.save()
    }

    static func toggleFavorite(_ book: Book, context: ModelContext) {
        book.isFavorite.toggle()
        try? context.save()
    }

    static func saveProgress(location: ReadingLocation,
                             progress: Double,
                             in book: Book,
                             context: ModelContext) {
        book.lastReadChapter = location.chapterIndex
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

import Foundation
import SwiftData

enum BookFormat: String, Codable, CaseIterable, Sendable {
    case txt
    case epub

    var displayName: String {
        switch self {
        case .txt: return "TXT"
        case .epub: return "EPUB"
        }
    }

    var fileExtension: String { rawValue }

    static func detect(from url: URL) -> BookFormat? {
        switch url.pathExtension.lowercased() {
        case "txt", "text": return .txt
        case "epub": return .epub
        default: return nil
        }
    }
}

enum BookSortOrder: String, CaseIterable, Identifiable {
    case recentRead
    case recentlyAdded
    case title
    case progress

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentRead: return "最近阅读"
        case .recentlyAdded: return "最近添加"
        case .title: return "书名"
        case .progress: return "阅读进度"
        }
    }
}

@Model
final class Book {
    @Attribute(.unique) var id: UUID
    var title: String
    var author: String
    var publisher: String
    var fileName: String
    var storedFileName: String
    var formatRaw: String
    var coverFileName: String?
    var totalProgress: Double
    var lastReadDate: Date?
    var lastReadChapter: Int
    var lastReadPage: Int
    var lastReadCharOffset: Int
    var isFavorite: Bool
    var addedDate: Date
    var readingSeconds: Double
    var identifier: String
    var language: String
    var totalCharacterCount: Int
    var contentHash: String?
    var settingsData: Data?

    init(id: UUID = UUID(),
         title: String,
         author: String = "",
         publisher: String = "",
         fileName: String,
         storedFileName: String,
         format: BookFormat,
         coverFileName: String? = nil,
         identifier: String = "",
         language: String = "",
         totalCharacterCount: Int = 0,
         contentHash: String? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.publisher = publisher
        self.fileName = fileName
        self.storedFileName = storedFileName
        self.formatRaw = format.rawValue
        self.coverFileName = coverFileName
        self.totalProgress = 0
        self.lastReadDate = nil
        self.lastReadChapter = 0
        self.lastReadPage = 0
        self.lastReadCharOffset = 0
        self.isFavorite = false
        self.addedDate = Date()
        self.readingSeconds = 0
        self.identifier = identifier
        self.language = language
        self.totalCharacterCount = totalCharacterCount
        self.contentHash = contentHash
        self.settingsData = nil
    }

    var format: BookFormat { BookFormat(rawValue: formatRaw) ?? .txt }

    var displayAuthor: String { author.trimmingCharacters(in: .whitespaces).isEmpty ? "未知作者" : author }

    var hasStarted: Bool { lastReadDate != nil }

    var progressLabel: String {
        hasStarted ? "\(Int((totalProgress * 100).rounded()))%" : "未阅读"
    }

    var settings: ReadingSettings {
        if let data = settingsData,
           let decoded = try? JSONDecoder().decode(ReadingSettings.self, from: data) {
            return decoded
        }
        return ReadingSettings()
    }

    func apply(settings: ReadingSettings) {
        settingsData = try? JSONEncoder().encode(settings)
    }

    var readingTimeLabel: String {
        let minutes = Int(readingSeconds / 60)
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        return "\(hours) 小时 \(minutes % 60) 分钟"
    }
}

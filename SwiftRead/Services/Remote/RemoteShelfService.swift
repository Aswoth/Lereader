import Foundation
import SwiftData

/// 把远程书籍落到书架的唯一入口。
///
/// 发现页的「加入书架」、后续的换源/批量收藏都应走这里，保证：
/// - 同一书源下的同一本书只保留一条；
/// - 封面存成本地文件，书架与阅读器都能离线显示；
/// - `remoteLinkData` 保存书源 URL 与请求对象，书源 ID 变化后仍能找回。
@MainActor
enum RemoteShelfService {
    /// 同一书源 + 同一书籍地址视为同一本。
    static func existing(source: BookSource, bookURL: String, context: ModelContext) -> Book? {
        let target = "\(source.sourceURL)#\(bookURL)"
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.originRaw == "remote" })
        let all = (try? context.fetch(descriptor)) ?? []
        return all.first { $0.remoteLink?.shelfKey == target }
    }

    @discardableResult
    static func add(book: RemoteBook,
                    detail: RemoteBookDetail?,
                    source: BookSource,
                    context: ModelContext) async -> Book? {
        if let existing = existing(source: source, bookURL: book.bookURL, context: context) {
            if let detail, existing.remoteChapterCount != detail.chapters.count {
                existing.remoteChapterCount = detail.chapters.count
                try? context.save()
            }
            return existing
        }

        let link = RemoteBookLink(book: book, source: source)
        let shelf = Book(title: detail?.name ?? book.name,
                         author: detail?.author ?? book.author,
                         publisher: source.name,
                         fileName: "",
                         storedFileName: "",
                         format: .remote,
                         identifier: book.bookURL,
                         origin: .remote)
        shelf.remoteLinkData = link.encoded()
        shelf.remoteChapterCount = detail?.chapters.count ?? 0
        context.insert(shelf)

        // 封面存本地：书架滚动与阅读器都不该为一张封面反复联网。
        let cover = detail?.coverURL.isEmpty == false ? (detail?.coverURL ?? "") : book.coverURL
        if !cover.isEmpty {
            let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
            if let image = await BookSourceImageLoader.shared.image(for: cover,
                                                                    sourceID: source.id,
                                                                    referer: referer),
               let name = BookFileStore.saveCover(image, bookID: shelf.id) {
                shelf.coverFileName = name
            }
        }
        do {
            try context.save()
            return shelf
        } catch {
            context.rollback()
            return nil
        }
    }
}

import Foundation
import SwiftData
import UIKit
import CryptoKit

struct ImportFailure: Identifiable {
    let id = UUID()
    let fileName: String
    let message: String
}

struct ImportReport {
    var imported: [Book] = []
    /// 命中已有书籍（内容相同）而跳过的条目。
    var reused: [Book] = []
    var failures: [ImportFailure] = []

    var summary: String {
        if failures.isEmpty {
            if imported.isEmpty, !reused.isEmpty {
                return "书籍已在书架中"
            }
            return "成功导入 \(imported.count) 本书"
        }
        if imported.isEmpty, reused.isEmpty {
            return failures.first?.message ?? "导入失败"
        }
        return "导入 \(imported.count) 本，\(failures.count) 本失败"
    }
}

@MainActor
enum BookImporter {
    static func importFiles(_ urls: [URL],
                            context: ModelContext,
                            progress: @escaping (String, Double) -> Void) async -> ImportReport {
        var report = ImportReport()
        let total = max(urls.count, 1)

        for (index, url) in urls.enumerated() {
            if Task.isCancelled { break }
            progress(url.lastPathComponent, Double(index) / Double(total))
            do {
                let result = try await importSingle(url: url, context: context)
                if result.isNew {
                    report.imported.append(result.book)
                } else {
                    report.reused.append(result.book)
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                report.failures.append(ImportFailure(fileName: url.lastPathComponent, message: message))
            }
            progress(url.lastPathComponent, Double(index + 1) / Double(total))
        }
        return report
    }

    private static func importSingle(url: URL, context: ModelContext) async throws -> (book: Book, isNew: Bool) {
        guard let format = BookFormat.detect(from: url) else {
            throw BookDocumentError.corruptedFile("仅支持 TXT 与 EPUB 格式")
        }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let bookID = UUID()
        let destination = BookFileStore.destinationURL(bookID: bookID, format: format)
        let copied = try copyFile(from: url, to: destination)
        guard copied else { throw BookDocumentError.corruptedFile("无法读取文件") }

        let contentHash = try sha256(of: destination)
        if let existing = try existingBook(withHash: contentHash, context: context) {
            try? FileManager.default.removeItem(at: destination)
            return (existing, false)
        }

        let baseTitle = url.deletingPathExtension().lastPathComponent
        do {
            let book: Book
            switch format {
            case .txt:
                book = try buildTXTBook(bookID: bookID,
                                        fileURL: destination,
                                        title: baseTitle,
                                        originalName: url.lastPathComponent)
            case .epub:
                book = try buildEPUBBook(bookID: bookID,
                                         fileURL: destination,
                                         title: baseTitle,
                                         originalName: url.lastPathComponent)
            }
            book.contentHash = contentHash
            context.insert(book)
            try context.save()
            return (book, true)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// 按文件内容哈希查找是否已导入过同一本书。
    private static func existingBook(withHash hash: String, context: ModelContext) throws -> Book? {
        var descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.contentHash == hash })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// 分块计算 SHA-256，避免大文件一次性载入内存。
    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func buildTXTBook(bookID: UUID,
                                     fileURL: URL,
                                     title: String,
                                     originalName: String) throws -> Book {
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
            throw BookDocumentError.fileNotFound
        }
        let index = try TXTIndexer.index(data: data)
        TXTIndexStore.save(index, bookID: bookID)
        let coverName = CoverFactory.saveGeneratedCover(title: title, author: "", bookID: bookID)
        return Book(id: bookID,
                    title: title,
                    author: "",
                    publisher: "",
                    fileName: originalName,
                    storedFileName: fileURL.lastPathComponent,
                    format: .txt,
                    coverFileName: coverName,
                    identifier: "",
                    language: "",
                    totalCharacterCount: index.totalCharacters)
    }

    private static func buildEPUBBook(bookID: UUID,
                                      fileURL: URL,
                                      title: String,
                                      originalName: String) throws -> Book {
        let document = try EPUBDocument(bookID: bookID,
                                        url: fileURL,
                                        fallbackTitle: title,
                                        fallbackAuthor: "")
        var coverName: String?
        if let coverData = document.coverImageData {
            coverName = BookFileStore.saveCoverData(coverData, bookID: bookID)
        }
        if coverName == nil {
            coverName = CoverFactory.saveGeneratedCover(title: document.displayTitle,
                                                        author: document.metadata.author,
                                                        bookID: bookID)
        }
        return Book(id: bookID,
                    title: document.displayTitle,
                    author: document.metadata.author,
                    publisher: document.metadata.publisher,
                    fileName: originalName,
                    storedFileName: fileURL.lastPathComponent,
                    format: .epub,
                    coverFileName: coverName,
                    identifier: document.metadata.identifier,
                    language: document.metadata.language,
                    totalCharacterCount: document.totalCharacters)
    }

    private static func copyFile(from source: URL, to destination: URL) throws -> Bool {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            try? manager.removeItem(at: destination)
        }
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copyError: Error?
        var success = false

        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            do {
                try manager.copyItem(at: readable, to: destination)
                success = true
            } catch {
                copyError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let copyError, !success {
            // 某些文件（例如 App 沙盒内的临时文件）无法通过 coordinator 读取，直接复制兜底
            do {
                try manager.copyItem(at: source, to: destination)
                success = true
            } catch {
                throw copyError
            }
        }
        return success
    }
}

import Foundation

/// 发现页的远程书籍（不会自动写入本地书架）。
struct RemoteBook: Identifiable, Hashable {
    var id: String { bookURL.isEmpty ? "\(name)-\(author)" : bookURL }
    let name: String
    let author: String
    let kind: String
    let intro: String
    let coverURL: String
    let bookURL: String
    let lastChapter: String
}

struct RemoteChapter: Identifiable, Hashable {
    var id: String { url.isEmpty ? name : url }
    let name: String
    let url: String
}

struct RemoteBookDetail {
    let name: String
    let author: String
    let kind: String
    let intro: String
    let coverURL: String
    let chapters: [RemoteChapter]
}

struct BookSourceCategory: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let url: String
}

enum BookSourceServiceError: LocalizedError {
    case noExploreRule
    case ruleFailed(String)
    case emptyResult
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .noExploreRule: return "该书源没有配置发现页规则（exploreUrl 或 ruleExplore 为空）"
        case .ruleFailed(let m): return "书源规则执行失败：\(m)"
        case .emptyResult: return "没有获取到内容，可能是规则不匹配或站点结构已变化"
        case .unsupported(let m): return m
        }
    }
}

/// 书源业务层：分类、书籍列表、详情、目录。
final class BookSourceService {
    static let shared = BookSourceService()

    private var categoryCache: [UUID: (date: Date, items: [BookSourceCategory])] = [:]
    private var listCache: [String: (date: Date, items: [RemoteBook])] = [:]
    private let cacheLifetime: TimeInterval = 300

    // MARK: - 分类

    /// 同步解析纯文本分类（管理页做概览用）；脚本分类由 `categoriesAsync` 生成。
    func categories(for source: BookSource) -> [BookSourceCategory] {
        if let cached = categoryCache[source.id], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.items
        }
        let raw = source.exploreURL
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("@js:"),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<js>") else {
            return []
        }
        var items: [BookSourceCategory] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // 格式：分类名::地址
            let parts = trimmed.components(separatedBy: "::")
            guard parts.count >= 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let url = parts[1...].joined(separator: "::")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !url.isEmpty else { continue }
            items.append(BookSourceCategory(name: name, url: url))
        }
        categoryCache[source.id] = (Date(), items)
        return items
    }

    /// 异步读取分类：支持 exploreUrl 的 `@js:` / `<js>` 脚本（返回 {title,url} 数组）。
    func categoriesAsync(for source: BookSource) async -> [BookSourceCategory] {
        if let cached = categoryCache[source.id], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.items
        }
        let raw = source.exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }

        let engine = LegadoJavaScriptEngine.shared
        if raw.hasPrefix("@js:") || raw.hasPrefix("<js>") {
            var code = raw
            if code.hasPrefix("@js:") { code = String(code.dropFirst(4)) }
            if code.hasPrefix("<js>") {
                code = String(code.dropFirst(4))
                if let end = code.range(of: "</js>") { code = String(code[..<end.lowerBound]) }
            }
            if let object = engine.evaluateJSON(code) {
                let items = parseCategoryObjects(object, source: source)
                if !items.isEmpty {
                    categoryCache[source.id] = (Date(), items)
                    return items
                }
            }
            return []
        }

        let items = categories(for: source)
        return items
    }

    private func parseCategoryObjects(_ object: Any, source: BookSource) -> [BookSourceCategory] {
        var array: [Any] = []
        if let list = object as? [Any] {
            array = list
        } else if let dict = object as? [String: Any] {
            for key in ["data", "list", "items", "result"] {
                if let list = dict[key] as? [Any] { array = list; break }
            }
        }
        var items: [BookSourceCategory] = []
        for item in array {
            guard let dict = item as? [String: Any] else { continue }
            let title = (dict["title"] as? String) ?? (dict["name"] as? String) ?? ""
            let url = (dict["url"] as? String) ?? ""
            guard !title.isEmpty else { continue }
            // 用 null 表示「全部」的分类在阅读 3.0 里表示首页，这里跳过无法请求的项。
            guard !url.isEmpty else { continue }
            items.append(BookSourceCategory(name: title,
                                            url: expandPage(url, page: 1, source: source)))
        }
        return items
    }

    // MARK: - 分类书籍

    func books(in category: BookSourceCategory,
               source: BookSource,
               page: Int = 1,
               forceRefresh: Bool = false) async throws -> [RemoteBook] {
        let cacheKey = "\(source.id)-\(category.name)-\(page)"
        if !forceRefresh,
           let cached = listCache[cacheKey],
           Date().timeIntervalSince(cached.date) < cacheLifetime,
           !cached.items.isEmpty {
            return cached.items
        }

        let ruleExplore = source.ruleDictionary("ruleExplore")
        let bookListRule = ruleExplore["bookList"] ?? ""
        guard !bookListRule.isEmpty else {
            throw BookSourceServiceError.noExploreRule
        }

        let target = expandPage(category.url, page: page, source: source)
        guard let absolute = absoluteURL(target, source: source) else {
            throw BookSourceServiceError.ruleFailed("分类地址为空")
        }
        let headers = parseHeaders(source.header)
        let response = try await BookSourceNetwork.shared.fetch(urlString: absolute.absoluteString,
                                                                headers: headers,
                                                                charset: nil,
                                                                referer: source.sourceURL)
        let document = HTMLDocument.parse(response.text)
        let context = LegadoRuleContext(source: source, baseURL: response.finalURL)

        let listNodes = document.select(bookListRule)
        guard !listNodes.isEmpty else { throw BookSourceServiceError.emptyResult }

        let books = listNodes.compactMap { node -> RemoteBook? in
            let name = firstValue(ruleExplore["name"], nodes: [node], context: context)
            guard !name.isEmpty else { return nil }
            let author = firstValue(ruleExplore["author"], nodes: [node], context: context)
            let kind = firstValue(ruleExplore["kind"], nodes: [node], context: context)
            let intro = firstValue(ruleExplore["intro"], nodes: [node], context: context)
            let coverRaw = firstValue(ruleExplore["coverUrl"], nodes: [node], context: context)
            let bookRaw = firstValue(ruleExplore["bookUrl"], nodes: [node], context: context)
            let lastChapter = firstValue(ruleExplore["lastChapter"], nodes: [node], context: context)
            let resultBase = response.finalURL
            return RemoteBook(name: name,
                              author: author.isEmpty ? "未知作者" : author,
                              kind: kind,
                              intro: intro,
                              coverURL: resolve(coverRaw, base: resultBase),
                              bookURL: resolve(bookRaw, base: resultBase),
                              lastChapter: lastChapter)
        }
        guard !books.isEmpty else { throw BookSourceServiceError.emptyResult }
        listCache[cacheKey] = (Date(), books)
        return books
    }

    // MARK: - 详情与目录

    func detail(for book: RemoteBook, source: BookSource) async throws -> RemoteBookDetail {
        guard let url = URL(string: book.bookURL), !book.bookURL.isEmpty else {
            throw BookSourceServiceError.ruleFailed("书籍地址为空")
        }
        let headers = parseHeaders(source.header)
        let response = try await BookSourceNetwork.shared.fetch(urlString: url.absoluteString,
                                                                headers: headers,
                                                                referer: source.sourceURL)
        let document = HTMLDocument.parse(response.text)
        let context = LegadoRuleContext(source: source, baseURL: response.finalURL,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL])
        let info = source.ruleDictionary("ruleBookInfo")
        let name = firstValue(info["name"], in: document, context: context, fallback: book.name)
        let author = firstValue(info["author"], in: document, context: context, fallback: book.author)
        let kind = firstValue(info["kind"], in: document, context: context, fallback: book.kind)
        let intro = firstValue(info["intro"], in: document, context: context, fallback: book.intro)
        let coverRaw = firstValue(info["coverUrl"], in: document, context: context, fallback: book.coverURL)
        let tocRule = source.ruleDictionary("ruleToc")
        let chapters = parseChapters(document: document, rule: tocRule, base: response.finalURL, source: source)
        return RemoteBookDetail(name: name, author: author, kind: kind, intro: intro,
                                coverURL: resolve(coverRaw, base: response.finalURL),
                                chapters: chapters)
    }

    func chapters(for book: RemoteBook, source: BookSource) async throws -> [RemoteChapter] {
        let detail = try await detail(for: book, source: source)
        return detail.chapters
    }

    private func parseChapters(document: HTMLDocument,
                               rule: [String: String],
                               base: URL,
                               source: BookSource) -> [RemoteChapter] {
        let listRule = rule["chapterList"] ?? ""
        guard !listRule.isEmpty else { return [] }
        let nameRule = rule["chapterName"] ?? "text"
        let urlRule = rule["chapterUrl"] ?? "href"
        let nodes = document.select(listRule)
        let context = LegadoRuleContext(source: source, baseURL: base)
        return nodes.compactMap { node in
            let name = LegadoRuleEngine.values(nameRule, in: [node], context: context).first ?? ""
            let href = LegadoRuleEngine.values(urlRule, in: [node], context: context).first ?? ""
            guard !name.isEmpty else { return nil }
            return RemoteChapter(name: name, url: resolve(href, base: base))
        }
    }

    // MARK: - 辅助

    func expandPage(_ url: String, page: Int, source: BookSource) -> String {
        var result = url
        // <首页后缀,后续页后缀>：例如 <,index_{{page}}.html>
        if let start = result.firstIndex(of: "<"), let end = result.lastIndex(of: ">"), start < end {
            let inside = String(result[result.index(after: start)..<end])
            let parts = inside.components(separatedBy: ",")
            let prefix = String(result[..<start])
            let suffix = String(result[result.index(after: end)...])
            if page <= 1 {
                result = prefix + (parts.first ?? "") + suffix
            } else {
                let template = parts.count > 1 ? parts[1] : (parts.first ?? "")
                result = prefix + template.replacingOccurrences(of: "{{page}}", with: "\(page)") + suffix
            }
        }
        result = result.replacingOccurrences(of: "{{page}}", with: "\(page)")
        result = result.replacingOccurrences(of: "{{baseUrl}}", with: source.sourceURL)
        return result
    }

    private func absoluteURL(_ path: String, source: BookSource) -> URL? {
        if let url = URL(string: path), url.scheme != nil { return url }
        guard let base = URL(string: source.sourceURL) else { return nil }
        return URL(string: path, relativeTo: base)
    }

    func resolve(_ path: String, base: URL?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        guard let base else { return trimmed }
        return URL(string: trimmed, relativeTo: base)?.absoluteString ?? trimmed
    }

    func parseHeaders(_ raw: String) -> [String: String] {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object.reduce(into: [:]) { $0["\($1.key)"] = "\($1.value)" }
    }

    private func firstValue(_ rule: String?,
                            in document: HTMLDocument,
                            context: LegadoRuleContext,
                            fallback: String) -> String {
        guard let rule, !rule.isEmpty else { return fallback }
        let value = LegadoRuleEngine.value(rule, in: document, context: context)
        return value.isEmpty ? fallback : value
    }

    private func firstValue(_ rule: String?,
                            nodes: [HTMLNode],
                            context: LegadoRuleContext) -> String {
        guard let rule, !rule.isEmpty else { return "" }
        return LegadoRuleEngine.values(rule, in: nodes, context: context).first ?? ""
    }
}

extension BookSource {
    static var placeholder: BookSource {
        BookSource(id: UUID(), name: "", group: "", sourceURL: "", type: 0,
                   enabled: false, enabledExplore: false, exploreURL: "", searchURL: "",
                   header: "", comment: "", weight: 0, lastUpdateTime: 0,
                   importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
    }
}

import Foundation

/// 发现 / 搜索 / 详情页的远程书籍（不会自动写入本地书架）。
struct RemoteBook: Identifiable, Hashable {
    /// 书源内唯一：不同书源的同名书必须区分开。
    var id: String { "\(sourceID.uuidString)#\(bookURL.isEmpty ? name + author : bookURL)" }
    let sourceID: UUID
    let name: String
    let author: String
    let kind: String
    let intro: String
    let coverURL: String
    let bookURL: String
    let lastChapter: String
    /// `bookUrl` 规则返回 `{url, method, body}` 对象时，详情/目录/正文都按这份请求执行。
    var requestSpec: LegadoRequestSpec? = nil

    var displayAuthor: String {
        author.trimmingCharacters(in: .whitespaces).isEmpty ? "未知作者" : author
    }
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
    let lastChapter: String
    let chapters: [RemoteChapter]
}

/// 一章正文（纯文本）。
struct RemoteChapterContent {
    let title: String
    let text: String
}

struct BookSourceCategory: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let url: String
}

enum BookSourceServiceError: LocalizedError {
    case noExploreRule
    case noSearchRule
    case noContentRule
    case ruleFailed(String)
    case emptyResult
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .noExploreRule: return "该书源没有配置发现页规则（exploreUrl 或 ruleExplore.bookList 为空）"
        case .noSearchRule: return "该书源没有配置搜索地址（searchUrl 为空）"
        case .noContentRule: return "该书源没有配置正文规则（ruleContent.content 为空）"
        case .ruleFailed(let m): return "书源规则执行失败：\(m)"
        case .emptyResult: return "没有获取到内容，可能是规则不匹配或站点结构已变化"
        case .unsupported(let m): return m
        }
    }
}

/// 书源业务层：分类、书籍列表、搜索、详情、目录、正文。
///
/// 五个阶段共用同一套「取页面 → 选列表 → 逐项求值」流水线，
/// 保证 HTML / JSON / JS 三类书源不会各写一套互不兼容的解析。
final class BookSourceService {
    static let shared = BookSourceService()

    private var categoryCache: [UUID: (date: Date, items: [BookSourceCategory])] = [:]
    private var listCache: [String: (date: Date, items: [RemoteBook])] = [:]
    private let cacheLifetime: TimeInterval = 300

    // MARK: - 分类

    /// 同步解析纯文本 / JSON 分类（管理页概览用）；脚本分类走 `categoriesAsync`。
    func categories(for source: BookSource) -> [BookSourceCategory] {
        if let cached = categoryCache[source.id], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.items
        }
        let raw = source.exploreURL
        guard !LegadoExplore.isScript(raw) else { return [] }
        let items = LegadoExplore.categories(from: raw, source: source)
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

        if LegadoExplore.isScript(raw) {
            var code = raw
            if code.hasPrefix("@js:") { code = String(code.dropFirst(4)) }
            if code.hasPrefix("<js>") {
                code = String(code.dropFirst(4))
                if let end = code.range(of: "</js>") { code = String(code[..<end.lowerBound]) }
            }
            if let object = LegadoJavaScriptEngine.shared.evaluateJSON(code, source: source) {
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
            let rawURL = (dict["url"] as? String) ?? ""
            guard !title.isEmpty else { continue }
            let url = rawURL.trimmingCharacters(in: .whitespaces).isEmpty ? source.sourceURL : rawURL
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

        // 阅读 3.0 的 ExploreRule 继承自 SearchRule：ruleExplore 没写的字段回退到 ruleSearch。
        // 大量「只有搜索规则」的书源靠这条才能在发现页出书。
        var ruleExplore = source.ruleDictionary("ruleSearch")
        for (key, value) in source.ruleDictionary("ruleExplore") where !value.isEmpty {
            ruleExplore[key] = value
        }
        let bookListRule = ruleExplore["bookList"] ?? ""
        guard !bookListRule.isEmpty else {
            throw BookSourceServiceError.noExploreRule
        }

        guard let spec = prepareRequest(category.url, source: source, page: page) else {
            throw BookSourceServiceError.ruleFailed("分类地址为空")
        }
        let response = try await fetchPage(url: spec.url,
                                           method: spec.method,
                                           body: spec.body,
                                           charset: spec.charset,
                                           extraHeaders: spec.headers,
                                           source: source,
                                           referer: source.sourceURL)
        let books = try parseBooks(response: response, rule: ruleExplore, source: source)
        guard !books.isEmpty else { throw BookSourceServiceError.emptyResult }
        listCache[cacheKey] = (Date(), books)
        return books
    }

    // MARK: - 搜索

    /// 执行阅读 3.0 搜索规则。`searchUrl` 支持 `{{key}}` / `{{page}}` 与 `,{...}` 选项块。
    func search(keyword: String,
                source: BookSource,
                page: Int = 1) async throws -> [RemoteBook] {
        let raw = source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw BookSourceServiceError.noSearchRule }

        // searchUrl 允许写成 JS（返回地址或 `{url, method, body}`），天悦一类的书源就是这种写法。
        var searchTemplate = raw
        if LegadoExplore.isScript(raw) {
            let context = LegadoRuleContext(source: source, baseURL: URL(string: source.sourceURL),
                                            variables: ["key": keyword, "page": "\(page)"])
            var code = raw
            if code.hasPrefix("@js:") { code = String(code.dropFirst(4)) }
            if code.hasPrefix("<js>") {
                code = String(code.dropFirst(4))
                if let end = code.range(of: "</js>") { code = String(code[..<end.lowerBound]) }
            }
            let output = LegadoJavaScriptEngine.shared.evaluate(code, result: keyword, context: context).first ?? ""
            guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BookSourceServiceError.ruleFailed("searchUrl 脚本没有返回地址")
            }
            searchTemplate = output
        }

        var spec = LegadoRequestSpec.objectSpec(from: searchTemplate)
            ?? LegadoRequestSpec.parse(searchTemplate)
        spec = spec.expanded(keyword: keyword, page: page, source: source)
        guard let absolute = absoluteURL(spec.url, source: source) else {
            throw BookSourceServiceError.ruleFailed("搜索地址无法解析")
        }
        spec.url = absolute.absoluteString

        // 搜索规则可能整段写在 ruleSearch 里，也可能只写了分类规则；缺字段时回退到 ruleExplore。
        var ruleSearch = source.ruleDictionary("ruleSearch")
        for (key, value) in source.ruleDictionary("ruleExplore")
        where (ruleSearch[key] ?? "").isEmpty && !value.isEmpty {
            ruleSearch[key] = value
        }
        guard !(ruleSearch["bookList"] ?? "").isEmpty else {
            throw BookSourceServiceError.ruleFailed("书源没有配置 ruleSearch.bookList")
        }

        let response = try await fetchPage(url: spec.url,
                                           method: spec.method,
                                           body: spec.body,
                                           charset: spec.charset,
                                           extraHeaders: spec.headers,
                                           source: source,
                                           referer: source.sourceURL)
        let books = try parseBooks(response: response, rule: ruleSearch, source: source)
        guard !books.isEmpty else { throw BookSourceServiceError.emptyResult }
        return books
    }

    // MARK: - 详情与目录

    func detail(for book: RemoteBook, source: BookSource) async throws -> RemoteBookDetail {
        guard !book.bookURL.isEmpty, let spec = prepareRequest(book.bookURL,
                                                                source: source,
                                                                base: book.requestSpec) else {
            throw BookSourceServiceError.ruleFailed("书籍地址为空")
        }
        let response = try await fetchPage(url: spec.url,
                                           method: spec.method,
                                           body: spec.body,
                                           charset: spec.charset,
                                           extraHeaders: spec.headers,
                                           source: source,
                                           referer: source.sourceURL)
        let document = HTMLDocument.parse(response.text)
        let context = LegadoRuleContext(source: source, baseURL: response.finalURL,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL])
        let info = source.ruleDictionary("ruleBookInfo")
        let name = firstValue(info["name"], in: document, context: context, fallback: book.name)
        let author = firstValue(info["author"], in: document, context: context, fallback: book.author)
        let kind = firstValue(info["kind"], in: document, context: context, fallback: book.kind)
        let intro = firstValue(info["intro"], in: document, context: context, fallback: book.intro)
        var coverRaw = firstValue(info["coverUrl"], in: document, context: context, fallback: book.coverURL)
        if coverRaw.isEmpty {
            // 部分书源没有配封面规则，站点一般会提供 og:image，这里做一次通用兜底。
            coverRaw = LegadoRuleEngine.value("[property=\"og:image\"]@content", in: document, context: context)
        }
        let lastChapter = firstValue(info["lastChapter"], in: document, context: context,
                                     fallback: book.lastChapter)

        // 目录可能在本页，也可能在单独一页（ruleBookInfo.tocUrl 给出跳转地址）。
        var tocDocument = document
        var tocBase = response.finalURL
        if let tocRule = info["tocUrl"], !tocRule.isEmpty {
            let tocTarget = LegadoRuleEngine.value(tocRule, in: document, context: context)
            if let tocURL = resolveTOCURL(tocTarget, base: response.finalURL),
               let tocSpec = prepareRequest(tocURL.absoluteString, source: source) {
                do {
                    let tocResponse = try await fetchPage(url: tocSpec.url,
                                                          method: tocSpec.method,
                                                          body: tocSpec.body,
                                                          charset: tocSpec.charset,
                                                          extraHeaders: tocSpec.headers,
                                                          source: source,
                                                          referer: spec.url)
                    tocDocument = HTMLDocument.parse(tocResponse.text)
                    tocBase = tocResponse.finalURL
                } catch {
                    // 目录页失败时退回本页解析，避免整条详情链断掉。
                }
            } else if tocRule.hasPrefix("/") || tocRule.hasPrefix("http") || tocRule.contains("{{") {
                // 有些书源直接把 tocUrl 写成模板而不是规则。
                let expanded = LegadoTemplate.expand(tocRule, keyword: nil, page: 1, source: source)
                if let tocURL = URL(string: expanded, relativeTo: response.finalURL)?.absoluteString,
                   let absoluteURL = URL(string: tocURL) {
                    if let tocResponse = try? await fetchPage(url: absoluteURL.absoluteString,
                                                              source: source,
                                                              referer: spec.url) {
                        tocDocument = HTMLDocument.parse(tocResponse.text)
                        tocBase = tocResponse.finalURL
                    }
                }
            }
        }

        var chapters = try await parseChapters(document: tocDocument,
                                               base: tocBase,
                                               source: source,
                                               book: book)
        // 多页目录：`ruleToc.nextTocUrl` 可能给出单个地址、地址数组或对象数组，
        // 用队列逐页跟进，URL 去重防循环，总页数封顶避免失控抓取。
        let tocRule = source.ruleDictionary("ruleToc")
        if let nextRule = tocRule["nextTocUrl"], !nextRule.isEmpty {
            var queue = pageRequests(rule: nextRule,
                                     document: tocDocument,
                                     context: LegadoRuleContext(source: source, baseURL: tocBase,
                                                                book: ["name": book.name, "bookUrl": book.bookURL]),
                                     base: tocBase,
                                     source: source,
                                     limit: 20)
            var visited = Set([tocBase.absoluteString])
            var seenChapter = Set(chapters.map(\.url))
            var pages = 0
            while !queue.isEmpty && pages < 20 {
                let next = queue.removeFirst()
                guard visited.insert(next.url).inserted else { continue }
                pages += 1
                guard let response = try? await fetchPage(url: next.url,
                                                          method: next.method,
                                                          body: next.body,
                                                          charset: next.charset,
                                                          extraHeaders: next.headers,
                                                          source: source,
                                                          referer: book.bookURL) else { continue }
                let document = HTMLDocument.parse(response.text)
                let more = try await parseChapters(document: document,
                                                   base: response.finalURL,
                                                   source: source,
                                                   book: book)
                let fresh = more.filter { !seenChapter.contains($0.url) }
                fresh.forEach { seenChapter.insert($0.url) }
                chapters.append(contentsOf: fresh)
                let nextContext = LegadoRuleContext(source: source, baseURL: response.finalURL,
                                                    book: ["name": book.name, "bookUrl": book.bookURL])
                queue.append(contentsOf: pageRequests(rule: nextRule,
                                                      document: document,
                                                      context: nextContext,
                                                      base: response.finalURL,
                                                      source: source,
                                                      limit: 20 - pages))
            }
        }
        return RemoteBookDetail(name: name, author: author, kind: kind, intro: intro,
                                coverURL: resolve(coverRaw, base: response.finalURL),
                                lastChapter: lastChapter,
                                chapters: chapters)
    }

    func chapters(for book: RemoteBook, source: BookSource) async throws -> [RemoteChapter] {
        let detail = try await detail(for: book, source: source)
        return detail.chapters
    }

    private func parseChapters(document: HTMLDocument,
                               base: URL,
                               source: BookSource,
                               book: RemoteBook) async throws -> [RemoteChapter] {
        let rule = source.ruleDictionary("ruleToc")
        let listRule = rule["chapterList"] ?? ""
        guard !listRule.isEmpty else { return [] }
        let nameRule = rule["chapterName"] ?? "text"
        let urlRule = rule["chapterUrl"] ?? "href"
        let context = LegadoRuleContext(source: source, baseURL: base,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL])

        var nodes = document.selectMerged(listRule)
        // 目录用 JS 生成时，脚本可能返回 HTML 片段数组，也可能返回结构化对象数组。
        if nodes.isEmpty, let js = LegadoRuleEngine.jsBody(listRule) {
            let fragments = LegadoJavaScriptEngine.shared
                .evaluate(js, result: document.root.outerHTML, context: context)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            var objectChapters: [RemoteChapter] = []
            var sawObject = false
            for fragment in fragments {
                guard let data = fragment.data(using: .utf8) else { continue }
                // 单个对象，或整体是一个数组
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    sawObject = true
                    let name = jsonFieldValue(nameRule, item: object, context: context)
                    let href = jsonFieldValue(urlRule, item: object, context: context)
                    if !name.isEmpty {
                        objectChapters.append(RemoteChapter(name: name, url: resolve(href, base: base)))
                    }
                } else if let array = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                    sawObject = true
                    for element in array {
                        guard let dict = element as? [String: Any] else { continue }
                        let name = jsonFieldValue(nameRule, item: dict, context: context)
                        let href = jsonFieldValue(urlRule, item: dict, context: context)
                        if !name.isEmpty {
                            objectChapters.append(RemoteChapter(name: name, url: resolve(href, base: base)))
                        }
                    }
                }
            }
            if sawObject, !objectChapters.isEmpty { return objectChapters }
            nodes = fragments.map { HTMLDocument.parse($0).root }
        }
        guard !nodes.isEmpty else { return [] }

        var chapters: [RemoteChapter] = []
        for node in nodes {
            let name = LegadoRuleEngine.values(nameRule, in: [node], context: context).first ?? ""
            let href = LegadoRuleEngine.values(urlRule, in: [node], context: context).first ?? ""
            guard !name.isEmpty else { continue }
            chapters.append(RemoteChapter(name: name, url: resolve(href, base: base)))
        }
        return chapters
    }

    // MARK: - 正文

    /// 取一章正文。支持 `ruleContent.nextContentUrl` 的翻页拼接。
    func content(for chapter: RemoteChapter,
                 book: RemoteBook,
                 source: BookSource) async throws -> RemoteChapterContent {
        let rule = source.ruleDictionary("ruleContent")
        let contentRule = rule["content"] ?? ""
        guard !contentRule.isEmpty else { throw BookSourceServiceError.noContentRule }
        guard !chapter.url.isEmpty, let spec = prepareRequest(chapter.url, source: source) else {
            throw BookSourceServiceError.ruleFailed("章节地址为空")
        }

        let response = try await fetchPage(url: spec.url,
                                           method: spec.method,
                                           body: spec.body,
                                           charset: spec.charset,
                                           extraHeaders: spec.headers,
                                           source: source,
                                           referer: book.bookURL.isEmpty ? source.sourceURL : book.bookURL)
        let document = HTMLDocument.parse(response.text)
        let context = LegadoRuleContext(source: source, baseURL: response.finalURL,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL],
                                        chapter: ["title": chapter.name, "url": chapter.url])

        var text = extractContentText(contentRule, document: document, context: context)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookSourceServiceError.emptyResult
        }

        // 正文分页：nextContentUrl 可能是单页地址、地址数组或对象数组，逐页拼接（最多 8 页）。
        if let nextRule = rule["nextContentUrl"], !nextRule.isEmpty {
            var document = document
            var baseURL = response.finalURL
            var queue = pageRequests(rule: nextRule, document: document, context: context,
                                     base: baseURL, source: source, limit: 8)
            var visited = Set([spec.url])
            var pages = 0
            while !queue.isEmpty && pages < 8 {
                let next = queue.removeFirst()
                guard visited.insert(next.url).inserted else { continue }
                pages += 1
                guard let nextResponse = try? await fetchPage(url: next.url,
                                                              method: next.method,
                                                              body: next.body,
                                                              charset: next.charset,
                                                              extraHeaders: next.headers,
                                                              source: source,
                                                              referer: spec.url) else { continue }
                let nextDocument = HTMLDocument.parse(nextResponse.text)
                let extra = extractContentText(contentRule, document: nextDocument, context: context)
                if extra.isEmpty { continue }
                text += "\n" + extra
                document = nextDocument
                baseURL = nextResponse.finalURL
                queue.append(contentsOf: pageRequests(rule: nextRule,
                                                      document: nextDocument,
                                                      context: context,
                                                      base: baseURL,
                                                      source: source,
                                                      limit: 8 - pages))
            }
        }

        var title = chapter.name
        if let titleRule = rule["title"], !titleRule.isEmpty {
            let value = LegadoRuleEngine.value(titleRule, in: document, context: context)
            if !value.isEmpty { title = value }
        }
        return RemoteChapterContent(title: title, text: normalizeContent(text))
    }

    /// 把分页规则解析成一组请求：
    /// - 普通选择器 / `@js:` 返回单个地址
    /// - JS 返回数组（`["u1","u2"]`）或对象数组（`[{url, method, body}]`）
    /// - 空值表示没有下一页
    private func pageRequests(rule: String,
                              document: HTMLDocument,
                              context: LegadoRuleContext,
                              base: URL,
                              source: BookSource,
                              limit: Int) -> [LegadoRequestSpec] {
        guard limit > 0 else { return [] }
        var output: [LegadoRequestSpec] = []
        var seen = Set<String>()

        for raw in LegadoRuleEngine.values(rule, in: document, context: context) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var candidates: [LegadoRequestSpec] = []
            if trimmed.hasPrefix("[") {
                candidates = LegadoRequestSpec.specs(fromJSONArray: trimmed)
            } else if let spec = LegadoRequestSpec.objectSpec(from: trimmed) {
                candidates = [spec]
            } else {
                candidates = [LegadoRequestSpec(url: trimmed)]
            }
            for var spec in candidates {
                guard let resolved = prepareRequest(spec.url, source: source, base: spec),
                      let absolute = URL(string: resolved.url, relativeTo: base)?.absoluteString else { continue }
                guard seen.insert(absolute).inserted else { continue }
                spec.url = absolute
                output.append(spec)
                if output.count >= limit { return output }
            }
        }
        return output
    }

    private func extractContentText(_ rule: String,
                                    document: HTMLDocument,
                                    context: LegadoRuleContext) -> String {
        let raw = LegadoRuleEngine.value(rule, in: document, context: context)
        guard !raw.isEmpty else { return "" }
        // 规则返回 HTML（`@html` / `@all`）时按块级标签转换段落，纯文本直接归一化。
        if raw.contains("<") && raw.contains(">") {
            return HTMLDocument.parse(raw).root.plainTextValue
        }
        return raw
    }

    private func normalizeContent(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{3000}", with: "  ")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // MARK: - 通用：列表解析

    /// 列表解析主流程：一次处理 HTML 选择器 / JSONPath / JS 三类 `bookList`。
    private func parseBooks(response: BookSourceResponse,
                            rule: [String: String],
                            source: BookSource) throws -> [RemoteBook] {
        let bookListRule = (rule["bookList"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bookListRule.isEmpty else { throw BookSourceServiceError.noExploreRule }

        let context = LegadoRuleContext(source: source, baseURL: response.finalURL)
        let trimmedText = response.text.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1) JSON 列表：`$.data.list[*]`
        if bookListRule.hasPrefix("$"),
           let data = trimmedText.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            let items = LegadoJSONPath.values(bookListRule, in: json)
            let books = items.compactMap { item -> RemoteBook? in
                makeBook(fromJSON: item, rule: rule, context: context, source: source,
                         base: response.finalURL)
            }
            if !books.isEmpty { return books }
        }

        // 2) JS 列表：`@js:` 返回 HTML 片段数组或对象数组
        if let js = LegadoRuleEngine.jsBody(bookListRule) {
            let html = LegadoJavaScriptEngine.shared
                .evaluate(js, result: response.text, context: context)
            let fragments = html.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if fragments.isEmpty { return [] }
            // 片段本身是 JSON 对象/数组时按 JSON 处理
            if let first = fragments.first, first.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
                return fragments.compactMap { fragment -> RemoteBook? in
                    guard let data = fragment.data(using: .utf8),
                          let item = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                        return nil
                    }
                    return makeBook(fromJSON: item, rule: rule, context: context,
                                    source: source, base: response.finalURL)
                }
            }
            // 否则当作 HTML 片段列表
            var books: [RemoteBook] = []
            for fragment in fragments {
                let node = HTMLDocument.parse(fragment).root
                if let book = makeBook(fromNode: node, rule: rule, context: context,
                                       source: source, base: response.finalURL) {
                    books.append(book)
                }
            }
            return books
        }

        // 3) HTML 选择器
        let document = HTMLDocument.parse(response.text)
        let nodes = document.selectMerged(bookListRule)
        guard !nodes.isEmpty else { throw BookSourceServiceError.emptyResult }
        return nodes.compactMap { node in
            makeBook(fromNode: node, rule: rule, context: context,
                     source: source, base: response.finalURL)
        }
    }

    private func makeBook(fromNode node: HTMLNode,
                          rule: [String: String],
                          context: LegadoRuleContext,
                          source: BookSource,
                          base: URL) -> RemoteBook? {
        func value(_ key: String) -> String {
            guard let ruleText = rule[key], !ruleText.isEmpty else { return "" }
            return LegadoRuleEngine.values(ruleText, in: [node], context: context).first ?? ""
        }
        let name = value("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let coverRaw = value("coverUrl")
        let bookRaw = value("bookUrl")
        let spec = LegadoRequestSpec.objectSpec(from: bookRaw)
        return RemoteBook(sourceID: source.id,
                          name: name,
                          author: value("author"),
                          kind: value("kind"),
                          intro: value("intro"),
                          coverURL: resolve(coverRaw, base: base),
                          bookURL: resolve(spec?.url ?? bookRaw, base: base),
                          lastChapter: value("lastChapter"),
                          requestSpec: spec)
    }

    private func makeBook(fromJSON item: Any,
                          rule: [String: String],
                          context: LegadoRuleContext,
                          source: BookSource,
                          base: URL) -> RemoteBook? {
        func value(_ key: String) -> String {
            guard let ruleText = rule[key], !ruleText.isEmpty else { return "" }
            return jsonFieldValue(ruleText, item: item, context: context)
        }
        let name = value("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let bookRaw = value("bookUrl")
        let spec = LegadoRequestSpec.objectSpec(from: bookRaw)
        return RemoteBook(sourceID: source.id,
                          name: name,
                          author: value("author"),
                          kind: value("kind"),
                          intro: value("intro"),
                          coverURL: resolve(value("coverUrl"), base: base),
                          bookURL: resolve(spec?.url ?? bookRaw, base: base),
                          lastChapter: value("lastChapter"),
                          requestSpec: spec)
    }

    /// JSON 书籍对象上的字段求值：兼容 `$.name`、`name` 与 `@js:` 三种写法。
    private func jsonFieldValue(_ rule: String, item: Any, context: LegadoRuleContext) -> String {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if let expanded = LegadoRuleEngine.expandTemplates(trimmed, item: item, document: nil, context: context) {
            // 模板展开后已经是具体地址（bookUrl 常见写法）就直接返回，
            // 不能再当成 JSONPath 重新求值一次，否则会得到空串。
            let concrete = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
            if concrete.contains("://") || concrete.hasPrefix("/") {
                return concrete
            }
            trimmed = expanded
        }
        let (body, regex, replacement) = LegadoRuleEngine.splitRegex(trimmed)
        var result = ""

        if let js = LegadoRuleEngine.jsBody(body) {
            let input = LegadoJSONPath.stringify(item) ?? ""
            result = LegadoJavaScriptEngine.shared.evaluate(js, result: input, context: context).first ?? ""
        } else if body.hasPrefix("$") {
            result = LegadoJSONPath.stringValues(body, in: item).first ?? ""
        } else if let dict = item as? [String: Any], let raw = dict[body] {
            result = LegadoJSONPath.stringify(raw) ?? ""
        } else if let dict = item as? [String: Any], let raw = dict[body.components(separatedBy: ".").first ?? body] {
            result = LegadoJSONPath.stringify(raw) ?? ""
        } else {
            result = LegadoJSONPath.stringValues("$." + body, in: item).first ?? ""
        }

        if let regex, !regex.isEmpty {
            result = LegadoRuleEngine.applyRegex(result, pattern: regex, replacement: replacement)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 通用：网络

    private func fetchPage(url: String,
                           method: String = "GET",
                           body: String? = nil,
                           charset: String? = nil,
                           extraHeaders: [String: String] = [:],
                           source: BookSource,
                           referer: String?) async throws -> BookSourceResponse {
        var headers = resolvedHeaders(for: source)
        extraHeaders.forEach { headers[$0.key] = $0.value }
        return try await BookSourceNetwork.shared.fetch(urlString: url,
                                                        method: method,
                                                        body: body,
                                                        headers: headers,
                                                        charset: charset ?? source.string("charset"),
                                                        referer: referer)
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
        if let url = BookSourceNetwork.makeURL(path) { return url }
        guard let base = URL(string: source.sourceURL) else { return nil }
        return URL(string: path, relativeTo: base)
    }

    private func resolveTOCURL(_ value: String, base: URL) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        guard trimmed.contains("/") || trimmed.contains(".htm") || trimmed.contains(".php") else {
            return nil
        }
        return URL(string: trimmed, relativeTo: base)
    }

    func resolve(_ path: String, base: URL?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        guard let base else { return trimmed }
        return URL(string: trimmed, relativeTo: base)?.absoluteString ?? trimmed
    }

    /// 解析书源请求头。`header` 既可以是 JSON，也可以是返回 JSON 字符串的 JS（阅读 3.0 允许）。
    func resolvedHeaders(for source: BookSource) -> [String: String] {
        let raw = source.header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [:] }
        if LegadoExplore.isScript(raw) {
            var code = raw
            if code.hasPrefix("@js:") { code = String(code.dropFirst(4)) }
            if code.hasPrefix("<js>") {
                code = String(code.dropFirst(4))
                if let end = code.range(of: "</js>") { code = String(code[..<end.lowerBound]) }
            }
            let context = LegadoRuleContext(source: source, baseURL: URL(string: source.sourceURL))
            let text = LegadoJavaScriptEngine.shared.evaluate(code, result: "", context: context).first ?? ""
            return parseHeaders(text)
        }
        return parseHeaders(raw)
    }

    /// 把书源里的地址变成一次真实请求：展开模板 → 展开分页 → 解析 `,{...}` 选项 → 补全相对地址。
    /// 分类、详情、目录、正文都走这里，保证 POST 接口类书源不会被当成 GET 页面。
    private func prepareRequest(_ raw: String,
                                source: BookSource,
                                page: Int = 1,
                                keyword: String? = nil,
                                base: LegadoRequestSpec? = nil) -> LegadoRequestSpec? {
        let context = LegadoRuleContext(source: source, baseURL: URL(string: source.sourceURL))
        var expanded = LegadoRuleEngine.expandTemplates(raw, item: nil, document: nil, context: context) ?? raw
        // 先处理 `<首页后缀,后续页后缀>` 这种分页写法，再交给 URL 选项解析。
        expanded = expandPage(expanded, page: page, source: source)
        var spec = base ?? LegadoRequestSpec.parse(expanded)
        if let base {
            // 对象形式已带 method/body，只用水合后的地址覆盖 url，避免把 body 丢掉。
            spec.url = expanded
            spec.headers = base.headers
        }
        spec = spec.expanded(keyword: keyword, page: page, source: source)
        guard let url = absoluteURL(spec.url, source: source) else { return nil }
        spec.url = url.absoluteString
        return spec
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
}

extension BookSource {
    static var placeholder: BookSource {
        BookSource(id: UUID(), name: "", group: "", sourceURL: "", type: 0,
                   enabled: false, enabledExplore: false, exploreURL: "", searchURL: "",
                   header: "", comment: "", weight: 0, lastUpdateTime: 0,
                   importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
    }
}

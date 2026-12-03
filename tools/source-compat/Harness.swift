import Foundation
import ImageIO
import CoreGraphics

struct StageResult: Codable {
    let key: String
    let title: String
    var status: String   // pass / fail / skip
    var detail: String
    var count: Int
    var ms: Int
}

struct SourceReport: Codable {
    let name: String
    let url: String
    let exploreKind: String
    let jsLibBytes: Int
    var stages: [StageResult]
}

@main
struct Harness {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            print("usage: harness <BookSources.json> [output.json]")
            exit(1)
        }
        let path = args[1]
        let outputPath = args.count >= 3 ? args[2] : "/tmp/compat-out.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            print("cannot read \(path)")
            exit(1)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let sources = try? decoder.decode([BookSource].self, from: data) else {
            print("cannot decode sources")
            exit(1)
        }
        print("loaded \(sources.count) sources")

        var reports: [SourceReport] = []
        var index = 0
        for source in sources {
            index += 1
            print("[\(index)/\(sources.count)] \(source.name)")
            let report = await diagnose(source)
            reports.append(report)
            let line = report.stages.map { "\($0.key)=\($0.status)" }.joined(separator: " ")
            print("    " + line)
            if let encoded = try? JSONEncoder().encode(reports) {
                try? encoded.write(to: URL(fileURLWithPath: outputPath))
            }
        }
        print("done → \(outputPath)")
    }

    // MARK: - 单源检测

    static func diagnose(_ source: BookSource) async -> SourceReport {
        var stages: [StageResult] = []

        let raw = source.jsonObject
        let groups = ["ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent"]
            .filter { (raw[$0] as? [String: Any])?.isEmpty == false }
        let jsLib = source.string("jsLib").utf8.count
        stages.append(StageResult(key: "json", title: "JSON 解析",
                                  status: raw.isEmpty ? "fail" : (groups.isEmpty ? "fail" : "pass"),
                                  detail: "规则组 \(groups.count)/5" + (jsLib > 0 ? " · jsLib \(jsLib)B" : ""),
                                  count: groups.count, ms: 0))

        let exploreRaw = source.exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let exploreKind: String
        if LegadoExplore.isScript(exploreRaw) { exploreKind = "JS 脚本" }
        else if exploreRaw.hasPrefix("[") || exploreRaw.hasPrefix("{") { exploreKind = "JSON 数组" }
        else if exploreRaw.isEmpty { exploreKind = "无" }
        else { exploreKind = "行文本" }

        var categories: [BookSourceCategory] = []
        if exploreRaw.isEmpty {
            stages.append(StageResult(key: "categories", title: "分类获取", status: "skip",
                                      detail: "未配置 exploreUrl", count: 0, ms: 0))
        } else {
            let outcome = await timed { await BookSourceService.shared.categoriesAsync(for: source) }
            categories = outcome.value ?? []
            stages.append(result("categories", "分类获取", !categories.isEmpty,
                                 categories.isEmpty ? "解析到 0 个分类（\(exploreKind)）"
                                    : "\(categories.count) 个分类，首个：\(categories.first!.name)",
                                 categories.count, outcome))
        }

        var books: [RemoteBook] = []
        if let category = categories.first {
            let outcome = await timed {
                try await BookSourceService.shared.books(in: category, source: source, page: 1, forceRefresh: true)
            }
            books = outcome.value ?? []
            stages.append(result("books", "书籍列表", !books.isEmpty,
                                 books.isEmpty ? (outcome.error ?? "0 本")
                                    : "\(books.count) 本，首本：\(books.first!.name)",
                                 books.count, outcome))
        } else {
            stages.append(StageResult(key: "books", title: "书籍列表", status: "skip",
                                      detail: "没有可用分类", count: 0, ms: 0))
        }

        if let book = books.first {
            var coverURL = book.coverURL
            if coverURL.isEmpty {
                // 列表没有封面规则时，用详情页的 og:image 兜底再测一次。
                if let detail = try? await BookSourceService.shared.detail(for: book, source: source) {
                    coverURL = detail.coverURL
                }
            }
            if coverURL.isEmpty {
                stages.append(StageResult(key: "cover", title: "封面加载", status: "fail",
                                          detail: "列表与详情均未返回封面地址", count: 0, ms: 0))
            } else {
                let url = coverURL
                let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
                let outcome = await timed { try await checkCover(url, source: source, referer: referer) }
                stages.append(result("cover", "封面加载", (outcome.value ?? 0) > 0,
                                     (outcome.value ?? 0) > 0
                                        ? "\(url.prefix(70)) · \(String(format: "%.0f", Double(outcome.value ?? 0) / 1024))KB"
                                        : (outcome.error ?? "图片解码失败"),
                                     outcome.value ?? 0, outcome))
            }
        } else {
            stages.append(StageResult(key: "cover", title: "封面加载", status: "skip",
                                      detail: "没有书籍可测", count: 0, ms: 0))
        }

        if source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stages.append(StageResult(key: "search", title: "搜索", status: "skip",
                                      detail: "未配置 searchUrl", count: 0, ms: 0))
        } else {
            let rawQuery = books.first?.name ?? "小说"
            var query = rawQuery
            if let range = query.range(of: "\\s*[（(\\[【][^）)\\]】]*[）)\\]】]\\s*$", options: .regularExpression) {
                query = String(query[..<range.lowerBound])
            }
            query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if query.count > 12 { query = String(query.prefix(12)) }
            let outcome = await timed { try await BookSourceService.shared.search(keyword: query, source: source) }
            let hits = outcome.value ?? []
            stages.append(result("search", "搜索", !hits.isEmpty,
                                 hits.isEmpty ? (outcome.error ?? "0 条结果")
                                    : "「\(query)」→ \(hits.count) 条，首条：\(hits.first!.name)",
                                 hits.count, outcome))
        }

        if let book = books.first {
            let outcome = await timed { try await BookSourceService.shared.detail(for: book, source: source) }
            let detail = outcome.value
            stages.append(result("detail", "详情", detail != nil,
                                 detail.map { "书名 \($0.name) · 作者 \($0.author.isEmpty ? "空" : $0.author) · 简介 \($0.intro.count) 字" }
                                    ?? (outcome.error ?? "详情为空"),
                                 detail?.intro.count ?? 0, outcome))

            let chapters = detail?.chapters ?? []
            stages.append(result("toc", "目录", !chapters.isEmpty,
                                 chapters.isEmpty ? "目录 0 章"
                                    : "\(chapters.count) 章，首章：\(chapters.first!.name)",
                                 chapters.count, outcome))

            if let chapter = chapters.first {
                let contentOutcome = await timed {
                    try await BookSourceService.shared.content(for: chapter, book: book, source: source)
                }
                let text = contentOutcome.value?.text ?? ""
                stages.append(result("content", "正文", text.count >= 80,
                                     text.isEmpty ? (contentOutcome.error ?? "正文为空")
                                        : "\(text.count) 字，开头：\(text.prefix(30))…",
                                     text.count, contentOutcome))
            } else {
                stages.append(StageResult(key: "content", title: "正文", status: "skip",
                                          detail: "没有章节可测", count: 0, ms: 0))
            }
        } else {
            for key in ["detail", "toc", "content"] {
                stages.append(StageResult(key: key, title: key, status: "skip",
                                          detail: "没有书籍可测", count: 0, ms: 0))
            }
        }

        let order = ["json", "categories", "books", "cover", "search", "detail", "toc", "content"]
        let ordered = order.compactMap { key in stages.first { $0.key == key } }
        return SourceReport(name: source.name, url: source.sourceURL,
                            exploreKind: exploreKind, jsLibBytes: jsLib, stages: ordered)
    }

    // MARK: - 工具

    struct Outcome<T> {
        var value: T?
        var error: String?
        var ms: Int
    }

    static func timed<T>(_ operation: @escaping () async throws -> T) async -> Outcome<T> {
        let start = Date()
        do {
            let value = try await withTimeout(20, operation)
            return Outcome(value: value, error: nil, ms: Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            return Outcome(value: nil,
                           error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                           ms: Int(Date().timeIntervalSince(start) * 1000))
        }
    }

    static func result<T>(_ key: String, _ title: String, _ ok: Bool,
                          _ detail: String, _ count: Int, _ outcome: Outcome<T>) -> StageResult {
        StageResult(key: key, title: title, status: ok ? "pass" : "fail",
                    detail: detail, count: count, ms: outcome.ms)
    }

    static func withTimeout<T>(_ seconds: TimeInterval,
                               _ operation: @escaping () async throws -> T) async throws -> T {
        let box = Box()
        return try await withCheckedThrowingContinuation { continuation in
            Task {
                do {
                    let value = try await operation()
                    if box.claim() { continuation.resume(returning: value) }
                } catch {
                    if box.claim() {
                        continuation.resume(throwing: BookSourceServiceError.ruleFailed(
                            (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
                    }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if box.claim() {
                    continuation.resume(throwing: BookSourceServiceError.ruleFailed("超时 \(Int(seconds))s"))
                }
            }
        }
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if used { return false }
            used = true
            return true
        }
    }

    static func checkCover(_ urlString: String, source: BookSource, referer: String) async throws -> Int {
        var headers = BookSourceService.shared.resolvedHeaders(for: source)
        if headers.keys.first(where: { $0.lowercased() == "referer" }) == nil {
            headers["Referer"] = referer
        }
        let response = try await BookSourceNetwork.shared.fetch(urlString: urlString,
                                                                headers: headers,
                                                                referer: referer)
        guard let imageSource = CGImageSourceCreateWithData(response.data as CFData, nil),
              CGImageSourceCreateImageAtIndex(imageSource, 0, nil) != nil else {
            throw BookSourceServiceError.ruleFailed("返回内容不是图片（\(response.data.count)B）")
        }
        return response.data.count
    }
}

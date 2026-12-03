import Foundation

/// 规则求值上下文。
struct LegadoRuleContext {
    var source: BookSource
    var baseURL: URL?
    var variables: [String: String] = [:]
    /// 当前分析的书籍（详情/目录/正文规则里可用 key、bookUrl 等）
    var book: [String: String] = [:]
    var page: Int = 1
}

/// 阅读 3.0 默认规则引擎。
///
/// 支持：
/// - 选择器：`class.x@tag.a@href`、`.x`、`#x`、`tag.div.0@text`、`@textNodes`、`@all`
/// - 正则：`选择器##正则##替换`
/// - 多规则：`规则1||规则2`
/// - 合并：`规则1&&规则2`
/// - JSON：`$.data.list[*].name`
/// - JS：`@js:...` / `<js>...</js>`
enum LegadoRuleEngine {

    static func value(_ rule: String,
                      in document: HTMLDocument,
                      context: LegadoRuleContext,
                      text: String? = nil) -> String {
        values(rule, in: document, context: context, text: text).first ?? ""
    }

    static func values(_ rule: String,
                       in document: HTMLDocument,
                       context: LegadoRuleContext,
                       text: String? = nil) -> [String] {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let js = jsBody(trimmed) {
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              document: document,
                                                              text: text,
                                                              context: context)
        }
        // 规则链末尾的 `@js:`（例如 `img@src@js:getCover(result)`）：
        // 先取前面的结果，再把它作为 result 交给 JS。
        if let jsRange = trimmed.range(of: "@js:") {
            let prefix = String(trimmed[..<jsRange.lowerBound])
            let js = String(trimmed[jsRange.upperBound...])
            let base = prefix.isEmpty ? [] : values(prefix, in: document, context: context, text: text)
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              document: nil,
                                                              text: base.joined(separator: "\n"),
                                                              context: context)
        }
        // 多规则：|| 依次兜底
        if trimmed.contains("||") {
            for part in trimmed.components(separatedBy: "||") {
                let result = values(part, in: document, context: context, text: text)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !result.isEmpty { return result }
            }
            return []
        }
        if trimmed.contains("&&") {
            var merged: [String] = []
            for part in trimmed.components(separatedBy: "&&") {
                merged.append(contentsOf: values(part, in: document, context: context, text: text))
            }
            return merged.filter { !$0.isEmpty }
        }

        let (selector, regex, replacement) = splitRegex(trimmed)

        var result: [String]
        if selector.hasPrefix("$") {
            result = jsonPathValues(selector, text: text ?? document.root.textContent)
        } else {
            let nodes = document.select(selector)
            result = nodes.map { $0.textContent }
            // 选择器直接以 @ 结尾的终止符（例如单独一条 "text"）已由 select 处理。
            if result.isEmpty, let text, !text.isEmpty {
                // 部分规则直接作用在纯文本上（例如 chapterName = "text"）。
                result = [text]
            }
        }

        if let regex {
            result = result.map { applyRegex($0, pattern: regex, replacement: replacement) }
        }
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 在指定节点集合上求值（目录项、书籍列表项内部字段）。
    static func values(_ rule: String,
                       in nodes: [HTMLNode],
                       context: LegadoRuleContext) -> [String] {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let js = jsBody(trimmed) {
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              nodes: nodes,
                                                              text: nil,
                                                              context: context)
        }
        if let jsRange = trimmed.range(of: "@js:") {
            let prefix = String(trimmed[..<jsRange.lowerBound])
            let js = String(trimmed[jsRange.upperBound...])
            let base = prefix.isEmpty ? [] : values(prefix, in: nodes, context: context)
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              document: nil,
                                                              text: base.joined(separator: "\n"),
                                                              context: context)
        }
        if trimmed.contains("||") {
            for part in trimmed.components(separatedBy: "||") {
                let result = values(part, in: nodes, context: context)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !result.isEmpty { return result }
            }
            return []
        }
        let (selector, regex, replacement) = splitRegex(trimmed)
        let steps = selector.split(separator: "@", omittingEmptySubsequences: false).map(String.init)

        var result: [String] = []
        var firstStepIsExtractor = false
        if let first = steps.first,
           let extractor = HTMLDocument.extractor(for: first.trimmingCharacters(in: .whitespaces)) {
            firstStepIsExtractor = true
            let extracted = extractor(nodes)
            result = extracted.map { $0.textContent }
        }
        if !firstStepIsExtractor {
            var current = nodes
            var output: [String] = []
            for (index, step) in steps.enumerated() {
                let s = step.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.isEmpty { continue }
                if index > 0, let extractor = HTMLDocument.extractor(for: s) {
                    output = extractor(current).map { $0.textContent }
                    break
                }
                current = HTMLDocument.descendantsMatching(s, in: current)
            }
            result = output.isEmpty ? current.map { $0.textContent } : output
        }
        if let regex {
            result = result.map { applyRegex($0, pattern: regex, replacement: replacement) }
        }
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - 解析辅助

    static func jsBody(_ rule: String) -> String? {
        if rule.hasPrefix("@js:") { return String(rule.dropFirst(4)) }
        if rule.hasPrefix("@JS:") { return String(rule.dropFirst(4)) }
        if rule.hasPrefix("<js>") {
            var body = String(rule.dropFirst(4))
            if let range = body.range(of: "</js>") { body = String(body[..<range.lowerBound]) }
            return body
        }
        return nil
    }

    static func splitRegex(_ rule: String) -> (String, String?, String?) {
        let parts = rule.components(separatedBy: "##")
        if parts.count >= 2 {
            let selector = parts[0]
            let pattern = parts[1]
            let replacement = parts.count >= 3 ? parts[2] : ""
            return (selector, pattern.isEmpty ? nil : pattern, replacement)
        }
        return (rule, nil, nil)
    }

    static func applyRegex(_ text: String, pattern: String, replacement: String?) -> String {
        guard !pattern.isEmpty else { return text }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return text
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        if let replacement, !replacement.isEmpty {
            return regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
        }
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    /// 极简 JSONPath：`$.a.b[0].c`、`$.a[*].b`。
    static func jsonPathValues(_ path: String, text: String) -> [String] {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return []
        }
        var current: [Any] = [root]
        var body = path
        if body.hasPrefix("$") { body.removeFirst() }
        if body.hasPrefix(".") { body.removeFirst() }

        // 拆分为 a / [0] / [*] 片段
        var tokens: [String] = []
        var buffer = ""
        for ch in body {
            if ch == "." {
                if !buffer.isEmpty { tokens.append(buffer); buffer = "" }
            } else if ch == "[" {
                if !buffer.isEmpty { tokens.append(buffer); buffer = "" }
                buffer.append(ch)
            } else if ch == "]" {
                buffer.append(ch)
                tokens.append(buffer); buffer = ""
            } else {
                buffer.append(ch)
            }
        }
        if !buffer.isEmpty { tokens.append(buffer) }

        for token in tokens {
            if token.hasPrefix("[") {
                let inner = token.dropFirst().dropLast()
                if inner == "*" {
                    var next: [Any] = []
                    for item in current {
                        if let array = item as? [Any] { next.append(contentsOf: array) }
                        else if let dict = item as? [String: Any] { next.append(contentsOf: dict.values) }
                    }
                    current = next
                } else if let index = Int(inner) {
                    current = current.compactMap { item in
                        guard let array = item as? [Any], index < array.count else { return nil }
                        return array[index]
                    }
                }
            } else {
                current = current.compactMap { ($0 as? [String: Any])?[token] }
            }
        }
        return current.map { value in
            if let s = value as? String { return s }
            if let n = value as? NSNumber { return n.stringValue }
            if let dict = value as? [String: Any] {
                return (try? JSONSerialization.data(withJSONObject: dict)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            }
            return String(describing: value)
        }
    }
}

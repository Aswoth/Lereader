import Foundation

/// 把 EPUB 的 `dc:description` 转成可以安全显示的纯文本。
///
/// 这类字段常见两种形态：
/// 1. 转义后的 HTML 片段（`&lt;p&gt;…&lt;/p&gt;`），XML 解析后得到 `<p>…</p>`；
/// 2. CDATA 或直接嵌套的原始 HTML。
///
/// 这里只处理「一段简介」，不接触整份 OPF 文档，也不做整篇 XML 的正则替换。
/// 所有模式都是线性匹配，不会产生回溯爆炸。
enum HTMLTextExtractor {
    static func plainText(from html: String) -> String {
        guard !html.isEmpty else { return "" }
        var text = html

        text = replace(#"(?is)<!--.*?-->"#, in: text, with: "")
        text = replace(#"(?is)<(script|style)\b[^>]*>.*?</\1\s*>"#, in: text, with: "")

        // 先还原实体：EPUB 的简介常是「转义后的 HTML」，
        // 不先解码就取不到标签，最后会把 `<p>` 直接显示给用户。
        text = decodeEntities(in: text)

        text = replace(#"(?i)<br\s*/?>"#, in: text, with: "\n")
        // 块级标签收尾换行，段落之间保留一行空行。
        text = replace(#"(?i)</(p|div|section|article|h[1-6]|li|blockquote|tr|dd|dt)\s*>"#,
                       in: text, with: "\n\n")
        text = replace(#"(?i)<(p|div|section|article|h[1-6]|li|blockquote|tr|dd|dt)\b[^>]*>"#,
                       in: text, with: "")
        // 剩余标签（含自闭合）一律去掉。
        text = replace(#"(?s)<[^>]+>"#, in: text, with: "")

        // 二次转义（`&amp;lt;p&amp;gt;`）再解一次，避免残留实体。
        text = decodeEntities(in: text)
        return normalize(text)
    }

    /// 判断清洗后是否还有可读内容（全空白视为没有简介）。
    static func isEmpty(_ html: String) -> Bool {
        plainText(from: html).isEmpty
    }

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static let namedEntities: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "mdash": "—", "ndash": "–", "hellip": "…", "middot": "·", "times": "×",
        "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’", "laquo": "«", "raquo": "»",
        "emsp": " ", "ensp": " ", "thinsp": " ", "copy": "©", "reg": "®", "deg": "°"
    ]

    /// 解码 HTML 实体：先处理常见命名实体，再处理 `&#xxx;` / `&#xHHHH;`。
    static func decodeEntities(in text: String) -> String {
        guard text.contains("&") else { return text }
        var result = text
        for (name, value) in namedEntities {
            result = result.replacingOccurrences(of: "&\(name);", with: value, options: .caseInsensitive)
        }
        guard result.contains("&#") else { return result }
        return decodeNumericEntities(in: result)
    }

    private static func decodeNumericEntities(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);") else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let isHex = ns.substring(with: match.range(at: 1)).lowercased() == "x"
            let digits = ns.substring(with: match.range(at: 2))
            if let value = UInt32(digits, radix: isHex ? 16 : 10),
               let scalar = Unicode.Scalar(value) {
                result.append(Character(scalar))
            }
            cursor = NSMaxRange(match.range)
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }

    /// 折叠空白：行内多空格并一个，连续空行最多保留一行。
    private static func normalize(_ text: String) -> String {
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines: [String] = []
        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            let collapsed = line.replacingOccurrences(of: "[\\t ]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if collapsed.isEmpty {
                if lines.last?.isEmpty == false { lines.append("") }
            } else {
                lines.append(collapsed)
            }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}

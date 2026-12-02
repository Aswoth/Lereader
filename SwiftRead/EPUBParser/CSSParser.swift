import Foundation

/// 极简 CSS 支持：只解析与阅读排版相关的属性，其余安全降级。
struct CSSStyle: Equatable {
    var alignment: ParagraphAlignment?
    var indentEm: Double?
    var marginBeforeEm: Double?
    var marginAfterEm: Double?
    var fontSizeScale: Double?
    var bold: Bool?
    var italic: Bool?
    var hidden: Bool = false
    /// 元素宽度占父容器的比例（仅解析百分比写法）。
    var widthPercent: Double?

    static let empty = CSSStyle()

    mutating func merge(_ other: CSSStyle) {
        if let value = other.alignment { alignment = value }
        if let value = other.indentEm { indentEm = value }
        if let value = other.marginBeforeEm { marginBeforeEm = value }
        if let value = other.marginAfterEm { marginAfterEm = value }
        if let value = other.fontSizeScale { fontSizeScale = value }
        if let value = other.bold { bold = value }
        if let value = other.italic { italic = value }
        if let value = other.widthPercent { widthPercent = value }
        if other.hidden { hidden = true }
    }

    static func parse(declarations: String) -> CSSStyle {
        var style = CSSStyle()
        for declaration in declarations.split(separator: ";") {
            let parts = declaration.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let property = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch property {
            case "text-align":
                switch value {
                case "center": style.alignment = .center
                case "right", "end": style.alignment = .trailing
                case "justify": style.alignment = .justified
                case "left", "start": style.alignment = .leading
                default: break
                }
            case "text-indent":
                if let em = Self.emValue(value) { style.indentEm = em }
            case "width":
                if let percent = Self.percentValue(value) { style.widthPercent = percent }
            case "margin-top", "margin-block-start":
                if let em = Self.emValue(value) { style.marginBeforeEm = em }
            case "margin-bottom", "margin-block-end":
                if let em = Self.emValue(value) { style.marginAfterEm = em }
            case "font-size":
                if let scale = Self.fontScale(value) { style.fontSizeScale = scale }
            case "font-weight":
                let numeric = Int(value) ?? 0
                style.bold = (value == "bold" || value == "bolder" || numeric >= 600)
            case "font-style":
                style.italic = value.contains("italic") || value.contains("oblique")
            case "display":
                if value.contains("none") { style.hidden = true }
            default:
                break
            }
        }
        return style
    }

    private static func emValue(_ raw: String) -> Double? {
        let value = raw.replacingOccurrences(of: " ", with: "")
        if value.hasSuffix("em") { return Double(value.dropLast(2)) }
        if value.hasSuffix("rem") { return Double(value.dropLast(3)) }
        if value.hasSuffix("px") { return Double(value.dropLast(2)).map { $0 / 16 } }
        if value.hasSuffix("pt") { return Double(value.dropLast(2)).map { $0 / 12 } }
        if value.hasSuffix("%") { return Double(value.dropLast(1)).map { $0 / 100 } }
        return Double(value)
    }

    private static func percentValue(_ raw: String) -> Double? {
        let value = raw.replacingOccurrences(of: " ", with: "")
        guard value.hasSuffix("%"), let number = Double(value.dropLast()) else { return nil }
        return min(max(number / 100, 0.05), 1)
    }

    private static func fontScale(_ raw: String) -> Double? {
        let value = raw.replacingOccurrences(of: " ", with: "")
        if value.hasSuffix("em") { return Double(value.dropLast(2)) }
        if value.hasSuffix("rem") { return Double(value.dropLast(3)) }
        if value.hasSuffix("px") { return Double(value.dropLast(2)).map { $0 / 16 } }
        if value.hasSuffix("pt") { return Double(value.dropLast(2)).map { $0 / 12 } }
        if value.hasSuffix("%") { return Double(value.dropLast(1)).map { $0 / 100 } }
        switch value {
        case "smaller": return 0.85
        case "larger": return 1.15
        default: return Double(value)
        }
    }
}

final class CSSStylesheet {
    private var rules: [(selector: String, style: CSSStyle)] = []
    let rawCSS: String

    init(css: String) {
        rawCSS = css
        parse(css)
    }

    private func parse(_ css: String) {
        let withoutComments = css.replacingOccurrences(of: "(?s)/\\*.*?\\*/", with: "", options: .regularExpression)
        let blocks = withoutComments.split(separator: "}", omittingEmptySubsequences: true)
        for block in blocks {
            let parts = block.split(separator: "{", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let style = CSSStyle.parse(declarations: String(parts[1]))
            for selector in parts[0].split(separator: ",") {
                let cleaned = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, !cleaned.contains("@") else { continue }
                rules.append((cleaned.lowercased(), style))
            }
        }
    }

    func style(for tag: String, classes: [String], identifier: String?) -> CSSStyle {
        var result = CSSStyle()
        let tagName = tag.lowercased()
        for rule in rules {
            if matches(selector: rule.selector, tag: tagName, classes: classes, identifier: identifier) {
                result.merge(rule.style)
            }
        }
        return result
    }

    private func matches(selector: String, tag: String, classes: [String], identifier: String?) -> Bool {
        var selectorText = selector
        // 去掉伪类与伪元素，如 p:first-child、a::after
        if let colon = selectorText.firstIndex(of: ":") {
            selectorText = String(selectorText[selectorText.startIndex..<colon])
        }
        if let space = selectorText.firstIndex(of: " ") {
            selectorText = String(selectorText[selectorText.startIndex..<space])
        }
        guard !selectorText.isEmpty else { return false }

        var rest = Substring(selectorText)
        var tagName = ""
        while let character = rest.first,
              character.isLetter || character.isNumber || character == "*" {
            tagName.append(character)
            rest = rest.dropFirst()
        }
        if !tagName.isEmpty, tagName != "*", tagName.lowercased() != tag.lowercased() {
            return false
        }

        while let first = rest.first {
            if first == "." {
                rest = rest.dropFirst()
                var name = ""
                while let character = rest.first,
                      character.isLetter || character.isNumber || character == "-" || character == "_" {
                    name.append(character)
                    rest = rest.dropFirst()
                }
                if !name.isEmpty, !classes.contains(name.lowercased()) { return false }
            } else if first == "#" {
                rest = rest.dropFirst()
                var name = ""
                while let character = rest.first,
                      character.isLetter || character.isNumber || character == "-" || character == "_" {
                    name.append(character)
                    rest = rest.dropFirst()
                }
                if !name.isEmpty, identifier?.lowercased() != name.lowercased() { return false }
            } else {
                rest = rest.dropFirst()
            }
        }
        return true
    }
}

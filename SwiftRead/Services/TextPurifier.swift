import Foundation

/// 单次净化结果。
struct PurificationOutcome {
    var text: String
    var matchCount: Int
    /// 第一个错误提示（正则语法错误、危险表达式被跳过等）。
    var errorMessage: String?

    static func passthrough(_ text: String) -> PurificationOutcome {
        PurificationOutcome(text: text, matchCount: 0, errorMessage: nil)
    }
}

/// 文本净化引擎：按顺序执行已启用的替换规则。
/// 只处理传入的“正文文本节点”，不接触 HTML 标签与属性。
struct TextPurifierEngine {
    private struct CompiledRule {
        let payload: ReplacementRulePayload
        let regex: NSRegularExpression?
    }

    private let rules: [CompiledRule]
    private let compileError: String?

    /// 单个文本节点长度上限。超过后跳过正则规则，避免极端文本拖慢主线程。
    private static let maxRegexTextLength = 200_000
    /// 危险表达式在较长文本上直接跳过，避免灾难性回溯。
    private static let riskyRegexTextLimit = 8_000
    /// 单条规则的软超时（秒）。
    private static let ruleTimeBudget: TimeInterval = 1.5
    /// 单条规则最大匹配次数。
    private static let maxMatches = 20_000

    init(rules: [ReplacementRulePayload]) {
        var compiled: [CompiledRule] = []
        var firstError: String?
        for payload in rules {
            switch payload.matchType {
            case .plainText:
                compiled.append(CompiledRule(payload: payload, regex: nil))
            case .regularExpression:
                do {
                    let regex = try NSRegularExpression(pattern: payload.findText)
                    compiled.append(CompiledRule(payload: payload, regex: regex))
                } catch {
                    if firstError == nil {
                        firstError = "「\(payload.name)」正则语法错误：\(error.localizedDescription)"
                    }
                }
            }
        }
        self.rules = compiled
        self.compileError = firstError
    }

    /// 规则自身是否有语法问题（用于编辑界面即时提示）。
    var validationError: String? { compileError }

    func apply(to text: String) -> PurificationOutcome {
        guard !text.isEmpty, !rules.isEmpty else {
            return PurificationOutcome(text: text, matchCount: 0, errorMessage: compileError)
        }
        var output = text
        var totalMatches = 0
        var firstError = compileError

        for rule in rules {
            let result: (text: String, count: Int, error: String?)
            switch rule.payload.matchType {
            case .plainText:
                result = Self.replacePlain(in: output,
                                           find: rule.payload.findText,
                                           replacement: rule.payload.replacementText)
            case .regularExpression:
                guard let regex = rule.regex else { continue }
                result = Self.replaceRegex(in: output,
                                           regex: regex,
                                           replacement: rule.payload.replacementText,
                                           ruleName: rule.payload.name)
            }
            output = result.text
            totalMatches += result.count
            if firstError == nil, let error = result.error {
                firstError = error
            }
        }
        return PurificationOutcome(text: output, matchCount: totalMatches, errorMessage: firstError)
    }

    // MARK: - 普通文本

    private static func replacePlain(in text: String,
                                     find: String,
                                     replacement: String) -> (String, Int, String?) {
        guard !find.isEmpty else { return (text, 0, nil) }
        let source = NSMutableString(string: text)
        var searchRange = NSRange(location: 0, length: source.length)
        var count = 0
        let replacementLength = (replacement as NSString).length

        while searchRange.length > 0 {
            let found = source.range(of: find, options: [], range: searchRange)
            if found.location == NSNotFound { break }
            source.replaceCharacters(in: found, with: replacement)
            count += 1
            if count >= maxMatches { break }
            let next = found.location + replacementLength
            guard next <= source.length else { break }
            searchRange = NSRange(location: next, length: source.length - next)
        }
        return (source as String, count, nil)
    }

    // MARK: - 正则

    private static func replaceRegex(in text: String,
                                     regex: NSRegularExpression,
                                     replacement: String,
                                     ruleName: String) -> (String, Int, String?) {
        let length = (text as NSString).length
        guard length > 0 else { return (text, 0, nil) }
        if length > maxRegexTextLength {
            return (text, 0, "「\(ruleName)」文本过长，已跳过正则处理")
        }
        if isRisky(regex.pattern), length > riskyRegexTextLimit {
            return (text, 0, "「\(ruleName)」正则较复杂，长文本已跳过以避免卡顿")
        }

        let deadline = Date().addingTimeInterval(ruleTimeBudget)
        var output = ""
        output.reserveCapacity(text.utf8.count)
        var cursor = 0
        var searchStart = 0
        var count = 0
        var timedOut = false

        while searchStart <= length {
            let searchRange = NSRange(location: searchStart, length: length - searchStart)
            guard let match = regex.firstMatch(in: text, options: [], range: searchRange) else { break }
            let matchRange = match.range
            guard matchRange.location != NSNotFound else { break }

            if matchRange.location > cursor {
                output += (text as NSString).substring(with: NSRange(location: cursor, length: matchRange.location - cursor))
            }
            let replacementText = regex.replacementString(for: match,
                                                          in: text,
                                                          offset: 0,
                                                          template: replacement)
            output += replacementText
            count += 1
            cursor = max(cursor, NSMaxRange(matchRange))
            if matchRange.length == 0 {
                searchStart = matchRange.location + 1
            } else {
                searchStart = NSMaxRange(matchRange)
            }
            if count >= maxMatches { break }
            if Date() > deadline {
                timedOut = true
                break
            }
            if searchStart > length { break }
        }

        if timedOut {
            return (text, 0, "「\(ruleName)」执行超时，已跳过该规则")
        }
        if cursor < length {
            output += (text as NSString).substring(with: NSRange(location: cursor, length: length - cursor))
        }
        return (output, count, nil)
    }

    /// 粗粒度识别嵌套量词（如 (a+)+），这类表达式在长文本上容易灾难性回溯。
    private static func isRisky(_ pattern: String) -> Bool {
        let patterns = [
            "\\([^()]*[+*][^()]*\\)[+*]",
            "\\([^()]*\\{\\d+,\\d*\\}[^()]*\\)[+*]"
        ]
        for item in patterns {
            if let regex = try? NSRegularExpression(pattern: item),
               regex.firstMatch(in: pattern,
                                range: NSRange(location: 0, length: (pattern as NSString).length)) != nil {
                return true
            }
        }
        return false
    }

    /// 供编辑界面即时校验正则语法。
    static func validateRegex(_ pattern: String) -> String? {
        guard !pattern.isEmpty else { return "正则表达式不能为空" }
        do {
            _ = try NSRegularExpression(pattern: pattern)
            return nil
        } catch {
            return "正则语法错误：\(error.localizedDescription)"
        }
    }
}

import Foundation

/// 自动换源的候选筛选与择优规则。
///
/// 全部是纯计算，便于离线覆盖「同名不同书」「章节匹配不足」「目录规模差异过大」
/// 这些最容易误换源的情况。真正的换源事务仍走 M16 的 prepare / commit。
enum AutoSourceSwitchPolicy {
    /// 目标目录与当前目录的章节数相对差异上限。超过说明不是同一本书
    /// （同名同人、番外合集都会在这里被挡住）。
    static let maxChapterCountDelta = 0.25
    /// 可接受的最低匹配可信度。
    static let minConfidence = 0.6
    /// 单次自动换源最多深入检查多少个候选（搜索命中后按书名排序取前几个）。
    static let maxCandidatesToInspect = 5

    struct Candidate: Equatable {
        var sourceName: String
        var sourceURL: String
        var chapterCount: Int
        var matchKind: ChapterMatchKind
        var confidence: Double
    }

    /// 候选来源的硬性条件：不是当前来源、已启用、可搜索。
    /// 换源失败过的来源由调用方在单次运行内排除，这里不保留状态。
    static func isSelectableSource(url: String, currentURL: String,
                                   enabled: Bool, searchable: Bool) -> Bool {
        let target = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = currentURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, target != current else { return false }
        return enabled && searchable
    }

    // MARK: - 书名 / 作者

    /// 书名标准化：去空白、标点、括号与常见分隔符，全角转半角，小写化。
    static func normalizeTitle(_ raw: String) -> String {
        let folded = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let stripped = folded.replacingOccurrences(
            of: "[\\s\\u{3000}·・:：\\-—_()（）\\[\\]【】《》<>!,，。.、?？!！\"'“”‘’/／|｜]",
            with: "",
            options: .regularExpression)
        return stripped.lowercased()
    }

    /// 作者标准化：去掉「著 / 作者 / 编著」这类后缀与所有空白。
    static func normalizeAuthor(_ raw: String) -> String {
        var text = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        text = text.replacingOccurrences(of: "[\\s\\u{3000}]", with: "", options: .regularExpression)
        for suffix in ["著", "作者", "编著", "编", "译"] where text.hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count))
        }
        return text.lowercased()
    }

    /// 书名与作者是否指向同一本书。作者缺失时只靠书名，后续章节校验兜底。
    static func sameBook(title: String, author: String,
                         otherTitle: String, otherAuthor: String) -> Bool {
        let lhs = normalizeTitle(title)
        let rhs = normalizeTitle(otherTitle)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        guard lhs == rhs || lhs.contains(rhs) || rhs.contains(lhs) else { return false }

        let lhsAuthor = normalizeAuthor(author)
        let rhsAuthor = normalizeAuthor(otherAuthor)
        guard !lhsAuthor.isEmpty, !rhsAuthor.isEmpty else { return true }
        return lhsAuthor == rhsAuthor || lhsAuthor.contains(rhsAuthor) || rhsAuthor.contains(lhsAuthor)
    }

    // MARK: - 匹配质量

    /// 章节数相对差异（0 表示完全一致）。
    static func chapterCountDelta(target: Int, origin: Int) -> Double {
        guard origin > 0, target > 0 else { return 1 }
        return abs(Double(target - origin)) / Double(origin)
    }

    /// 是否允许提交这个候选。
    ///
    /// 只接受标题完全一致或规范化后一致；模糊匹配与歧义一律拒绝，
    /// 否则很容易把同人、续写、分卷重排当成同一本书。
    static func accepts(_ candidate: Candidate, originChapterCount: Int) -> Bool {
        guard candidate.chapterCount > 0 else { return false }
        guard candidate.matchKind == .exact || candidate.matchKind == .normalized else { return false }
        guard candidate.confidence >= minConfidence else { return false }
        return chapterCountDelta(target: candidate.chapterCount,
                                 origin: originChapterCount) <= maxChapterCountDelta
    }

    /// 0～1 的评分：匹配类型占七成，目录规模接近度占三成。
    static func score(_ candidate: Candidate, originChapterCount: Int) -> Double {
        let kindScore: Double
        switch candidate.matchKind {
        case .exact: kindScore = 1.0
        case .normalized: kindScore = 0.85
        case .manual: kindScore = 0.9
        default: kindScore = 0
        }
        let closeness = max(0, 1 - chapterCountDelta(target: candidate.chapterCount,
                                                     origin: originChapterCount))
        return kindScore * 0.7 + closeness * 0.3
    }

    /// 多个候选里挑评分最高的一个；都不合格时返回 nil。
    static func best(from candidates: [Candidate], originChapterCount: Int) -> Candidate? {
        candidates
            .filter { accepts($0, originChapterCount: originChapterCount) }
            .max { score($0, originChapterCount: originChapterCount)
                 < score($1, originChapterCount: originChapterCount) }
    }
}

import Foundation

/// 章节标题识别：规则来自 `DirectoryRuleStore`，支持启用/停用与自定义。
enum ChapterDetector {
    static func match(_ line: String, scope: DirectoryRuleScope = .txt) -> (title: String, level: Int)? {
        let trimmed = line.trimmed
        guard trimmed.count >= 2, trimmed.count <= 40 else { return nil }
        // 明显是正文句子（以句末标点结尾）的直接排除，避免误判。
        if trimmed.hasSuffix("。") || trimmed.hasSuffix("！") || trimmed.hasSuffix("？") {
            if !trimmed.hasPrefix("第") { return nil }
        }
        return DirectoryRuleStore.shared.matchHeading(trimmed, scope: scope)
    }
}

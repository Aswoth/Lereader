import Foundation

/// 离线测试桩：替换净化引擎依赖的规则类型。
///
/// 真实定义在 `Models/ReplacementRule.swift`（SwiftData @Model + 主线程存储），
/// 那份文件依赖 SwiftData 宏，离线 harness 里编译太重；这里只保留引擎用到的
/// 三个纯数据类型，字段与真实定义一一对应。
enum ReplacementMatchType: String, Codable, CaseIterable, Sendable {
    case plainText
    case regularExpression
}

enum ReplacementScope: String, Codable, CaseIterable, Sendable {
    case currentBook
    case global
}

struct ReplacementRulePayload: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let findText: String
    let replacementText: String
    let matchType: ReplacementMatchType
    let scope: ReplacementScope
    let bookID: String?
    let orderIndex: Int
    let updatedAt: Date
}

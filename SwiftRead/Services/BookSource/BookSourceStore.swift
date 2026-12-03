import Foundation
import Combine

/// 书源持久化仓库。
///
/// 使用单个 JSON 文件（Application Support/BookSources.json）而不是 SwiftData：
/// 书源本身来自外部 JSON，结构随阅读 3.0 规范演进，文件存储能原样保留未知字段，
/// 也不会把书源表结构混进书籍数据库。
@MainActor
final class BookSourceStore: ObservableObject {
    static let shared = BookSourceStore()

    @Published private(set) var sources: [BookSource] = []

    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.store", qos: .utility)

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("BookSources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("BookSources.json")
        load()
    }

    // MARK: - 查询

    var enabledSources: [BookSource] {
        sources.filter { $0.enabled && $0.type == 0 }
    }

    var enabledCount: Int { enabledSources.count }

    func source(id: UUID) -> BookSource? {
        sources.first { $0.id == id }
    }

    func existingKeys() -> Set<String> {
        Set(sources.map(\.dedupeKey))
    }

    func isDuplicate(_ key: String) -> Bool {
        sources.contains { $0.dedupeKey == key }
    }

    // MARK: - 写入

    /// 批量新增，自动跳过重复。返回实际写入数量。
    @discardableResult
    func add(_ newSources: [BookSource]) -> Int {
        var keys = existingKeys()
        var added = 0
        for item in newSources {
            guard !keys.contains(item.dedupeKey) else { continue }
            keys.insert(item.dedupeKey)
            sources.append(item)
            added += 1
        }
        if added > 0 {
            sources.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            persist()
        }
        return added
    }

    func update(_ source: BookSource) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].enabled = enabled
        persist()
    }

    func delete(id: UUID) {
        let removed = sources.filter { $0.id == id }
        sources.removeAll { $0.id == id }
        // 书源删掉后它的变量空间（token、动态域名等）不应继续留在磁盘上。
        removed.forEach { BookSourceVariableStore.shared.clear(for: $0.sourceURL) }
        persist()
    }

    func delete(ids: Set<UUID>) {
        let removed = sources.filter { ids.contains($0.id) }
        sources.removeAll { ids.contains($0.id) }
        removed.forEach { BookSourceVariableStore.shared.clear(for: $0.sourceURL) }
        persist()
    }

    // MARK: - 磁盘

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([BookSource].self, from: data) {
            sources = decoded.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private func persist() {
        let snapshot = sources
        let url = fileURL
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        queue.async {
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

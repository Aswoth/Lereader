import Foundation

/// 书源运行时参数（并发、超时、章节预缓存）。
///
/// 这三个值不是纯 UI 设置：网络层、JS 同步桥、封面加载、章节预加载全部读这里，
/// 避免「改了数字但请求行为没变」。
final class BookSourceRuntime {
    static let shared = BookSourceRuntime()

    private enum Key {
        static let threads = "booksource.runtime.threads"
        static let timeout = "booksource.runtime.timeout"
        static let preload = "booksource.runtime.preload"
    }

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var activeTasks = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {
        // 首次安装写入默认值，非法历史值在读取时校正。
        if defaults.object(forKey: Key.threads) == nil { defaults.set(8, forKey: Key.threads) }
        if defaults.object(forKey: Key.timeout) == nil { defaults.set(15, forKey: Key.timeout) }
        if defaults.object(forKey: Key.preload) == nil { defaults.set(2, forKey: Key.preload) }
    }

    // MARK: - 参数

    /// 全局并发上限：1～16，默认 8。
    var concurrentThreads: Int {
        get { clamp(defaults.integer(forKey: Key.threads), 1, 16, fallback: 8) }
        set { defaults.set(clamp(newValue, 1, 16, fallback: 8), forKey: Key.threads) }
    }

    /// 网络超时（秒）：5～60，默认 15。
    var requestTimeout: Int {
        get { clamp(defaults.integer(forKey: Key.timeout), 5, 60, fallback: 15) }
        set { defaults.set(clamp(newValue, 5, 60, fallback: 15), forKey: Key.timeout) }
    }

    /// 章节预缓存数量：0～8，默认 2。
    var chapterPreload: Int {
        get { clamp(defaults.integer(forKey: Key.preload), 0, 8, fallback: 2) }
        set { defaults.set(clamp(newValue, 0, 8, fallback: 2), forKey: Key.preload) }
    }

    /// JS 规则执行上限。脚本里可能同步发请求再解析上千章目录（如爱下电子 4000+ 章），
    /// 固定 8 秒会在网络抖动时直接判空，这里跟随网络超时并留出解析余量。
    var jsTimeout: Int { max(requestTimeout, 8) }

    private func clamp(_ value: Int, _ lower: Int, _ upper: Int, fallback: Int) -> Int {
        guard value != 0 || lower == 0 else { return fallback }
        return min(upper, max(lower, value))
    }

    // MARK: - 并发闸门

    /// 在全局并发上限内执行一段异步工作。
    ///
    /// 书源任务（搜索、分类、详情、目录、正文、预缓存）都从这里进出，
    /// 保证「并发线程数」是真的全局上限，而不是每个页面各自开池。
    func withSlot<T>(_ operation: () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        lock.lock()
        if activeTasks < concurrentThreads {
            activeTasks += 1
            lock.unlock()
            return
        }
        lock.unlock()
        await withCheckedContinuation { continuation in
            lock.lock()
            if activeTasks < concurrentThreads {
                activeTasks += 1
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func release() {
        lock.lock()
        if let next = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            // 名额直接移交给等待者，activeTasks 不变。
            next.resume()
            return
        }
        activeTasks = max(0, activeTasks - 1)
        lock.unlock()
    }
}

import Foundation
import os

/// 可从任意线程读取的缓存。只有 Resolver 会增删内容，命中的查询不必在那里排队。
///
/// 锁只保护查表和打标记这一小步；生成回答在锁外进行。遍历全部内容时分段加锁，不会长时间挡住查询。
final class SharedCache: @unchecked Sendable {
    enum Hit { case fresh(CacheEntry), stale(CacheEntry, ttl: UInt32) }
    private struct State { var cache: ClockCache; var config: Config; var paused = false; var modeVersion = 0 }

    private let state: OSAllocatedUnfairLock<State>
    private static let chunk = 512

    init(_ cache: ClockCache, _ config: Config) { state = .init(uncheckedState: State(cache: cache, config: config)) }

    func lookup(_ key: CacheKey, now: Date = Date()) -> Hit? {
        let found = state.withLockUnchecked { state in
            state.paused ? nil : state.cache.hit(key).map { ($0, state.config.optimistic, state.config.optimisticMaxAge, state.config.optimisticAnswerTTL) }
        }
        guard let (entry, optimistic, maxAge, answerTTL) = found else { return nil }
        if entry.isFresh(now) { return .fresh(entry) }
        guard optimistic, entry.isStaleUsable(maxAge: Double(maxAge), now) else { return nil }
        // 客户端保留的时间不能超过这条记录剩余的可用时间。
        let left = max(1, Int(entry.expiresAt.timeIntervalSince(now)) + maxAge)
        return .stale(entry, ttl: UInt32(min(answerTTL, left)))
    }

    /// 暂停期间不读缓存；任意线程都可以切换，立即生效。
    var paused: Bool {
        get { mode.paused }
        set { state.withLockUnchecked { if $0.paused != newValue { $0.paused = newValue; $0.modeVersion += 1 } } }
    }
    /// 每次暂停或恢复，version 都会变，用来发现等待期间切换过模式。
    var mode: (paused: Bool, version: Int) { state.withLockUnchecked { ($0.paused, $0.modeVersion) } }

    /// 交给客户端的 TTL 上限。
    var clientTTL: UInt32 { UInt32(clamping: state.withLockUnchecked { $0.config.clientTTL }) }

    // MARK: 以下只由 Resolver 调用

    func update<T>(_ body: (inout ClockCache) -> T) -> T { state.withLockUnchecked { body(&$0.cache) } }
    func apply(_ config: Config) { state.withLockUnchecked { $0.config = config } }
    /// 同时换掉内容和设置，查询不会看到一半新一半旧。
    func replace(_ cache: ClockCache, _ config: Config) {
        // 旧内容在锁外释放。
        let old = state.withLockUnchecked { state in
            defer { state.cache = cache; state.config = config }
            return state
        }
        _ = old
    }

    /// 各段之间内容不会变，因为增删都在 Resolver 中依次进行。
    private func eachChunk(_ body: (inout ClockCache, Range<Int>) -> Void) {
        let total = update { $0.slotCount }
        for start in stride(from: 0, to: total, by: Self.chunk) {
            update { body(&$0, start..<min(start + Self.chunk, total)) }
        }
    }
    func entries() -> [CacheEntry] {
        var result: [CacheEntry] = []
        eachChunk { cache, range in result += cache.entries(in: range) }
        return result
    }
    func takeTouched() -> [(CacheKey, CacheEntry)] {
        var result: [(CacheKey, CacheEntry)] = []
        eachChunk { cache, range in result += cache.takeTouched(in: range) }
        return result
    }
    func limitFailureTTL(_ seconds: Int) {
        let now = Date()
        eachChunk { cache, range in cache.limitFailureTTL(seconds, now: now, in: range) }
    }
    func matching(_ name: DNSName) -> [(key: CacheKey, value: CacheEntry)] {
        var matches: [(key: CacheKey, value: CacheEntry)] = []
        eachChunk { cache, range in matches += cache.matching(name, in: range) }
        return matches
    }

    /// 菜单刷新只需计数，避免复制整份缓存。
    func pruneAndCount(now: Date, keepStale: (CacheEntry) -> Bool) -> (fresh: Int, stale: Int) {
        var fresh = 0
        eachChunk { cache, range in fresh += cache.pruneAndCount(in: range, now: now, keepStale: keepStale) }
        return (fresh, update { $0.count } - fresh)
    }
}

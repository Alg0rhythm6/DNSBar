import Foundation
import os

public struct Counters: Sendable, Equatable {
    public var requests = 0, freshHits = 0, negativeHits = 0, staleHits = 0, errorHits = 0, coalesced = 0
    public var misses = 0, bypassed = 0, rejected = 0, routingFailures = 0
    public var responses = 0, totalLatency = 0.0

    public var hitRate: Double? {
        let valid = requests - rejected
        return valid > 0 ? Double(freshHits + negativeHits) / Double(valid) : nil
    }
    public var averageMilliseconds: Double? { responses > 0 ? totalLatency * 1000 / Double(responses) : nil }

    static func + (a: Counters, b: Counters) -> Counters {
        var sum = a
        sum.requests += b.requests; sum.freshHits += b.freshHits; sum.negativeHits += b.negativeHits
        sum.staleHits += b.staleHits; sum.errorHits += b.errorHits; sum.coalesced += b.coalesced
        sum.misses += b.misses; sum.bypassed += b.bypassed; sum.rejected += b.rejected
        sum.routingFailures += b.routingFailures; sum.responses += b.responses; sum.totalLatency += b.totalLatency
        return sum
    }
}

/// 累计统计，以及以 10 秒为一格的近 5 分钟统计。
struct Stats {
    private(set) var total = Counters()
    private var buckets: [(slot: Int, counters: Counters)] = []
    var upstreamQueries = 0, upstreamFailures = 0, prefetched = 0

    mutating func record(now: Date = Date(), _ change: (inout Counters) -> Void) {
        change(&total)
        let slot = Int(now.timeIntervalSince1970) / 10
        if buckets.last?.slot != slot {
            buckets.append((slot, Counters()))
            buckets.removeAll { $0.slot <= slot - 30 || $0.slot > slot }
        }
        change(&buckets[buckets.count - 1].counters)
    }
    func recent(now: Date = Date()) -> Counters {
        let slot = Int(now.timeIntervalSince1970) / 10
        return buckets.filter { $0.slot > slot - 30 && $0.slot <= slot }.reduce(Counters()) { $0 + $1.counters }
    }
}

/// 任意线程都可以直接计数。
final class SharedStats: Sendable {
    private let state = OSAllocatedUnfairLock(uncheckedState: Stats())
    var current: Stats { state.withLockUnchecked { $0 } }
    func update(_ body: (inout Stats) -> Void) { state.withLockUnchecked { body(&$0) } }
    func record(_ change: (inout Counters) -> Void) {
        update { $0.record(change) }
    }
}

public struct Usage: Sendable {
    public var group = "default"
    public var fresh = 0, stale = 0, capacity = 0
    public var total = Counters(), recent = Counters()
    public var upstreamQueries = 0, upstreamFailures = 0
    /// 当前网络里的常用域名数、用过但还不够常用的域名数，以及本次启动后提前刷新的次数。
    public var frequentDomains = 0, learningDomains = 0, prefetched = 0
    public var fileBytes = 0
    public init() {}
}

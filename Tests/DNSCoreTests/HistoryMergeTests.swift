import Foundation
import os
import Testing
@testable import DNSCore

/// 历史还没读完时又访问了常用域名，累计的分数不能丢，也不能重复加。
@Suite struct HistoryMergeTests {
    enum Action: CaseIterable { case finish, save, leave, flushOther }

    @Test(arguments: Action.allCases, [false, true]) func keepsScore(action: Action, sameHour: Bool) async throws {
        let dir = temporary(), gate = AsyncStream<Void>.makeStream(), ready = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); try? FileManager.default.removeItem(at: dir) }
        let first = OSAllocatedUnfairLock(initialState: true)
        var store = SnapshotStore(directory: dir)
        store.beforeHistoryLoad = {
            guard first.withLock({ value in defer { value = false }; return value }) else { return }
            ready.continuation.finish()
            for await _ in gate.stream {}
        }
        let upstream = try FakeUpstream { q, _ in reply(q) }
        let c = TenthReviewTests.config(upstream)
        var net = NetworkContext()
        net.ssid = "Office"
        let office = try Router(config: c, network: net, networkPool: upstream.pool)
        let other = Router(pool: try upstream.pool)
        let q = try question("often.example"), key = CacheKey(q)
        // 同一小时的情形用此刻，避免测试恰好跨过整点时两边不在同一小时。
        var history = UsageHistory()
        history.restore(key, .init(score: 5, updated: Date().addingTimeInterval(sameHour ? 0 : -7200), isInternal: false))
        try store.saveHistory(group: office.group, history)

        let r = Resolver(config: c, router: other, store: store)
        let switching = Task { await r.update(config: c, router: office) }
        for await _ in ready.stream {}
        for _ in 0..<2 { _ = await r.answer(q) }
        await r.recordUses()
        switch action {
        case .finish: break
        case .save: try await r.save()
        case .leave: await r.update(config: c, router: other)
        case .flushOther: _ = try await r.flush("other.example")
        }
        gate.continuation.finish()
        await switching.value
        // 再切回来一次，确认反复读写也不会重复加分。
        if action == .leave { await r.update(config: c, router: office) }
        try await r.save()
        await r.update(config: c, router: other)
        let saved = try #require(try store.loadHistory(group: office.group).items[key])
        #expect(abs(saved.score - (sameHour ? 5 : 6)) < 0.1)
    }

    @Test func mergeRules() throws {
        let key = CacheKey(try question("a.example")), hour = Date(timeIntervalSince1970: 1_700_002_800)
        let old = UsageHistory.Item(score: 4, updated: hour.addingTimeInterval(-UsageHistory.halfLife), isInternal: true)
        var h = UsageHistory()
        _ = h.record(key, now: hour)
        h.restore(key, old)
        // 旧分数先按时间衰减，再加上新的访问；内部来源的标记保留。
        #expect(abs(h.items[key]!.score - 3) < 0.001)
        #expect(h.items[key]!.updated == hour && h.isInternal(key) == true)
        // 合并后的内容再读回来，结果不变。
        let merged = h.items[key]!
        h.restore(key, merged)
        #expect(h.items[key]!.score == merged.score)
        // 当前小时已经算过，之后的访问也不再加分。
        _ = h.record(key, isInternal: true, now: hour.addingTimeInterval(60))
        #expect(h.items[key]!.score == merged.score)
    }
}

import Foundation
import Testing
import os
@testable import DNSCore

/// 切换网络后读取快照期间的刷新、合并和提前刷新，以及先后发出的查询如何取舍。
@Suite(.timeLimit(.minutes(1))) struct NineteenthReviewTests {
    /// 停在读取目标组快照这一步；放行后才会继续。
    private struct Paused {
        let directory = temporary(), resolver: Resolver, store: SnapshotStore, target: Router, switching: Task<Void, Never>
        private let gate = AsyncStream<Void>.makeStream()

        init(_ config: Config, _ u: FakeUpstream, saved: [CacheEntry], frequent: [String] = []) async throws {
            var store = SnapshotStore(directory: directory)
            let stream = gate.stream, ready = AsyncStream<Void>.makeStream()
            store.beforeLoad = { ready.continuation.finish(); for await _ in stream {} }
            let target = try FrequentDomainsTests.router(config, "Lab", u)
            try store.save(group: target.group, identity: Self.identity(config, target), entries: saved)
            if !frequent.isEmpty { try store.saveHistory(group: "shared", FrequentDomainsTests.history(frequent)) }
            let resolver = Resolver(config: config, router: try FrequentDomainsTests.router(config, "Office", u), store: store)
            self.resolver = resolver; self.store = store; self.target = target
            switching = Task { await resolver.update(config: config, router: target) }
            for await _ in ready.stream {}
        }
        static func identity(_ config: Config, _ router: Router) -> String { "ttl=\(config.minimumTTL)\n" + router.identity }
        func finish() async { gate.continuation.finish(); await switching.value }
        func saved(_ config: Config) throws -> [CacheEntry] { try store.load(group: target.group, identity: Self.identity(config, target)) }
        func clean() { gate.continuation.finish(); try? FileManager.default.removeItem(at: directory) }
    }

    private static func text(_ q: Message, _ value: UInt8) -> Message {
        var m = q.errorResponse(RCode.noError)
        m.answers = [Record(name: q.questions[0].name, type: RRType.txt, ttl: 120, data: [1, value])]
        return m
    }
    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        try #require(await condition())
    }

    /// 刷新要等快照读完，才知道该刷新哪些类型；中途保存也不影响。
    @Test(arguments: [false, true]) func refreshWaitsForLoading(save: Bool) async throws {
        let u = try FakeUpstream { q, _ in q.questions[0].type == RRType.txt ? Self.text(q, 66) : reply(q) }
        let c = FrequentDomainsTests.config(u), q = try question("refresh.example", RRType.txt)
        let p = try await Paused(c, u, saved: [CacheEntry(Self.text(q, 65), minimumTTL: 3600)])
        defer { p.clean() }
        let refresh = Task { try await p.resolver.refresh("refresh.example") }
        try await Task.sleep(for: .milliseconds(50))
        if save { try await p.resolver.save() }
        #expect(u.queries.isEmpty)
        await p.finish()
        _ = try await refresh.value
        #expect(u.queries.map { $0.questions[0].type } == [RRType.txt])
        #expect(p.resolver.cachedAnswer(q)?.answers.first?.data == [1, 66])
        #expect(try p.saved(c).first?.message.answers.first?.data == [1, 66])
    }

    /// 查看也要等快照读完，不能误报“未缓存”。
    @Test func showWaitsForLoading() async throws {
        let u = try FakeUpstream { q, _ in reply(q) }, c = FrequentDomainsTests.config(u), q = try question("shown.example")
        let p = try await Paused(c, u, saved: [CacheEntry(reply(q), minimumTTL: 3600)])
        defer { p.clean() }
        let show = Task { try await p.resolver.show("shown.example") }
        try await Task.sleep(for: .milliseconds(50))
        await p.finish()
        #expect(try await show.value.contains("10.0.0.0"))
    }

    /// 等待期间清除、暂停或又换了网络，刷新要报告没有写入，也不再查询。
    @Test(arguments: ["flush", "all", "pause", "switch"]) func waitingRefreshIsCancelled(_ action: String) async throws {
        let u = try FakeUpstream { q, _ in reply(q) }, c = FrequentDomainsTests.config(u), q = try question("refresh.example")
        let p = try await Paused(c, u, saved: [CacheEntry(reply(q), minimumTTL: 3600)])
        defer { p.clean() }
        let refresh = Task { try await p.resolver.refresh("refresh.example") }
        try await Task.sleep(for: .milliseconds(50))
        var next: Task<Void, Never>?
        switch action {
        case "flush": _ = try await p.resolver.flush("refresh.example")
        case "all": _ = try await p.resolver.flushAll()
        case "pause": p.resolver.setPaused(true)
        default:
            let other = try FrequentDomainsTests.router(c, "Cafe", u)
            next = Task { await p.resolver.update(config: c, router: other) }
        }
        // 清空和换网络马上就有结果；另外两种要等快照读完才发现。
        if action == "flush" || action == "pause" { await p.finish() }
        await #expect(throws: DNSError.self) { try await refresh.value }
        await p.finish()
        await next?.value
        #expect(u.queries.isEmpty)
    }

    /// 读取期间写入又过期的记录不占位置，快照能全部恢复。
    @Test(arguments: [false, true]) func expiredEntriesDoNotDisplaceSavedOnes(save: Bool) async throws {
        let u = try FakeUpstream { q, _ in reply(q, ttl: 1) }
        var c = FrequentDomainsTests.config(u)
        c.minimumTTL = 1; c.cacheCapacity = 1000
        let saved = try (0..<1000).map { CacheEntry(reply(try question("disk\($0).example"), ttl: 3600), minimumTTL: 1) }
        let p = try await Paused(c, u, saved: saved)
        defer { p.clean() }
        _ = await p.resolver.answer(try question("temporary.example"))
        try await Task.sleep(for: .milliseconds(1100))
        if save { try await p.resolver.save() }
        await p.finish()
        #expect(await p.resolver.usage().fresh == 1000)
        try await p.resolver.save()
        #expect(try p.saved(c).count == 1000)
    }

    /// 已被新查询替换的记录，即使新结果也过期了，旧的也不能从快照回来。
    @Test func expiredReplacementDoesNotRestoreOldEntry() async throws {
        let u = try FakeUpstream { q, _ in reply(q, ttl: 1) }
        var c = FrequentDomainsTests.config(u)
        c.minimumTTL = 1
        let q = try question("changed.example"), p = try await Paused(c, u, saved: [CacheEntry(reply(q, ttl: 3600), minimumTTL: 1)])
        defer { p.clean() }
        _ = await p.resolver.answer(q)
        try await Task.sleep(for: .milliseconds(1100))
        await p.finish()
        #expect(p.resolver.cachedAnswer(q) == nil)
    }

    /// 读完快照之前不知道有没有空位，不提前刷新；读完后照常。
    @Test func prefetchWaitsForLoading() async throws {
        let u = try FakeUpstream { q, _ in reply(q) }
        var c = FrequentDomainsTests.config(u)
        c.cacheCapacity = 5
        let saved = try (0..<5).map { CacheEntry(reply(try question("disk\($0).example")), minimumTTL: 3600) }
        let p = try await Paused(c, u, saved: saved, frequent: ["a.example", "b.example"])
        defer { p.clean() }
        await p.resolver.prefetch(pause: .zero)
        #expect(u.queries.isEmpty)
        await p.finish()
        #expect(await p.resolver.usage().fresh == 5)
        _ = try await p.resolver.flush("disk0.example")
        await p.resolver.prefetch(pause: .zero)
        #expect(u.queries.count == 1)
    }

    /// 空位留给最常用的，不看谁先回答；它失败时由下一个补上。
    @Test(arguments: [false, true]) func lastSlotGoesToTheMostFrequent(fails: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), now = Date()
        defer { try? FileManager.default.removeItem(at: dir) }
        var history = UsageHistory()
        for i in 0..<4 { history.restore(CacheKey(try question("p\(i).example")), .init(score: Double(20 - i), updated: now)) }
        try store.saveHistory(group: "shared", history)
        let u = try FakeUpstream { q, _ in
            guard q.questions[0].name.description == "p0.example" else { return reply(q) }
            if fails { return q.errorResponse(RCode.servFail) }
            Thread.sleep(forTimeInterval: 0.1)
            return reply(q)
        }
        let r = try resolver(u, { $0.cacheCapacity = 2; $0.minimumTTL = 3600 }, directory: dir)
        _ = await r.answer(try question("real.example"))
        await r.prefetch(pause: .zero)
        #expect(u.queries.dropFirst().map { $0.questions[0].name.description } == (fails ? ["p0.example", "p1.example"] : ["p0.example"]))
        #expect(r.cachedAnswer(try question(fails ? "p1.example" : "p0.example")) != nil)
        #expect(r.cachedAnswer(try question("real.example")) != nil)
    }

    /// 地址先查、“不存在”后查：不管哪个先回答，结果都一样，重启后也一样。
    @Test(arguments: ["before", "during", "after"], [false, true]) func laterDenialWins(_ timing: String, manual: Bool) async throws {
        let dir = temporary(), first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
        defer { first.signal(); second.signal(); try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.a { _ = first.wait(timeout: .now() + 0.9); return reply(q) }
            _ = second.wait(timeout: .now() + 0.9)
            return SingleFamilyTests.nothing(q, rcode: RCode.nxDomain)
        }
        let r = try resolver(u, directory: dir), a = try question("race.example"), b = try question("race.example", RRType.aaaa)
        if manual {
            // 手动刷新只查已有的 AAAA。
            second.signal()
            _ = await r.answer(b)
        }
        let start = u.queries.count
        let one = Task { await r.answer(a) }
        try await waitUntil { u.queries.count == start + 1 }
        if timing == "before" { first.signal(); _ = await one.value }
        let two = Task { if manual { _ = try await r.refresh("race.example") } else { _ = await r.answer(b) } }
        // 地址已经写入时，刷新会先查 A 再查 AAAA；这里只看普通查询。
        if manual, timing == "before" { first.signal(); second.signal(); _ = try await two.value; return }
        try await waitUntil { u.queries.count == start + 2 }
        if timing == "during" { first.signal(); _ = await one.value }
        second.signal()
        _ = try await two.value
        if timing == "after" { first.signal(); _ = await one.value }
        try await r.save()
        for instance in [r, try resolver(u, directory: dir)] {
            #expect(instance.cachedAnswer(a) == nil)
            #expect(instance.cachedAnswer(b)?.rcode == RCode.nxDomain)
        }
        // 重新查询得到的地址更晚发出，之后可以并存，不会反复删除。
        first.signal()
        _ = await r.answer(a)
        #expect(r.cachedAnswer(a) != nil && r.cachedAnswer(b) != nil)
    }

    /// 地址比“不存在”晚发出时保留，即使中间写入过更早的同一种记录。
    @Test(arguments: [false, true]) func newerAddressSurvivesDenial(replacesOlder: Bool) async throws {
        let dir = temporary(), old = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        defer { old.signal(); gate.signal(); try? FileManager.default.removeItem(at: dir) }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.a {
                if replacesOlder, asked.withLock({ $0 += 1; return $0 }) == 1 { _ = old.wait(timeout: .now() + 0.9) }
                return reply(q)
            }
            _ = gate.wait(timeout: .now() + 0.9)
            return SingleFamilyTests.nothing(q, rcode: RCode.nxDomain)
        }
        let r = try resolver(u, directory: dir), a = try question("race.example"), b = try question("race.example", RRType.aaaa)
        let first = replacesOlder ? Task { await r.answer(a) } : nil
        if first != nil { try await waitUntil { u.queries.count == 1 } }
        let before = u.queries.count, denial = Task { await r.answer(b) }
        try await waitUntil { u.queries.count == before + 1 }
        if let first {
            old.signal()
            _ = await first.value
            _ = try await r.refresh("race.example")
        } else { _ = await r.answer(a) }
        gate.signal()
        _ = await denial.value
        #expect(r.cachedAnswer(a) != nil && r.cachedAnswer(b)?.rcode == RCode.nxDomain)
    }

    /// 暂停期间到达的提前刷新结果不写入，恢复得再快也一样；有客户端在等的照常保存。
    @Test(arguments: ["paused", "resumed", "joined"]) func pauseDiscardsPrefetch(_ mode: String) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["pause.example"]))
        let u = try FakeUpstream { q, _ in _ = gate.wait(timeout: .now() + 0.9); return reply(q) }
        let r = try resolver(u, directory: dir), q = try question("pause.example")
        let job = Task { await r.prefetch(pause: .zero) }
        try await waitUntil { u.queries.count == 1 }
        var client: Task<Message, Never>?
        if mode == "joined" {
            client = Task { await r.answer(q) }
            try await waitUntil { await r.usage().total.coalesced == 1 }
        }
        r.setPaused(true)
        if mode == "resumed" { r.setPaused(false) }
        gate.signal()
        await job.value
        _ = await client?.value
        r.setPaused(false)
        #expect((r.cachedAnswer(q) != nil) == (mode == "joined"))
        #expect(await r.usage().prefetched == (mode == "joined" ? 1 : 0))
        #expect(u.queries.count == 1)
    }

    /// 先返回过期结果时发出的后台更新，暂停后同样不写入；恢复后能再次更新。
    @Test func pauseDiscardsBackgroundRefresh() async throws {
        let dir = temporary(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let u = try FakeUpstream { q, _ in
            if count.withLock({ $0 += 1; return $0 }) == 2 { _ = gate.wait(timeout: .now() + 0.9) }
            return reply(q, ttl: 1)
        }
        let r = try resolver(u, { $0.minimumTTL = 1; $0.optimistic = true }, directory: dir), q = try question("stale.example")
        _ = await r.answer(q)
        try await Task.sleep(for: .milliseconds(1100))
        _ = await r.answer(q)
        try await waitUntil { u.queries.count == 2 }
        r.setPaused(true)
        gate.signal()
        try await Task.sleep(for: .milliseconds(100))
        r.setPaused(false)
        #expect(await r.usage().fresh == 0)
        _ = await r.answer(q)
        try await waitUntil { u.queries.count == 3 }
        try await waitUntil { await r.usage().fresh == 1 }
    }
}

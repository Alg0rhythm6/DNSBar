import Foundation
import Testing
import os

@testable import DNSCore

@Suite struct BoundaryTests {
    static func referral(_ q: Message) -> Message {
        var m = q.errorResponse(0)
        m.authorities = [
            Record(name: try! DNSName("example"), type: RRType.ns, ttl: 300, data: try! DNSName("ns.example").wire)
        ]
        return m
    }

    @Test(arguments: ["referral", "servfail", "nodata", "nx", "address"])
    func upstreamRace(_ kind: String) async throws {
        let fast = try FakeUpstream { q, _ in
            switch kind {
            case "referral": return Self.referral(q)
            case "servfail": return q.errorResponse(RCode.servFail)
            case "nodata": return SingleFamilyTests.nothing(q)
            case "nx": return SingleFamilyTests.nothing(q, rcode: RCode.nxDomain)
            default: return reply(q, ttl: 111)
            }
        }
        let slow = try FakeUpstream(delay: 0.12) { q, _ in reply(q, ttl: 222) }
        let pool = try UpstreamPool([fast, slow].map { try Upstream("udp://127.0.0.1:\($0.port)", timeout: 2) })
        let q = try question("race.example")
        let result = try await pool.query(q)
        if kind == "referral" || kind == "servfail" { #expect(result.answers.first?.ttl == 222) }
        if kind == "address" { #expect(result.answers.first?.ttl == 111) }
        if kind == "nx" { #expect(result.rcode == RCode.nxDomain) }
        if kind == "nodata" { #expect(result.authorities.first?.type == RRType.soa) }
        withExtendedLifetime((fast, slow)) {}
    }

    @Test(arguments: ["referral", "servfail", "positive", "empty"])
    func batchRefresh(_ kind: String) async throws {
        let dir = temporary()
        let changed = OSAllocatedUnfairLock(initialState: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            var m = SingleFamilyTests.address(q)
            guard changed.withLock({ $0 }) else { return m }
            if q.questions[0].type == RRType.aaaa {
                if kind == "referral" { return Self.referral(q) }
                if kind == "servfail" { return q.errorResponse(RCode.servFail) }
                if kind == "empty" { return q.errorResponse(0) }
            }
            m.answers[0].data[0] = 2
            return m
        }
        let r = try resolver(u, directory: dir)
        let a = try question("refresh.example")
        let b = try question("refresh.example", 28)
        for q in [a, b] { _ = await r.answer(q) }
        changed.withLock { $0 = true }
        let status = try? await r.refresh("refresh.example")
        let x = r.cachedAnswer(a)?.answers.first?.data.first
        let y = r.cachedAnswer(b)?.answers.first?.data.first
        if kind == "servfail" {
            #expect(status == nil && x == 1 && y == 1)
        } else if kind == "referral" {
            // 转介等于没有回答这一种：保留旧记录，其他类型照常更新。
            #expect(status != nil && x == 2 && y == 1)
        } else if kind == "empty" {
            #expect(x == 2 && y == nil)
        } else {
            #expect(x == 2 && y == 2)
        }
    }

    @Test(arguments: [1, 2, 3])
    func refillPermutation(_ cap: Int) throws {
        var c = Config()
        c.cacheCapacity = cap
        let policy = try SnapshotPolicy(Router(config: c, network: NetworkContext()), c)
        let now = Date()
        let old = now.addingTimeInterval(-300)
        let p = try question("paired.example")
        let n = try question("paired.example", 28)
        func missing(_ q: Message) -> CacheEntry {
            CacheEntry(message: SingleFamilyTests.nothing(q), storedAt: old, expiresAt: old.addingTimeInterval(3600))
        }
        let entries = [
            missing(try question("unpaired.example")), missing(n), CacheEntry(reply(p), minimumTTL: 3600, now: old),
        ]
        for order in [[0, 1, 2], [1, 0, 2], [0, 2, 1], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            let result = policy.merge(order.map { entries[$0] }, now: now)
            let actual = result.cache.count
            #expect(actual == min(2, cap))
            #expect(result.cache.peek(CacheKey(p)) != nil)
        }
    }

    @Test(arguments: [1, 4, 20, 110])
    func prefetchWorkingSet(_ capacity: Int) async throws {
        let dir = temporary()
        let store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        var h = UsageHistory()
        let now = Date()
        for i in 0..<110 {
            let q = try question("n\(i).example")
            h.restore(CacheKey(q), .init(score: Double(120 - i), updated: now))
        }
        try store.saveHistory(group: "shared", h)
        let u = try FakeUpstream { q, _ in reply(q) }
        let r = try resolver(u, { $0.cacheCapacity = capacity }, directory: dir)
        var counts = [Int]()
        for i in 0..<4 {
            await r.prefetch(now: now.addingTimeInterval(Double(i * 60)), pause: .zero)
            counts.append(u.queries.count)
        }
        let unique = Set(u.queries.map { $0.questions[0].name }).count
        #expect(counts == [min(100, capacity), capacity, capacity, capacity])
        #expect(unique == capacity)
        #expect(await r.usage().fresh == capacity)
    }

    @Test(arguments: [false, true])
    func simultaneousPrefetch(_ stale: Bool) async throws {
        let dir = temporary()
        let store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let q = try question("busy.example")
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["busy.example"]))
        let u = try FakeUpstream(delay: 0.21) { q, _ in reply(q, ttl: 1) }
        let r = try resolver(
            u,
            {
                $0.optimistic = true
                $0.minimumTTL = 1
            }, directory: dir)
        if stale {
            _ = await r.answer(q)
            try await Task.sleep(for: .milliseconds(1100))
        }
        let before = u.queries.count
        let task = Task { await r.prefetch(pause: .zero) }
        for _ in 0..<200 where u.queries.count == before { try await Task.sleep(for: .milliseconds(5)) }
        try #require(u.queries.count == before + 1)
        let result = await r.answer(q)
        await task.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(u.queries.count == before + 1)
        #expect(result.answers.count == 1)
    }

    @Test(arguments: [true, false])
    func joinedPrefetchSurvivesCancellation(disable: Bool) async throws {
        let dir = temporary()
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            try? FileManager.default.removeItem(at: dir)
        }
        try SnapshotStore(directory: dir).saveHistory(group: "shared", FrequentDomainsTests.history(["busy.example"]))
        let u = try FakeUpstream { q, _ in
            _ = gate.wait(timeout: .now() + 2)
            return reply(q)
        }
        let r = try resolver(u, directory: dir)
        let q = try question("busy.example")
        let job = Task { await r.prefetch(pause: .zero) }
        for _ in 0..<150 where u.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(u.queries.count == 1)
        async let response = r.answer(q)
        for _ in 0..<150 {
            if await r.usage().total.coalesced == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await r.usage().total.coalesced == 1)
        if disable {
            var c = Config()
            c.prefetch = false
            await r.update(config: c, router: Router(pool: try u.pool))
        } else {
            job.cancel()
        }
        gate.signal()
        await job.value
        #expect(await response.answers.count == 1)
        #expect(r.cachedAnswer(q)?.answers.count == 1)
        #expect(u.queries.count == 1)
    }

    @Test func referralFallback() async throws {
        let u = try FakeUpstream { q, _ in Self.referral(q) }
        let failed = try FakeUpstream { q, _ in q.errorResponse(RCode.servFail) }
        let pool = try UpstreamPool([u, failed].map { try Upstream("udp://127.0.0.1:\($0.port)", timeout: 2) })
        let result = try await pool.query(question("fallback.example"))
        #expect(result.isReferral)
        withExtendedLifetime((u, failed)) {}
    }

    @Test(arguments: [true, false])
    func snapshotPairPreservesValidation(negativeFirst: Bool) throws {
        var config = Config()
        config.minimumTTL = 60
        config.noAddressTTL = 3600
        let policy = try SnapshotPolicy(Router(config: config, network: NetworkContext()), config)
        let now = Date()
        let q = try question("verified.example", RRType.aaaa)
        var negative = SingleFamilyTests.nothing(q)
        negative.authenticData = true
        let n = CacheEntry(negative, minimumTTL: 60, now: now)
        let a = CacheEntry(reply(try question("verified.example"), ttl: 60), minimumTTL: 60, now: now)
        let result = policy.merge(negativeFirst ? [n, a] : [a, n], now: now)
        #expect(result.cache.peek(CacheKey(q))?.message.authenticData == true)
        #expect(!result.changed)
    }
}

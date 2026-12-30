import Foundation
import os
import Testing
@testable import DNSCore

@Suite struct EighteenthReviewTests {
    /// IPv4 和 IPv6 的别名指向不同的地方时，一种的地址不能用来延长另一种的“没有”。
    @Test(arguments: [true, false], [true, false])
    func aliasTargetsMustMatch(_ same: Bool, addressFirst: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            let has = q.questions[0].type == RRType.a, middle = try! DNSName("Middle.example"), end = try! DNSName(has || same ? "one.example" : "two.example")
            var m = has ? reply(q) : SingleFamilyTests.nothing(q)
            if has { m.answers[0].name = end }
            // 第一段相同，最后的目标不同；大小写不影响比较。
            m.answers = [Record(name: q.questions[0].name, type: RRType.cname, ttl: 20, data: (has ? middle : middle.lowercased).wire),
                         Record(name: middle, type: RRType.cname, ttl: 20, data: end.wire)] + m.answers
            return m
        }
        let r = try resolver(u, { $0.minimumTTL = 21600 }, directory: dir), b = try question("www.example.com", RRType.aaaa)
        for type in addressFirst ? [RRType.a, RRType.aaaa] : [RRType.aaaa, RRType.a] { _ = await r.answer(try question("www.example.com", type)) }
        try await r.save()
        for current in [r, try resolver(u, { $0.minimumTTL = 21600 }, directory: dir)] {
            let ttl = try #require(current.cachedAnswer(b)?.answers.first?.ttl)
            #expect(same ? ttl > 21000 : ttl <= 20)
        }
    }

    /// 目标不同时仍按“没有地址”的设置保存。
    @Test func mismatchedAliasUsesItsOwnSetting() throws {
        let now = Date(), a = try question("www.example.com"), b = try question("www.example.com", RRType.aaaa)
        func alias(_ target: String) throws -> Record { Record(name: a.questions[0].name, type: RRType.cname, ttl: 20, data: try DNSName(target).wire) }
        var address = reply(a), missing = SingleFamilyTests.nothing(b), c = Config()
        address.answers[0].name = try DNSName("one.example")
        address.answers.insert(try alias("one.example"), at: 0)
        missing.answers = [try alias("two.example")]
        c.noAddressTTL = 600
        let entry = CacheEntry(missing, minimumTTL: 3600, now: now)
        #expect(entry.adjusted(for: CacheEntry(address, minimumTTL: 3600, now: now), config: c, now: now)?.expiresAt == now.addingTimeInterval(600))
        // 已经按旧规则延长的，也恢复到这个时间。
        let old = CacheEntry(message: missing, storedAt: now, expiresAt: now.addingTimeInterval(3600))
        #expect(old.adjusted(for: CacheEntry(address, minimumTTL: 3600, now: now), config: c, now: now)?.expiresAt == now.addingTimeInterval(600))
    }

    /// 同时带有 SOA 和 NS 的否定回答照常缓存；只有 NS 的仍然不缓存。
    @Test(arguments: [RCode.noError, RCode.nxDomain], [true, false])
    func soaWithNameServers(_ code: UInt16, soa: Bool) async throws {
        let u = try FakeUpstream { q, _ in
            var m = SingleFamilyTests.nothing(q, ttl: 900, rcode: code)
            if !soa { m.authorities = [] }
            m.authorities += BoundaryTests.referral(q).authorities
            return m
        }
        let r = try resolver(u), q = try question("missing.example")
        for _ in 0..<2 { #expect(await r.answer(q).rcode == code) }
        #expect(u.queries.count == (soa ? 1 : 2))
        // SOA 里的 300 秒比记录的 900 秒短，以短的为准。
        if soa { #expect((290...300).contains(try #require(r.cachedAnswer(q)?.authorities.first { $0.type == RRType.soa }?.ttl))) }
    }

    /// 缩小容量后，原来的名单不再继续查。
    @Test(arguments: [true, false]) func shrinkingStopsPrefetch(_ shrink: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history((0..<12).map { "n\($0).example" }))
        let u = try FakeUpstream { q, _ in reply(q) }, router = Router(pool: try u.pool)
        var c = Config()
        c.cacheCapacity = 12
        let r = Resolver(config: c, router: router, store: store), job = Task { await r.prefetch(pause: .milliseconds(300)) }
        for _ in 0..<200 where u.queries.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        if shrink { c.cacheCapacity = 2 }
        await r.update(config: c, router: router)
        await job.value
        #expect(u.queries.count == (shrink ? 4 : 12))
    }

    /// 缓存已满时不加入新的，也不去查；已有的照常更新，正在用的不会被挤掉。
    @Test func fullCacheAcceptsNoPrefetch() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["old.example", "hot.example"]))
        let u = try FakeUpstream { q, _ in reply(q) }, r = try resolver(u, { $0.cacheCapacity = 2; $0.minimumTTL = 3600 }, directory: dir)
        let used = ["hot.example", "other.example"]
        for name in used { _ = await r.answer(try question(name)) }
        for _ in 0..<5 { await r.prefetch(pause: .zero) }
        #expect(u.queries.count == 2)
        for name in used { #expect(r.cachedAnswer(try question(name)) != nil) }
        // 快过期时，已有的那条仍然提前更新。
        await r.prefetch(now: Date().addingTimeInterval(3590), pause: .zero)
        #expect(u.queries.map { $0.questions[0].name.description } == used + ["hot.example"])
    }

    /// 查询期间才变满的，结果不加入。
    @Test func cacheFilledWhileWaiting() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["old.example"]))
        // 第一次不回答提前刷新，等 1 秒后重发时才回答，这时缓存已被真实查询占满。
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let u = try FakeUpstream { q, _ in
            if q.questions[0].name.description == "old.example", asked.withLock({ $0 += 1; return $0 }) == 1 { return nil }
            return reply(q)
        }
        let r = try resolver(u, { $0.cacheCapacity = 1; $0.minimumTTL = 3600 }, directory: dir), job = Task { await r.prefetch(pause: .zero) }
        for _ in 0..<400 where asked.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        _ = await r.answer(try question("hot.example"))
        await job.value
        #expect(asked.withLock { $0 } == 2)
        #expect(r.cachedAnswer(try question("hot.example")) != nil)
        #expect(r.cachedAnswer(try question("old.example")) == nil)
        #expect(await r.usage().prefetched == 0)
    }

    /// 已经不能用的记录占着位置时，先腾出来再加入。
    @Test func expiredEntriesMakeRoom() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["old.example"]))
        let u = try FakeUpstream { q, _ in reply(q, ttl: 1) }, r = try resolver(u, { $0.cacheCapacity = 1; $0.minimumTTL = 1; $0.optimistic = false }, directory: dir)
        _ = await r.answer(try question("gone.example"))
        await r.prefetch(pause: .zero)
        #expect(u.queries.count == 1)
        try await Task.sleep(for: .seconds(1.1))
        await r.prefetch(pause: .zero)
        #expect(u.queries.count == 2)
    }

    /// 上游对提前刷新报错或没有结果时，隔几分钟再试，不会每分钟都问。
    @Test(arguments: [RCode.servFail, RCode.refused, RCode.nxDomain, RCode.noError]) func failedPrefetchWaits(_ code: UInt16) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), now = Date()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["bad.example"]))
        let u = try FakeUpstream { q, _ in [RCode.noError, RCode.nxDomain].contains(code) ? SingleFamilyTests.nothing(q, rcode: code) : q.errorResponse(code) }
        let r = try resolver(u, directory: dir)
        for minute in 0..<4 { await r.prefetch(now: now.addingTimeInterval(Double(minute) * 60), pause: .zero) }
        #expect(u.queries.count == 1)
    }

    /// 旧设置里的容量太小时改用最小值，其他设置不丢；新保存的必须在范围内。
    @Test func capacityHasMinimum() throws {
        let dir = temporary(), file = dir.appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{\"cacheCapacity\": 20, \"minimumTTL\": 777}".utf8).write(to: file)
        let old = try Config.load(file)
        #expect(old.cacheCapacity == 1000 && old.minimumTTL == 777)
        for (value, valid) in [(999, false), (1000, true), (1_000_000, true), (1_000_001, false), (0, false)] {
            var c = Config()
            c.cacheCapacity = value
            #expect(((try? c.validate()) != nil) == valid)
        }
        #expect(UsageHistory.refreshLimit * 2 <= Config.capacityRange.lowerBound)
    }
}

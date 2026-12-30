import Foundation
import Testing
@testable import DNSCore

@Suite struct CacheRegressionTests {
    /// “没有地址”的设置不能覆盖单地址族的配对期限。
    @Test(arguments: [RRType.a, RRType.aaaa], [true, false])
    func pairedLimit(_ type: UInt16, _ addressFirst: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let upstream = try FakeUpstream { q, _ in
            q.questions[0].type == type ? SingleFamilyTests.address(q) : SingleFamilyTests.nothing(q, ttl: 15)
        }
        var c = Config()
        c.minimumTTL = 120; c.noAddressTTL = 600
        let router = try Router(pool: upstream.pool), r = Resolver(config: c, router: router, store: store)
        let a = try question("host.example", type), b = try question("host.example", type == RRType.a ? RRType.aaaa : RRType.a)
        for q in addressFirst ? [a, b] : [b, a] { _ = await r.answer(q) }
        try await r.save()
        for instance in [r, Resolver(config: c, router: router, store: store)] {
            let pos = try #require(instance.cachedAnswer(a)?.answers.first?.ttl)
            let neg = try #require(instance.cachedAnswer(b)?.authorities.first?.ttl)
            #expect(neg > 110 && neg <= pos + 1)
        }
    }

    @Test(arguments: [false, true]) func evictionEndsExtension(_ shrink: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in q.questions[0].type == RRType.a ? reply(q) : SingleFamilyTests.nothing(q) }
        var c = SingleFamilyTests.sixHours
        c.cacheCapacity = 2
        let router = try Router(pool: u.pool), r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir))
        let a = try question("host.example"), b = try question("host.example", RRType.aaaa)
        _ = await r.answer(a)
        _ = await r.answer(b)
        try #require((r.cachedAnswer(b)?.authorities.first?.ttl ?? 0) > 21000)
        if shrink {
            c.cacheCapacity = 1
            await r.update(config: c, router: router)
        } else {
            _ = await r.answer(try question("other.example"))
        }
        #expect(r.cachedAnswer(a) == nil)
        #expect(try #require(r.cachedAnswer(b)?.authorities.first?.ttl) <= 180)
    }

    @Test func shrinkReusesSlotFreedByExpiredPartner() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }
        let router = try Router(pool: u.pool)
        var c = Config()
        c.cacheCapacity = 3
        let old = Date().addingTimeInterval(-300)
        let a = try question("host.example"), b = try question("host.example", RRType.aaaa)
        let keep = try question("keep.example")
        let positive = CacheEntry(reply(a), minimumTTL: 3600, now: old)
        let negative = CacheEntry(message: SingleFamilyTests.nothing(b), storedAt: old, expiresAt: positive.expiresAt)
        try store.save(group: router.group, identity: "ttl=3600\n" + router.identity,
                       entries: [positive, CacheEntry(reply(keep), minimumTTL: 3600), negative])
        let r = Resolver(config: c, router: router, store: store)
        try #require(await r.usage().fresh == 3)
        c.cacheCapacity = 1
        await r.update(config: c, router: router)
        #expect(r.cachedAnswer(keep) != nil)
        #expect(r.cachedAnswer(a) == nil && r.cachedAnswer(b) == nil)
    }

    @Test(arguments: [RCode.noError, RCode.nxDomain])
    func onlySOAIsExtended(_ code: UInt16) throws {
        let t = Date(), q = try question("host.example")
        var m = SingleFamilyTests.nothing(q, ttl: 30, rcode: code)
        let name = try DNSName("ns.example")
        m.additionals = [0, 5, 25].map { Record(name: name, type: RRType.a, ttl: $0, data: [192, 0, 2, 3]) }
        var c = Config()
        c.noAddressTTL = 600; c.nxDomainTTL = 600
        let e = CacheEntry(m, minimumTTL: 3600, now: t)
        let extended = try #require(e.adjusted(for: nil, config: c, now: t))
        let result = extended.response(to: q, now: t.addingTimeInterval(10))
        #expect(result.authorities.first?.ttl == 590)
        #expect(result.additionals.map(\.ttl) == [15])
    }

    /// 很多网站先指向别名再给出地址，“没有”的那一种同样延长；客户端看到的别名 TTL 也不会变成 0。
    @Test func aliasesAreExtendedToo() throws {
        let t = Date(), a = try question("host.example"), b = try question("host.example", RRType.aaaa), https = try question("host.example", 65)
        let target = try DNSName("edge.example")
        let alias = Record(name: a.questions[0].name, type: RRType.cname, ttl: 20, data: target.wire)
        var c = Config()
        c.noAddressTTL = 600; c.noRecordTTL = 1800; c.nxDomainTTL = 300
        func missing(_ q: Message, _ code: UInt16 = 0) -> CacheEntry {
            var m = SingleFamilyTests.nothing(q, rcode: code)
            m.answers = [alias]
            return CacheEntry(m, minimumTTL: 3600, now: t)
        }
        func lifetime(_ entry: CacheEntry, _ config: Config, with partner: CacheEntry? = nil) -> Double {
            (entry.adjusted(for: partner, config: config, now: t) ?? entry).expiresAt.timeIntervalSince(t)
        }
        var positive = reply(a)
        positive.answers[0].name = target
        positive.answers.insert(alias, at: 0)
        let address = CacheEntry(positive, minimumTTL: 3600, now: t)
        #expect(lifetime(missing(b), c, with: address) == 3600)
        #expect(lifetime(missing(b), c) == 600)
        #expect(lifetime(missing(https), c) == 1800)
        #expect(lifetime(missing(b, RCode.nxDomain), c) == 300)
        // 没有设置时按上游给的时间，也就是别名的 20 秒。
        #expect(lifetime(missing(b), Config()) == 20)
        let extended = try #require(missing(b).adjusted(for: address, config: c, now: t))
        let result = extended.response(to: b, now: t.addingTimeInterval(100))
        #expect(result.answers.map(\.ttl) == [3500] && result.authorities.first?.ttl == 3500)
    }

    /// 经过真实的查询、保存和重启，两种地址先查到哪一种都一样。
    @Test(arguments: [true, false]) func aliasedSiteSurvivesRestart(_ addressFirst: Bool) async throws {
        let target = try DNSName("edge.example"), dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            let has = q.questions[0].type == RRType.a
            var m = has ? reply(q) : SingleFamilyTests.nothing(q)
            if has { m.answers[0].name = target }
            m.answers.insert(Record(name: q.questions[0].name, type: RRType.cname, ttl: 20, data: target.wire), at: 0)
            return m
        }
        let r = try resolver(u, { $0.minimumTTL = 21600 }, directory: dir), types = addressFirst ? [RRType.a, RRType.aaaa] : [RRType.aaaa, RRType.a]
        for type in types { _ = await r.answer(try question("www.example.com", type)) }
        try await r.save()
        for current in [r, try resolver(u, { $0.minimumTTL = 21600 }, directory: dir)] {
            let ttl = try #require(current.cachedAnswer(try question("www.example.com", RRType.aaaa))?.answers.first?.ttl)
            #expect(ttl > 21000)
        }
        #expect(u.queries.count == 2)
    }

    /// 一种类型只得到转介时，其他类型照常更新，它自己的旧记录保留。
    @Test func referralDoesNotBlockRefresh() async throws {
        let later = Counter()
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.a { return reply(q, ttl: later.value == 0 ? 7000 : 9000) }
            return later.value == 0 ? SingleFamilyTests.address(q, ttl: 7000) : BoundaryTests.referral(q)
        }
        let r = try resolver(u), a = try question("host.example"), b = try question("host.example", RRType.aaaa)
        for q in [a, b] { _ = await r.answer(q) }
        later.add()
        _ = try await r.refresh("host.example")
        #expect(try #require(r.cachedAnswer(a)?.answers.first?.ttl) > 8000)
        #expect((6000...7000).contains(try #require(r.cachedAnswer(b)?.answers.first?.ttl)))
    }

    /// 旧快照里延长过的否定记录，按新设置过期后要把容量留给下一条。
    @Test(arguments: ["startup", "switch", "merge"])
    func refillAfterShortening(_ mode: String) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }
        var c = FrequentDomainsTests.config(u)
        c.cacheCapacity = 1
        let a = try FrequentDomainsTests.router(c, "Office", u), b = try FrequentDomainsTests.router(c, "Lab", u)
        let old = Date().addingTimeInterval(-300)
        let n = try question("negative.example"), p = try question("positive.example")
        let extended = CacheEntry(message: SingleFamilyTests.nothing(n), storedAt: old, expiresAt: old.addingTimeInterval(3600))
        let id = "ttl=3600\n" + a.identity
        try store.save(group: a.group, identity: id, entries: [extended, CacheEntry(reply(p), minimumTTL: 3600)])
        if mode == "merge" {
            let snapshot = SnapshotDisk.Snapshot(identity: id, entries: [], changes: SnapshotChanges(), policy: SnapshotPolicy(a, c))
            try await SnapshotDisk(store).save(group: a.group, snapshot: snapshot, order: 1)
        }
        let r = Resolver(config: c, router: mode == "switch" ? b : a, store: store)
        if mode == "switch" { await r.update(config: c, router: a) }
        #expect(r.cachedAnswer(n) == nil)
        #expect(r.cachedAnswer(p) != nil)
        try await r.save()
        #expect(try store.load(group: a.group, identity: id).map { CacheKey($0.message) } == [CacheKey(p)])
    }

    @Test(arguments: [false, true]) func savedPartnerMayFollowNegative(_ aliased: Bool) throws {
        let now = Date(), old = now.addingTimeInterval(-300)
        let a = try question("host.example"), b = try question("host.example", RRType.aaaa)
        var address = reply(a), missing = SingleFamilyTests.nothing(b)
        if aliased {
            let edge = try DNSName("edge.example"), alias = Record(name: b.questions[0].name, type: RRType.cname, ttl: 20, data: edge.wire)
            address.answers[0].name = edge
            address.answers.insert(alias, at: 0)
            missing.answers = [alias]
        }
        let positive = CacheEntry(address, minimumTTL: 3600, now: old)
        let negative = CacheEntry(message: missing, storedAt: old, expiresAt: old.addingTimeInterval(3600))
        let policy = try SnapshotPolicy(Router(config: Config(), network: NetworkContext()), Config())
        let result = policy.merge([negative, positive], now: now)
        #expect(result.cache.count == 2)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

import Foundation
import Testing
@testable import DNSCore

/// 只有 IPv4 或只有 IPv6 的域名，“没有地址”的那一条按最小 TTL 保存。
@Suite struct SingleFamilyTests {
    static func nothing(_ q: Message, ttl: UInt32 = 180, rcode: UInt16 = 0) -> Message {
        var m = q.errorResponse(rcode)
        let zone = try! DNSName("example")
        m.authorities = [Record(name: zone, type: RRType.soa, ttl: ttl, data: zone.wire + zone.wire + Array(repeating: 0, count: 18) + [1, 44])]
        return m
    }
    static func address(_ q: Message, ttl: UInt32 = 60) -> Message {
        var m = q.errorResponse(0)
        m.answers = [Record(name: q.questions[0].name, type: q.questions[0].type, ttl: ttl, data: q.questions[0].type == RRType.mx ? [0, 5] + q.questions[0].name.wire : Array(repeating: 1, count: q.questions[0].type == RRType.a ? 4 : 16))]
        return m
    }
    static let sixHours: Config = { var c = Config(); c.minimumTTL = 21600; return c }()
    /// 可以随时改变的上游回答。
    final class Zone: @unchecked Sendable {
        private let lock = NSLock()
        private var kinds: [UInt16: String]
        init(_ kinds: [UInt16: String]) { self.kinds = kinds }
        func set(_ type: UInt16, _ kind: String) { lock.withLock { kinds[type] = kind } }
        func answer(_ q: Message) -> Message {
            switch lock.withLock({ kinds[q.questions[0].type] ?? "none" }) {
            case "yes": address(q)
            case "nx": nothing(q, rcode: RCode.nxDomain)
            case "bare": q.errorResponse(0)
            case "fail": q.errorResponse(RCode.servFail)
            default: nothing(q)
            }
        }
    }
    /// 剩余秒数；没有缓存时为 nil。
    private func left(_ r: Resolver, _ type: UInt16) async throws -> Int? {
        let text = try await r.show("host.example"), label = RRType.text(type) + " "
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix(label) }) else { return nil }
        return line.split(whereSeparator: { !$0.isNumber }).last.flatMap { Int($0) }
    }
    private func setUp(_ kinds: [UInt16: String], _ order: [UInt16], dnssec: Bool = false) async throws -> (Resolver, Zone, FakeUpstream, URL) {
        let zone = Zone(kinds), u = try FakeUpstream { q, _ in zone.answer(q) }, dir = temporary()
        let r = try resolver(u, { $0.minimumTTL = 21600 }, directory: dir)
        for type in order {
            var q = try question("host.example", type)
            if dnssec { q.edns = EDNS(dnssecOK: true) }
            _ = await r.answer(q)
        }
        return (r, zone, u, dir)
    }

    /// 哪一种先查到都一样。
    @Test(arguments: [(RRType.a, RRType.aaaa), (RRType.aaaa, RRType.a)], [true, false])
    func missingFamilyIsKept(_ types: (UInt16, UInt16), addressFirst: Bool) async throws {
        let (has, lacks) = types
        let (r, _, u, dir) = try await setUp([has: "yes"], addressFirst ? [has, lacks] : [lacks, has])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try #require(try await left(r, lacks)) > 21000)
        #expect(await r.answer(try question("host.example", lacks)).rcode == 0 && u.queries.count == 2)
        // 重启后仍然有效。
        try await r.save()
        let restarted = try resolver(u, { $0.minimumTTL = 21600 }, directory: dir)
        #expect(try #require(try await left(restarted, lacks)) > 21000)
    }

    /// 两种都没有、域名不存在、其他类型、带签名的查询，都不延长。
    @Test(arguments: [([1: "none"], [1, 28], false), ([1: "yes", 28: "nx"], [1, 28], false), ([1: "yes"], [1, 16], false), ([1: "yes"], [1, 28], true)] as [([UInt16: String], [UInt16], Bool)])
    func otherAnswersAreNot(_ kinds: [UInt16: String], _ order: [UInt16], dnssec: Bool) async throws {
        let (r, _, _, dir) = try await setUp(kinds, order, dnssec: dnssec)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try #require(try await left(r, order[1])) <= 180)
    }

    /// 上游没有给出有效期的不能保存。
    @Test func answersWithoutLifetimeStayUncached() async throws {
        let (r, _, _, dir) = try await setUp([1: "yes", 28: "bare"], [1, 28])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try await left(r, RRType.aaaa) == nil)
    }

    /// 地址没有了，延长随即取消，否则新加的另一种地址会很久用不上。
    @Test(arguments: ["none", "nx", "bare"]) func losingTheAddressEndsIt(_ kind: String) async throws {
        let zone = Zone([RRType.a: "yes"]), u = try FakeUpstream { q, _ in zone.answer(q) }, dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 只有 A 是常用记录，提前刷新时不会重查 AAAA。
        var history = UsageHistory()
        history.restore(CacheKey(try question("host.example")), .init(score: 9, updated: Date()))
        try store.saveHistory(group: "shared", history)
        let r = try resolver(u, { $0.minimumTTL = 21600 }, directory: dir)
        for type in [RRType.aaaa, RRType.a] { _ = await r.answer(try question("host.example", type)) }
        try #require(try #require(try await left(r, RRType.aaaa)) > 21000)
        zone.set(RRType.a, kind)
        await r.prefetch(now: Date().addingTimeInterval(21590), pause: .zero)
        try #require(u.queries.map { $0.questions[0].type } == [RRType.aaaa, RRType.a, RRType.a])
        #expect(try #require(try await left(r, RRType.aaaa)) <= 180)
    }

    @Test func adjustmentRules() throws {
        let now = Date(), a = try question("host.example"), aaaa = try question("host.example", RRType.aaaa)
        var signed = Self.nothing(aaaa)
        signed.authenticData = true
        let entry = CacheEntry(signed, minimumTTL: 21600, now: now)
        func partner(_ ttl: UInt32, exact: Bool = false, at date: Date? = nil) -> CacheEntry { CacheEntry(Self.address(a, ttl: ttl), minimumTTL: 1, isExact: exact, now: date ?? now) }
        // 不超过地址的有效期，也不缩短上游给的有效期。
        #expect(entry.adjusted(for: partner(1000), config: Self.sixHours, now: now)?.expiresAt == now.addingTimeInterval(1000))
        #expect(entry.adjusted(for: partner(90000), config: Self.sixHours, now: now)?.expiresAt == now.addingTimeInterval(21600))
        #expect(entry.adjusted(for: partner(60), config: Self.sixHours, now: now) == nil)
        #expect(entry.adjusted(for: partner(1000, exact: true), config: Self.sixHours, now: now) == nil)
        #expect(entry.adjusted(for: partner(5, at: now.addingTimeInterval(-10)), config: Self.sixHours, now: now) == nil)
        // 已经过期的不会重新有效。
        #expect(entry.adjusted(for: partner(90000), config: Self.sixHours, now: now.addingTimeInterval(181)) == nil)
        let extended = try #require(entry.adjusted(for: partner(90000), config: Self.sixHours, now: now))
        var asks = aaaa
        asks.authenticData = true
        #expect(entry.response(to: asks, now: now).authenticData && !extended.response(to: asks, now: now).authenticData)
        // 原 TTL 过后仍给出有效的剩余时间。
        #expect(extended.response(to: aaaa, now: now.addingTimeInterval(600)).authorities.first?.ttl == 21000)
        #expect(entry.response(to: aaaa, now: now.addingTimeInterval(100)).authorities.first?.ttl == 80)
        // 地址失效：恢复上游给的有效期，已经超过的就过期。
        #expect(extended.adjusted(for: nil, config: Self.sixHours, now: now.addingTimeInterval(10))?.expiresAt == now.addingTimeInterval(180))
        #expect(extended.adjusted(for: nil, config: Self.sixHours, now: now.addingTimeInterval(600))?.isFresh(now.addingTimeInterval(600)) == false)
    }

    /// 三项设置各管一种，互不影响；上游给得更长时不缩短。
    @Test(arguments: [("A none", 600), ("TXT none", 3600), ("A nx", 300), ("TXT nx", 300), ("DS none", 180), ("DO none", 180)])
    func negativeSettings(_ kind: String, _ expected: Double) throws {
        let now = Date(), parts = kind.split(separator: " ")
        var c = Self.sixHours
        c.noAddressTTL = 600; c.noRecordTTL = 3600; c.nxDomainTTL = 300
        var q = try question("host.example", ["A": 1, "TXT": 16, "DS": 43, "DO": 1][String(parts[0])]!)
        if parts[0] == "DO" { q.edns = EDNS(dnssecOK: true) }
        let rcode = parts[1] == "nx" ? RCode.nxDomain : 0
        func expiry(_ ttl: UInt32, _ config: Config) -> Double {
            let entry = CacheEntry(Self.nothing(q, ttl: ttl, rcode: rcode), minimumTTL: 21600, now: now)
            return (entry.adjusted(for: nil, config: config, now: now) ?? entry).expiresAt.timeIntervalSince(now)
        }
        #expect(abs(expiry(180, c) - expected) < 0.01)
        #expect(abs(expiry(180, Self.sixHours) - 180) < 0.01)
        c.noAddressTTL = 60; c.noRecordTTL = 60; c.nxDomainTTL = 60
        #expect(abs(expiry(180, c) - 180) < 0.01)
    }

    /// 改设置后已有的记录马上按新的时间，有结果的不受影响；重启后也按当时的设置。
    @Test func changingSettingsAppliesToExistingEntries() async throws {
        let zone = Zone([RRType.a: "nx", RRType.aaaa: "none", RRType.mx: "yes"]), u = try FakeUpstream { q, _ in zone.answer(q) }, dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = Self.sixHours
        c.prefetch = false
        let router = Router(pool: try u.pool), r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir)), types = [RRType.a, RRType.txt, RRType.mx]
        for type in types { _ = await r.answer(try question("host.example", type)) }
        func lifetimes(_ r: Resolver) async throws -> [Int] {
            var all: [Int] = []
            for type in types { all.append(try #require(try await left(r, type))) }
            return all
        }
        func close(_ found: [Int], _ wanted: [Int]) -> Bool { zip(found, wanted).allSatisfy { (0...10).contains($1 - $0) } }
        #expect(close(try await lifetimes(r), [180, 180, 21600]))
        c.nxDomainTTL = 900; c.noRecordTTL = 3600
        await r.update(config: c, router: router)
        #expect(close(try await lifetimes(r), [900, 3600, 21600]))
        try await r.save()
        #expect(close(try await lifetimes(Resolver(config: c, router: router, store: SnapshotStore(directory: dir))), [900, 3600, 21600]))
        // 用默认设置重启：恢复上游给的时间。
        var original = c
        original.nxDomainTTL = 0; original.noRecordTTL = 0
        #expect(close(try await lifetimes(Resolver(config: original, router: router, store: SnapshotStore(directory: dir))), [180, 180, 21600]))
        await r.update(config: original, router: router)
        #expect(close(try await lifetimes(r), [180, 180, 21600]))
        // 期间没有再问上游。
        #expect(u.queries.count == 3)
    }

    @Test func settingsAreValidatedAndDefaultToUpstream() throws {
        let old = try Config.decode(Data("{\"minimumTTL\": 600}".utf8))
        #expect(old.negativeTTLs == [0, 0, 0] && old.minimumTTL == 600)
        for path in [\Config.noAddressTTL, \Config.noRecordTTL, \Config.nxDomainTTL] {
            for (value, valid) in [(0, true), (86400, true), (86401, false), (-1, false)] {
                var c = Config()
                c[keyPath: path] = value
                if valid { #expect(throws: Never.self) { try c.validate() } } else { #expect(throws: DNSError.self) { try c.validate() } }
            }
        }
    }

    /// 在别的网络时改了设置，切回来后原来网络的缓存也按新设置。
    @Test func changedSettingsApplyAfterSwitchingBack() async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in Self.nothing(q) }, dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = FrequentDomainsTests.config(open)
        c.noRecordTTL = 3600
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Office", local), store: SnapshotStore(directory: dir)), q = try question("hr.corp.example", RRType.txt)
        _ = await r.answer(q)
        func seconds() async throws -> Int { try #require(try await r.show("hr.corp.example").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.first) }
        #expect(try await seconds() > 3500)
        await r.update(config: c, router: try FrequentDomainsTests.router(c, "Cafe", local))
        c.noRecordTTL = 0
        await r.update(config: c, router: try FrequentDomainsTests.router(c, "Cafe", local))
        await r.update(config: c, router: try FrequentDomainsTests.router(c, "Office", local))
        #expect((1...180).contains(try await seconds()) && local.queries.count == 1)
    }
}

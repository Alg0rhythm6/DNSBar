import Foundation
import Testing
import Localization
@testable import DNSCore

@Suite struct EleventhReviewTests {
    @Test(arguments: [32, 33, 100]) func pointerDepth(_ depth: Int) throws {
        let q = try question("example")
        var m = q.errorResponse(0)
        var original = m.encoded()
        original[7] = UInt8(depth)
        for n in 1...depth {
            let owner = try DNSName(String(repeating: "x.", count: n) + "example")
            original += owner.wire + [0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1]
            m.answers.append(Record(name: owner, type: RRType.a, ttl: 60, data: [192, 0, 2, 1]))
        }
        try #require(try Message(original) == m)
        #expect(try Message(m.encoded()) == m)
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = CacheEntry(message: m, storedAt: Date(), expiresAt: Date().addingTimeInterval(60))
        try store.save(group: "test", identity: "test", entries: [entry])
        #expect(try store.load(group: "test", identity: "test").first?.message == m)
    }

    @Test(arguments: [true, false]) func profileReuse(_ reuse: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }
        let old = try FakeUpstream { q, _ in reply(q) }
        let new = try FakeUpstream { q, _ in reply(q) }
        var c = FrequentDomainsTests.config(open)
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Office", old), store: SnapshotStore(directory: dir))
        let now = Date()
        for i in [3.0,2,1] {
            _ = await r.answer(try question("hr.corp.example"))
            await r.recordUses(now: now.addingTimeInterval(-3600 * i))
        }
        let previous = c.profiles[0].id
        c.profiles = [WifiProfile(name: reuse ? "Office" : "Other", ssid: "OtherNet", domains: ["corp.example"])]
        try c.validate()
        try #require(previous != c.profiles[0].id)
        await r.update(config: c, router: try FrequentDomainsTests.router(c, "OtherNet", new))
        await r.prefetch(now: now, pause: .zero)
        #expect(open.queries.isEmpty)
        let sent = FrequentDomainsTests.asked(new)
        #expect(sent.isEmpty)
    }

    @Test(arguments: [1, 2]) func capacity(_ limit: Int) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let upstream = try FakeUpstream { q, _ in
            var a = reply(q)
            if q.questions[0].type == RRType.aaaa {
                a.answers[0].type = RRType.aaaa
                a.answers[0].data = Array(repeating: 0, count: 15) + [1]
            }
            return a
        }
        var c = Config()
        // 设置里不允许这么小，这里只为容易填满。
        c.cacheCapacity = limit
        let r = Resolver(config: c, router: try Router(pool: upstream.pool), store: SnapshotStore(directory: dir))
        let result = try await r.refresh("www.example")
        let kept = await r.usage().fresh
        #expect(kept == limit)
        #expect(result.contains(tr("\(limit) 条", limit == 1 ? "1 cache entry" : "2 cache entries")))
    }

    @Test func internationalNames() throws {
        #expect(try DNSName("例子.测试.") == DNSName("xn--fsqu00a.xn--0zwm56d"))
        #expect(try DNSName("bücher.de") == DNSName("xn--bcher-kva.de"))
        #expect(try DNSName("_service._tcp.example").labelCount == 3)
        for input in ["例子.测试/path", "例子.测试@other.example", "example.org:53", "example.org?x", "例子.测试#fragment"] {
            #expect(throws: DNSError.self) { try DNSName(input) }
        }
    }

    @Test func recreatedProfileDoesNotRestoreSnapshot() async throws {
        let dir = temporary(), upstream = try FakeUpstream { q, _ in reply(q) }
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(directory: dir)
        var c = FrequentDomainsTests.config(upstream)
        let old = try FrequentDomainsTests.router(c, "Office", upstream)
        let r = Resolver(config: c, router: old, store: store)
        _ = await r.answer(try question("hr.corp.example"))
        try await r.save()
        #expect(await Resolver(config: c, router: old, store: store).usage().fresh == 1)

        c.profiles[0].id = UUID()
        let replacement = try FrequentDomainsTests.router(c, "Office", upstream)
        #expect(await Resolver(config: c, router: replacement, store: store).usage().fresh == 0)
        await r.update(config: c, router: replacement)
        #expect(await r.usage().fresh == 0)
    }

    @Test func renameAndRestart() async throws {
        let dir = temporary(), upstream = try FakeUpstream { q, _ in reply(q) }
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(directory: dir)
        var c = FrequentDomainsTests.config(upstream)
        let office = try FrequentDomainsTests.router(c, "Office", upstream)
        try store.saveHistory(group: "internal:" + office.group, FrequentDomainsTests.history(["legacy.corp.example"]))
        try store.saveHistory(group: "internal:" + office.historyGroup, FrequentDomainsTests.history(["current.corp.example"]))
        let initial = Resolver(config: c, router: office, store: store)
        #expect(await initial.usage().frequentDomains == 1)
        c.profiles[0].name = "Renamed"
        let loaded = try Config.decode(JSONEncoder().encode(c))
        let router = try FrequentDomainsTests.router(loaded, "Office", upstream)
        let r = Resolver(config: loaded, router: router, store: store)
        await r.prefetch(pause: .zero)
        #expect(FrequentDomainsTests.asked(upstream) == ["current.corp.example"])
        c.profiles[1].id = c.profiles[0].id
        #expect(throws: DNSError.self) { try c.validate() }
    }
}

import Foundation
import Testing
@testable import DNSCore

@Suite struct TwelfthReviewTests {
    @Test(arguments: [false, true]) func renameFlush(_ rename: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q,_ in reply(q) }
        var c = FrequentDomainsTests.config(u)
        let a = try FrequentDomainsTests.router(c,"Office",u)
        let r = Resolver(config:c,router:a,store:store)
        let q = try question("hr.corp.example")
        _ = await r.answer(q)
        try await r.save()
        if rename { c.profiles[0].name = "Renamed" }
        let b = try FrequentDomainsTests.router(c,"Office",u)
        await r.update(config:c,router:b)
        _ = await r.answer(q)
        _ = try await r.flushAll()
        try #require(r.cachedAnswer(q) == nil)
        c.profiles[0].name = "Office"
        await r.update(config:c,router:a)
        let hit = r.cachedAnswer(q) != nil
        #expect(!hit)
    }

    @Test(arguments: [false, true]) func editedNetwork(_ edit: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try FakeUpstream { q,_ in reply(q) }, b = try FakeUpstream { q,_ in reply(q) }
        let open = try FakeUpstream { q,_ in reply(q) }
        var c = FrequentDomainsTests.config(open)
        let r = Resolver(config:c,router:try FrequentDomainsTests.router(c,"Office",a),store:store)
        let now = Date()
        for h in [3.0,2,1] {
            _ = await r.answer(try question("hr.corp.example"))
            await r.recordUses(now:now.addingTimeInterval(-h*3600))
        }
        await r.update(config:c,router:try FrequentDomainsTests.router(c,"NewSite",b))
        try #require(b.queries.isEmpty)
        if edit { c.profiles[0].ssid = "NewSite" }
        else { c.profiles[0] = WifiProfile(name:"Office",ssid:"NewSite",domains:["corp.example"]) }
        try c.validate()
        await r.update(config:c,router:try FrequentDomainsTests.router(c,"NewSite",b))
        await r.prefetch(now:now,pause:.zero)
        let sent = FrequentDomainsTests.asked(b)
        #expect(sent.isEmpty)
        #expect(open.queries.isEmpty)
    }

    @Test(arguments: [0, 1000], [31, 32]) func deepAfterBoundary(_ padding: Int, _ depth: Int) async throws {
        let q = try question("host.example")
        var raw = q.errorResponse(0).encoded()
        let count = 1 + depth + padding + 800
        raw[6] = UInt8(count >> 8); raw[7] = UInt8(count & 255)
        func append(_ name: [UInt8], _ n: Int) {
            raw += name
            raw += [0,1,0,1,0,0,0,60,0,4,192,0,UInt8(n >> 8),UInt8(n & 255)]
        }
        var offset = 0
        append([192,12],padding)
        for i in 1...depth {
            offset = raw.count
            append(try DNSName(String(repeating:"x.",count:i)+"example").wire,0)
        }
        for i in 0..<padding { append([192,12],i) }
        for i in 1...800 { append([192 | UInt8(offset >> 8), UInt8(offset & 255)],i) }
        let m = try Message(raw), encoded = m.encoded()
        try #require(raw.count <= 65535)
        try #require(try Message(encoded) == m)
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        let u = try FakeUpstream { q,_ in reply(q) }, router = Router(pool:try u.pool)
        try store.save(group:router.group,identity:"ttl=3600\n"+router.identity,entries:[CacheEntry(m,minimumTTL:1)])
        let r = Resolver(config:Config(),router:router,store:store)
        let result = await DNSServer.reply(r,q.encoded(),udp:false)
        let tcp = try Message(#require(result))
        try #require(u.queries.isEmpty)
        try #require(r.cachedAnswer(q)?.answers.count == count)
        #expect(!tcp.truncated)
    }

    /// 改名后缓存继续可用，而且只有一个缓存文件。
    @Test func renameKeepsTheCache() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), u = try FakeUpstream { q, _ in reply(q) }
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.save(group: "profile:Office", identity: "old", entries: [])
        try store.save(group: "default", identity: "old", entries: [])
        var c = FrequentDomainsTests.config(u)
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Office", u), store: store), q = try question("hr.corp.example")
        // 按名称保存的旧文件已删除，其他的不动。
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["cache-default.plist"])
        _ = await r.answer(q)
        try await r.save()
        c.profiles[0].name = "Renamed"
        await r.update(config: c, router: try FrequentDomainsTests.router(c, "Office", u))
        #expect(r.cachedAnswer(q) != nil)
        try await r.save()
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("cache-id") }.count == 1)
    }

    /// 改用于别的网络后清空，再改回原来的网络：缓存和内部历史都不能重新出现。
    @Test(arguments: [false, true]) func clearingAfterMovingToAnotherNetwork(_ flush: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), u = try FakeUpstream { q, _ in reply(q) }
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = FrequentDomainsTests.config(u)
        let office = try FrequentDomainsTests.router(c, "Office", u), q = try question("hr.corp.example"), now = Date()
        let r = Resolver(config: c, router: office, store: store)
        for hour in [3.0, 2, 1] { _ = await r.answer(q); await r.recordUses(now: now.addingTimeInterval(-hour * 3600)) }
        try await r.save()
        let original = c
        c.profiles[0].ssid = "NewSite"
        await r.update(config: c, router: try FrequentDomainsTests.router(c, "NewSite", u))
        #expect(await r.usage().frequentDomains == 0)
        if flush { _ = try await r.flushAll() }
        await r.update(config: original, router: office)
        #expect(await r.usage().frequentDomains == (flush ? 0 : 1))
        if flush { #expect(r.cachedAnswer(q) == nil) }
        // 重启后也一样。
        #expect(await Resolver(config: original, router: office, store: store).usage().frequentDomains == (flush ? 0 : 1))
    }
}

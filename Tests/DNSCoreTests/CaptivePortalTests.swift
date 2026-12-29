import Foundation
import Testing
import os
@testable import DNSCore

/// Wi-Fi 登录检测域名：只问当前网络，从不缓存。
@Suite struct CaptivePortalTests {
    @Test func alwaysAsksTheNetworkAndNeverCaches() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }
        // 登录前后同一网络给出的地址不同。
        let network = try FakeUpstream { q, _ in q.questions[0].type == RRType.a ? reply(q, ttl: 60) : q.errorResponse(RCode.notImp) }
        let pool = try network.pool
        var config = Config()
        config.optimistic = true
        let r = Resolver(config: config, router: Router(pool: try open.pool), store: SnapshotStore(directory: dir)) { _ in pool }
        for name in ["captive.apple.com", "Captive.Apple.COM", "captive.apple.com"] {
            let query = try question(name), answer = await r.answer(query)
            // 不提升最小 TTL，保留客户端的大小写。
            #expect(answer.answers[0].ttl == 60 && answer.questions == query.questions && answer.id == 77)
        }
        #expect(await r.answer(try question("captive.apple.com", 65)).rcode == RCode.notImp)
        #expect(network.queries.count == 4 && open.queries.isEmpty)
        await r.recordUses()
        let usage = await r.usage()
        #expect(usage.fresh + usage.stale == 0)
        await #expect(throws: DNSError.self) { try await r.refresh("captive.apple.com") }

        // 只匹配这一个名称。
        for name in ["apple.com", "www.captive.apple.com", "captive.apple.org", "mask.icloud.com"] { _ = await r.answer(try question(name)) }
        #expect(open.queries.count == 4 && network.queries.count == 4)
    }
    @Test func failsInsteadOfUsingPublicUpstreams() async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, r = try resolver(open)
        #expect(await r.answer(try question("captive.apple.com")).rcode == RCode.servFail)
        #expect(open.queries.isEmpty)
    }
    @Test func fallsBackToOriginalNetworkDNS() throws {
        var config = Config(), network = NetworkContext()
        // 即使内部规则为它指定了固定 DNS，也使用网络自己的。
        config.profiles = [WifiProfile(name: "p", ssid: "s", domains: ["apple.com"], dnsServers: ["192.0.2.9"])]
        network.ssid = "s"; network.dnsServers = [IPAddress("192.0.2.1")!]
        let router = try Router(config: config, network: network)
        #expect(try router.select(Router.captivePortal).identity == "udp://192.0.2.1")
        #expect(try router.select(DNSName("www.apple.com")).identity == "udp://192.0.2.9")
    }
    @Test func oldSnapshotAndHistoryAreIgnored() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), q = try question("captive.apple.com")
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }, router = Router(pool: try open.pool), config = Config()
        try store.save(group: "default", identity: "ttl=\(config.minimumTTL)\n" + router.identity, entries: [CacheEntry(reply(q), minimumTTL: 3600), CacheEntry(reply(try question("kept.example")), minimumTTL: 3600)])
        var history = UsageHistory()
        history.restore(CacheKey(q), .init(score: 9, updated: Date(), isInternal: false))
        try store.saveHistory(group: "default", history)
        let r = Resolver(config: config, router: router, store: store)
        #expect(await r.usage().fresh == 1)
        await r.prefetch(pause: .zero)
        #expect(open.queries.isEmpty)
    }
    @Test func dhcpServerListIsParsedSafely() {
        #expect(NetworkReader.addresses([192, 0, 2, 1, 127, 0, 0, 1, 192, 0, 2, 2, 9]).map(\.description) == ["192.0.2.1", "192.0.2.2"])
        #expect(NetworkReader.addresses([]).isEmpty)
    }
    @Test func pausingSendsEverythingToTheNetworkWithoutCaching() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }, network = try FakeUpstream { q, _ in reply(q, ttl: 7) }
        let pool = try network.pool, reads = OSAllocatedUnfairLock(initialState: 0), router = Router(pool: try open.pool)
        let r = Resolver(config: Config(), router: router, store: SnapshotStore(directory: dir)) { _ in reads.withLock { $0 += 1 }; return pool }
        let q = try question("a.example")
        #expect(await r.answer(q).answers[0].ttl == 3600)
        r.setPaused(true)
        #expect(r.cachedAnswer(q) == nil)
        for _ in 0..<5 { #expect(await r.answer(q).answers[0].ttl == 7) }
        _ = await r.answer(try question("b.example"))
        #expect(network.queries.count == 6 && open.queries.count == 1)
        // 不必每个查询都重新读取系统设置。
        #expect(reads.withLock { $0 } <= 2)
        // 暂停期间切换网络或设置，仍保持暂停。
        var other = Config()
        other.minimumTTL = 7200
        await r.update(config: other, router: router)
        #expect(await r.answer(q).answers[0].ttl == 7)
        await r.update(config: Config(), router: router)
        r.setPaused(false)
        #expect(await r.answer(q).answers[0].ttl > 7)
        #expect(await r.answer(try question("b.example")).answers[0].ttl == 3600)
        #expect(network.queries.count == 7)
    }
    @Test func pausingWithoutNetworkDNSFails() async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, r = try resolver(open)
        r.setPaused(true)
        #expect(await r.answer(try question("a.example")).rcode == RCode.servFail)
        #expect(open.queries.isEmpty)
    }
}

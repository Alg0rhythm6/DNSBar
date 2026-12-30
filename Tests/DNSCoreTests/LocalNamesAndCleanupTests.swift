import Foundation
import Testing
@testable import DNSCore
@testable import HelperShared

@Suite struct LocalNamesTests {
    @Test(arguments: ["printer", "router.lan", "NAS.Local", "a.b.internal", "nas.home.arpa", "localhost", "x.corp",
                      "1.1.168.192.in-addr.arpa", "lb._dns-sd._udp.0.1.168.192.in-addr.arpa", "1.0.0.10.in-addr.arpa",
                      "5.4.16.172.in-addr.arpa", "5.4.31.172.in-addr.arpa", "9.9.64.100.in-addr.arpa", "1.0.d.f.ip6.arpa", "1.0.8.e.f.ip6.arpa"])
    func localNamesNeverReachPublicServers(_ name: String) async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in reply(q) }
        let dir = temporary(), c = FrequentDomainsTests.config(open)
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Cafe", local), store: SnapshotStore(directory: dir))
        for _ in 0..<2 { #expect(await r.answer(try question(name)).answers.count == 1) }
        // 每次都问当前网络，不缓存。
        #expect(open.queries.isEmpty && local.queries.count == 2)
        #expect(await r.usage().fresh == 0)
        await #expect(throws: DNSError.self) { try await r.refresh(name) }
        #expect(open.queries.isEmpty && local.queries.count == 2)
    }

    @Test(arguments: ["www.example.com", "lan.example.com", "local.com", "homepage.dev", "8.8.8.8.in-addr.arpa",
                      "1.1.15.172.in-addr.arpa", "1.1.32.172.in-addr.arpa", "1.1.63.100.in-addr.arpa", "1.1.128.100.in-addr.arpa", "1.0.0.2.ip6.arpa"])
    func publicNamesStillUsePublicServers(_ name: String) async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in reply(q) }
        let c = FrequentDomainsTests.config(open), router = try FrequentDomainsTests.router(c, "Cafe", local)
        #expect(!router.isLocalNetwork(try DNSName(name)))
        #expect(try router.select(DNSName(name)) === router.publicPool)
        #expect(try router.select(.root) === router.publicPool)
    }

    @Test func withoutNetworkServersNothingLeaks() async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try resolver(open, directory: dir)
        #expect(await r.answer(try question("router.lan")).rcode == RCode.servFail)
        #expect(open.queries.isEmpty)
    }

    /// 配置里写明的内部域名仍按配置处理，照常缓存。
    @Test func configuredDomainsKeepTheirRules() async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in reply(q) }, dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = FrequentDomainsTests.config(open)
        c.profiles[0].domains = ["corp"]
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Office", local), store: SnapshotStore(directory: dir))
        for _ in 0..<2 { #expect(await r.answer(try question("hr.corp")).answers.count == 1) }
        #expect(local.queries.count == 1 && open.queries.isEmpty)
    }

    /// 以前从公共 DNS 得到并存盘的局域网名称不再使用。
    @Test func oldLocalEntriesAreDropped() throws {
        let open = try FakeUpstream { q, _ in reply(q) }, dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let router = Router(pool: try open.pool), names = ["router.lan", "www.example"]
        try store.save(group: router.group, identity: "ttl=3600\n" + router.identity, entries: names.map { CacheEntry(reply(try question($0)), minimumTTL: 3600) })
        let r = Resolver(config: Config(), router: router, store: store)
        let removed = try question("router.lan"), kept = try question("www.example")
        #expect(r.cachedAnswer(removed) == nil && r.cachedAnswer(kept) != nil)
    }
}

@Suite struct OfflineTests {
    @Test func offlineErrorsAreRecognized() {
        #expect(NetworkUnavailable.matches(URLError(.notConnectedToInternet)))
        #expect(!NetworkUnavailable.matches(URLError(.timedOut)) && !NetworkUnavailable.matches(DNSError("x")))
    }
    /// fe80::1 不指明网卡时没有路由，系统立即报错，与断网相同。
    private func answers(_ upstreams: [Upstream]) async throws -> (queries: Int, cached: Int) {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = Resolver(config: Config(), router: Router(pool: try UpstreamPool(upstreams)), store: SnapshotStore(directory: dir))
        for _ in 0..<2 { #expect(await r.answer(try question("www.example")).rcode == RCode.servFail) }
        let usage = await r.usage()
        return (usage.upstreamQueries, usage.fresh)
    }
    @Test func failuresWithoutNetworkAreNotCached() async throws {
        let result = try await answers([Upstream("udp://[fe80::1]", timeout: 1), Upstream("udp://[fe80::2]", timeout: 1)])
        #expect(result == (2, 0))
    }
    /// 只有部分上游不可达、另一个没有回应，不算断网，仍短暂缓存失败。
    @Test func otherFailuresAreStillCached() async throws {
        let silent = try FakeUpstream { _, _ in nil }
        let result = try await answers([Upstream("udp://[fe80::1]", timeout: 1), Upstream("udp://127.0.0.1:\(silent.port)", timeout: 0.3)])
        #expect(result == (1, 1))
    }
}

@Suite struct CleanupTests {
    private func files(_ dir: URL) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) }

    /// 删除配置时，它的缓存和内部域名历史一起删除，不影响其他配置；之后的保存也不会写回来。
    @Test(arguments: ["Office", "Cafe"]) func removingAProfileDeletesItsFiles(current: String) async throws {
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in reply(q) }, dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = FrequentDomainsTests.config(open)
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Lab", local), store: store)
        for (ssid, name) in [("Lab", "pc.lab.example"), ("Office", "hr.corp.example"), (current, "www.example")] {
            await r.update(config: c, router: try FrequentDomainsTests.router(c, ssid, local))
            _ = await r.answer(try question(name))
            try await r.save()
        }
        let office = store.url(c.profiles[0].cacheGroup).lastPathComponent, lab = store.url(c.profiles[1].cacheGroup).lastPathComponent
        // cache-<标识>.plist 和 history-internal%3A<标识>…
        func owned(_ cache: String) throws -> Int { try files(dir).count { $0.contains(cache.dropFirst(6).dropLast(6)) } }
        try #require(try owned(office) == 2 && owned(lab) == 2)
        // 删除时还有没保存的内容。
        _ = await r.answer(try question("late.example"))
        c.profiles.remove(at: 0)
        await r.update(config: c, router: try FrequentDomainsTests.router(c, current, local))
        #expect(try owned(office) == 0 && owned(lab) == 2)
        _ = await r.answer(try question("after.example"))
        try await r.save()
        #expect(try owned(office) == 0 && owned(lab) == 2)
        #expect(FrequentDomainsTests.names(try store.loadFrequentDomains().shared).isSuperset(of: ["www.example", "late.example"]))
    }

    /// 以前删除的配置留下的文件在启动时清理；设置没有正常读出时不动。无关文件始终保留。
    @Test func startupRemovesFilesOfDeletedProfiles() throws {
        let u = try FakeUpstream { q, _ in reply(q) }, dir = temporary(), store = SnapshotStore(directory: dir), files = FileManager.default
        defer { try? files.removeItem(at: dir) }
        let c = FrequentDomainsTests.config(u), kept = c.profiles[0], gone = WifiProfile(name: "Old", ssid: "Old")
        var history = UsageHistory()
        history.restore(CacheKey(try question("hr.corp.example")), .init(score: 5, updated: Date()))
        for profile in [kept, gone] {
            try store.save(group: profile.cacheGroup, identity: "x", entries: [CacheEntry(reply(try question("www.example")), minimumTTL: 60)])
            try store.saveHistory(group: "internal:" + profile.historyGroup, history)
        }
        let folder = store.url("id:" + UUID().uuidString), other = dir.appendingPathComponent("cache-id%3Anotes.plist"), copy = dir.appendingPathComponent(store.url(gone.cacheGroup).lastPathComponent.replacingOccurrences(of: ".plist", with: " copy.plist"))
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in [other, copy] { try Data("mine".utf8).write(to: file) }
        let before = try self.files(dir), router = try FrequentDomainsTests.router(c, "Cafe", u)
        _ = Resolver(config: Config(), router: Router(pool: try u.pool), store: store)
        #expect(try self.files(dir) == before)
        _ = Resolver(config: c, router: router, store: store, removesDeletedProfiles: true)
        #expect(try self.files(dir) == before.subtracting([store.url(gone.cacheGroup).lastPathComponent, store.historyURL("internal:" + gone.historyGroup).lastPathComponent]))
    }

    @Test func startupRemovesInterruptedWrites() throws {
        let u = try FakeUpstream { q, _ in reply(q) }, dir = temporary(), files = FileManager.default
        defer { try? files.removeItem(at: dir) }
        try files.createDirectory(at: dir.appendingPathComponent(".dnsbar-" + UUID().uuidString), withIntermediateDirectories: true)
        for name in [".dnsbar-notes", ".dnsbar-" + UUID().uuidString + ".txt"] { try Data("mine".utf8).write(to: dir.appendingPathComponent(name)) }
        let before = try self.files(dir)
        try Data("x".utf8).write(to: dir.appendingPathComponent(".dnsbar-" + UUID().uuidString))
        _ = try resolver(u, directory: dir)
        #expect(try self.files(dir) == before)
    }
}

@Suite struct AddedAddressTests {
    private static let ours = "127.0.0.1"
    /// 接管期间加了别的地址：恢复时只去掉本机地址。
    @Test(arguments: [([ours, "192.0.2.2"], ["192.0.2.2"]), (["192.0.2.2", ours, "192.0.2.3"], ["192.0.2.2", "192.0.2.3"]),
                      ([ours, ours], ["192.0.2.1"]), (["192.0.2.2"], ["192.0.2.2"]), ([], [])])
    func restoreKeepsAddedAddresses(_ changed: [String], _ expected: [String]) throws {
        let dir = temporary(), dns = FakeDNS(["192.0.2.1"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let takeover = Takeover(backup: dir.appendingPathComponent("b.json"), backend: dns)
        try takeover.activate("Wi-Fi")
        dns.servers = changed
        try takeover.restore()
        #expect(dns.servers == expected && !takeover.isPending)
        // 恢复后可以马上重新接管。
        try takeover.activate("Wi-Fi")
        #expect(dns.servers == [Self.ours])
    }

    private final class Flaky: DNSBackend {
        var servers = ["192.0.2.1"], failsAfterCommit = false, applied = 0
        func serviceID(of name: String) -> String { name }
        func read(_ id: String) -> [String]? { servers }
        func write(_ id: String, _ value: [String], expecting: [String]) throws -> Bool {
            guard servers == expecting else { return false }
            servers = value
            if failsAfterCommit { failsAfterCommit = false; throw TakeoverError("apply", commitState: .committed) }
            applied += 1
            return true
        }
    }
    /// 已写入但没能生效时保留备份，重试会重新应用，不会丢掉用户加的地址。
    @Test func interruptedRestoreCanBeRetried() throws {
        let dir = temporary(), dns = Flaky()
        defer { try? FileManager.default.removeItem(at: dir) }
        let takeover = Takeover(backup: dir.appendingPathComponent("b.json"), backend: dns)
        try takeover.activate("Wi-Fi")
        dns.servers = ["127.0.0.1", "192.0.2.2"]
        dns.failsAfterCommit = true
        #expect(throws: TakeoverError.self) { try takeover.restore() }
        #expect(takeover.isPending)
        let applied = dns.applied
        try takeover.restore()
        #expect(dns.servers == ["192.0.2.2"] && !takeover.isPending && dns.applied == applied + 1)
    }
}

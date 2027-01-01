import Foundation
import Testing
import os
@testable import DNSCore
@testable import HelperShared

@Suite struct TwentyFirstReviewTests {
    final class DNS: DNSBackend {
        enum Fault { case conflict, notCommitted, notApplied }
        var servers = ["192.0.2.1"], fault: Fault?
        func serviceID(of name: String) -> String { "A" }
        func read(_ id: String) -> [String]? { servers }
        func write(_ id: String, _ value: [String], expecting: [String]) throws -> Bool {
            guard servers == expecting else { return false }
            defer { fault = nil }
            switch fault {
            case .conflict: servers = ["127.0.0.1"]; return false
            case .notCommitted: throw TakeoverError("busy", commitState: .notCommitted)
            case .notApplied: servers = value; throw TakeoverError("apply", commitState: .committed)
            case nil: servers = value; return true
            }
        }
    }
    /// 恢复失败后用户又撤销了新增的地址：要回到最初的设置，不能写回已经撤销的地址。
    @Test(arguments: [DNS.Fault.conflict, .notCommitted, .notApplied], [["127.0.0.1"], ["127.0.0.1", "192.0.2.3"], ["192.0.2.4"]])
    func failedRestoreKeepsTheOriginal(_ fault: DNS.Fault, _ changed: [String]) throws {
        let dir = temporary(), dns = DNS(), url = dir.appendingPathComponent("b.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let takeover = Takeover(backup: url, backend: dns)
        try takeover.activate("Wi-Fi")
        dns.servers = ["127.0.0.1", "192.0.2.2"]
        dns.fault = fault
        #expect(throws: TakeoverError.self) { try takeover.restore() }
        #expect(try JSONDecoder().decode(DNSBackup.self, from: Data(contentsOf: url)).servers == ["192.0.2.1"])
        dns.servers = changed
        try Takeover(backup: url, backend: dns).restore()
        let added = changed.filter { $0 != "127.0.0.1" }
        #expect(dns.servers == (added.isEmpty ? ["192.0.2.1"] : added) && !takeover.isPending)
    }

    /// 读不到 SSID，两个配置的搜索域又相同：两边的内部域名都不能发给公共上游。
    @Test func ambiguousProfilesStayPrivate() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in reply(q) }
        var c = FrequentDomainsTests.config(open), network = NetworkContext()
        for i in c.profiles.indices { c.profiles[i].searchDomain = "shared.example" }
        c.profiles.append(WifiProfile(name: "Other", ssid: "Other", searchDomain: "other.example", domains: ["other.example"]))
        network.searchDomains = ["shared.example"]
        let router = try Router(config: c, network: network, networkPool: local.pool)
        let r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir))
        for name in ["a.corp.example", "a.lab.example", "a.other.example"] { _ = await r.answer(try question(name)) }
        #expect(FrequentDomainsTests.asked(local) == ["a.corp.example", "a.lab.example"])
        #expect(FrequentDomainsTests.asked(open) == ["a.other.example"])
        // 仍按列表顺序选中 Office；不确定的域名不记入它的历史。
        #expect(router.group == c.profiles[0].cacheGroup)
        var history = FrequentDomains()
        _ = history.record([CacheKey(try question("a.corp.example")), CacheKey(try question("a.lab.example"))], router, now: Date())
        #expect(FrequentDomainsTests.names(history.internals[router.historyGroup]) == ["a.corp.example"] && history.shared.items.isEmpty)
        // 知道 SSID 或手动指定时，仍只使用那一个配置。
        network.ssid = "Lab"
        #expect(try Router(config: c, network: network, networkPool: local.pool).routes.map(\.suffix.description) == ["lab.example"])
        network.ssid = nil; c.fixedProfile = "Lab"
        #expect(try Router(config: c, network: network, networkPool: local.pool).routes.map(\.suffix.description) == ["lab.example"])
    }
    /// 选中的配置指定了 DNS 时，其他候选里重复或更细的规则不能改掉它。
    @Test func alternativesDoNotOverrideTheChosenProfile() throws {
        let local = try FakeUpstream { q, _ in reply(q) }
        var c = Config(), network = NetworkContext()
        c.profiles = [WifiProfile(name: "A", ssid: "A", searchDomain: "s.example", domains: ["corp.example"], dnsServers: ["192.0.2.53"]),
                      WifiProfile(name: "B", ssid: "B", searchDomain: "s.example", domains: ["corp.example", "x.corp.example", "b.example"])]
        network.searchDomains = ["s.example"]
        let router = try Router(config: c, network: network, networkPool: local.pool)
        #expect(try router.select(DNSName("h.x.corp.example")).identity.contains("192.0.2.53"))
        #expect(try router.select(DNSName("h.b.example")).identity == local.pool.identity)
    }

    /// 接管后又手动加了地址，不论有没有备份都用新加的。
    @Test func addedServersArePreferred() throws {
        let dhcp = [try #require(IPAddress("192.0.2.3"))]
        for original in [["192.0.2.1"], nil] {
            let servers = NetworkReader.servers(manual: ["127.0.0.1", "192.0.2.2"], original: original, active: ["127.0.0.1"], dhcp: dhcp)
            #expect(servers.map(\.description) == ["192.0.2.2"])
        }
    }

    /// 手动刷新已经取代的提前刷新，之后连接失败也不能推迟下一次。没有被取代的失败照常推迟。
    @Test(arguments: [true, false]) func supersededPrefetchDoesNotBackOff(superseded: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), gate = DispatchSemaphore(value: 0), count = OSAllocatedUnfairLock(initialState: 0)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["old.example"]))
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.aaaa { return q.errorResponse(RCode.noError) }
            guard count.withLock({ $0 += 1; return $0 }) == 1 else { return reply(q, ttl: 30) }
            _ = gate.wait(timeout: .now() + 5)
            return nil
        }
        var c = Config()
        c.minimumTTL = 1
        let r = Resolver(config: c, router: try Router(pool: UpstreamPool([Upstream("tcp://127.0.0.1:\(u.port)", timeout: 4)])), store: store)
        let job = Task { await r.prefetch(pause: .zero) }
        for _ in 0..<400 where count.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(count.withLock { $0 } == 1)
        if superseded { _ = try await r.refresh("old.example") }
        gate.signal()
        await job.value
        let before = count.withLock { $0 }
        await r.prefetch(now: Date().addingTimeInterval(60), pause: .zero)
        #expect(count.withLock { $0 } == before + (superseded ? 1 : 0))
        withExtendedLifetime(u) {}
    }

    /// 读不到 SSID，几个配置都匹配：换了地方就不能沿用旧地址，重启后也一样；网络没变时照常使用缓存。
    @Test(arguments: [true, false], [true, false]) func ambiguousNetworksDoNotShareAnswers(moved: Bool, restarted: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), site = OSAllocatedUnfairLock(initialState: UInt8(1))
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            var message = reply(q)
            message.answers[0].data[3] = site.withLock { $0 }
            return message
        }
        var c = FrequentDomainsTests.config(u), network = NetworkContext()
        for i in c.profiles.indices { c.profiles[i].searchDomain = "shared.example" }
        network.searchDomains = ["shared.example"]; network.fingerprint = "one"
        var r = Resolver(config: c, router: try Router(config: c, network: network, networkPool: u.pool), store: store)
        let q = try question("app.lab.example")
        #expect(await r.answer(q).answers.first?.data.last == 1)
        try await r.save()
        site.withLock { $0 = 2 }
        if moved { network.fingerprint = "two" }
        let next = try Router(config: c, network: network, networkPool: u.pool)
        if restarted { r = Resolver(config: c, router: next, store: store) } else { await r.update(config: c, router: next) }
        #expect(await r.answer(q).answers.first?.data.last == (moved ? 2 : 1))
    }

    /// 等待期间已经手动刷新成功，旧连接断开时用新结果；清除过的没有新结果，仍是失败。
    @Test(arguments: [true, false], [0, 30]) func disconnectedQueryUsesTheRefreshedAnswer(refreshed: Bool, servfailTTL: Int) async throws {
        let dir = temporary(), gate = DispatchSemaphore(value: 0), count = OSAllocatedUnfairLock(initialState: 0)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.aaaa { return q.errorResponse(RCode.noError) }
            guard count.withLock({ $0 += 1; return $0 }) == 1 else { return reply(q) }
            _ = gate.wait(timeout: .now() + 5)
            return nil
        }
        var c = Config()
        c.servfailTTL = servfailTTL
        let r = Resolver(config: c, router: try Router(pool: UpstreamPool([Upstream("tcp://127.0.0.1:\(u.port)", timeout: 4)])), store: SnapshotStore(directory: dir))
        let q = try question("late.example"), job = Task { await r.answer(q) }
        for _ in 0..<400 where count.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(count.withLock { $0 } == 1)
        if refreshed { _ = try await r.refresh("late.example") } else { _ = try await r.flush("late.example") }
        gate.signal()
        let answer = await job.value
        #expect(answer.rcode == (refreshed ? RCode.noError : RCode.servFail) && answer.answers.isEmpty == !refreshed && answer.id == q.id)
        withExtendedLifetime(u) {}
    }
}

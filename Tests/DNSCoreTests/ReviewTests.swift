import Foundation
import Testing
@testable import HelperShared
@testable import DNSCore
/// 外部审查时发现的问题，防止再次出现。
@Suite struct ReviewTests {
    func seed(_ store: SnapshotStore, _ group: String, count: Int = 1) throws {
        var h = UsageHistory()
        for i in 0..<count {
            h.restore(CacheKey(try question("host\(i).example")), .init(score: 10, updated: Date()))
        }
        try store.saveHistory(group: group, h)
    }
    @Test func disableAllHistory() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let router = try Router(config: Config(), network: NetworkContext())
        try seed(store, "shared")
        try seed(store, "internal:profile:campus")
        let r = Resolver(config: Config(), router: router, store: store)
        var c = Config()
        c.prefetch = false
        await r.update(config: c, router: router)
        #expect(!FileManager.default.fileExists(atPath: store.historyURL("shared").path))
        #expect(!FileManager.default.fileExists(atPath: store.historyURL("internal:profile:campus").path))
    }
    @Test func flushNextBatch() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try seed(store, "shared", count: 5)
        let u = try FakeUpstream { q,_ in reply(q) }
        let r = try resolver(u, directory: dir)
        let job = Task { await r.prefetch(pause: .seconds(1)) }
        for _ in 0..<100 where u.queries.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(u.queries.count == 4)
        let seen = Set(u.queries.map { $0.questions[0].name.description })
        let last = try #require((0..<5).map { "host\($0).example" }.first { !seen.contains($0) })
        _ = try await r.flush(last)
        await job.value
        #expect(u.queries.count == 4)
        #expect(await r.usage().fresh == 4)
    }
    @Test func nonEDNSError() throws {
        let q = try question("abc.example")
        var up = q
        up.edns = EDNS()
        let e = CacheEntry(up.errorResponse(16), minimumTTL: 1)
        #expect(e.message.rcode == 16)
        #expect(e.response(to:q).rcode != 0)
    }
    @Test func cnameNoData() throws {
        let q = try question("abc.example", 65)
        var a = q.errorResponse(0)
        a.answers = [Record(name:q.questions[0].name,type:RRType.cname,ttl:60,data:try DNSName("target.example").wire)]
        a.authorities = [Record(name:try DNSName("example"),type:RRType.soa,ttl:30,data:[UInt8](repeating:0,count:21)+[30])]
        let now = Date(), e = CacheEntry(a,minimumTTL:3600,now:now)
        #expect(!CacheEntry.isPositive(a))
        #expect(e.expiresAt.timeIntervalSince(now) <= 30)
    }
    @Test func savedFailure() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q,_ in q.errorResponse(2) }
        let r = try resolver(u, directory:dir)
        let q = try question("abc.example")
        _ = await r.answer(q)
        var c = Config(); c.servfailTTL = 0
        await r.update(config:c, router:Router(pool:try u.pool))
        _ = await r.answer(q)
        #expect(u.queries.count == 2)
    }
    @Test func bootstrapIdentity() throws {
        var c = Config(), a = NetworkContext(), b = NetworkContext()
        c.upstreams = ["https://dns.example/dns-query"]
        a.dnsServers = [IPAddress("192.0.2.1")!]
        b.dnsServers = [IPAddress("192.0.2.2")!]
        let x = try Router(config:c,network:a), y = try Router(config:c,network:b)
        let name = try DNSName("dns.example")
        #expect(try x.select(name).identity != y.select(name).identity)
        #expect(x.identity != y.identity)
    }
    @Test func bypassTruncation() async throws {
        let u = try FakeUpstream { q,_ in
            var a = reply(q)
            a.edns?.options = [.init(code:12,data:[UInt8](repeating:0,count:512))]
            return a
        }
        let r = try resolver(u)
        var q = try question("abc.example")
        q.checkingDisabled = true
        q.edns = EDNS(); q.edns?.udpSize = 512
        let bytes = await DNSServer.reply(r,q.encoded(),udp:true)
        let answer = try #require(bytes)
        #expect(try Message(answer).truncated)
        #expect(answer.count <= 512)
    }
    @Test func incompleteConfig() throws {
        #expect(throws: (any Error).self) { try Config(rustTOML:"[[wifi_profiles]]\nname = \"test\"\nssid = \"lab\"\nsystem_domains = [\"campus.example\",") }
    }
}

extension ReviewTests {
    @Test func internalHistoryAfterNetworkChange() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q,_ in reply(q) }
        var c = Config(), n = NetworkContext()
        c.upstreams = ["udp://127.0.0.1:\(u.port)"]
        c.profiles = [WifiProfile(name:"school",ssid:"lab",domains:["example"])]
        n.dnsServers = [IPAddress("192.0.2.1")!]
        let before = try Router(config:c,network:n)
        try #require(before.select(DNSName("host0.example")).identity == "udp://192.0.2.1")
        try seed(store,"internal:" + before.group)
        let r = Resolver(config:c,router:before,store:store)
        n.ssid = "elsewhere"
        await r.update(config:c,router:try Router(config:c,network:n))
        await r.prefetch(pause:.zero)
        #expect(u.queries.isEmpty)
    }
    @Test func preventSelfForwarding() throws {
        var c = Config()
        c.localPortEnabled = true
        c.upstreams = ["udp://127.0.0.1:\(c.localPort)"]
        #expect(throws: DNSError.self) { try c.validate() }
    }
    @Test func staleServfailBackoff() async throws {
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q,_ in q.errorResponse(2) }
        var c = Config()
        c.optimistic = true; c.minimumTTL = 1
        let router = Router(pool:try u.pool)
        let q = try question("old.example")
        let item = CacheEntry(reply(q,ttl:1),minimumTTL:1)
        try store.save(group:router.group,identity:"ttl=1\n"+router.identity,entries:[item])
        let r = Resolver(config:c, router:router, store:store)
        try await Task.sleep(for:.milliseconds(1100))
        for _ in 0..<3 {
            let a = await r.answer(q)
            try #require(a.rcode == 0)
            try await Task.sleep(for:.milliseconds(120))
        }
        #expect(u.queries.count == 1)
    }
}

extension ReviewTests {
    @Test func internalNamesStayInternalAfterRestartAndProfileRemoval() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        var history = UsageHistory()
        for hour in 0..<4 { _ = history.record(CacheKey(try question("host.lab.example")), now: Date().addingTimeInterval(Double(hour - 4) * 3600)) }
        try store.saveHistory(group: "internal:profile:lab", history)
        // 配置已经删除，只能依靠历史里保存的来源。
        let u = try FakeUpstream { q, _ in reply(q) }, r = try resolver(u, directory: dir)
        #expect(await r.usage().frequentDomains == 0)
        await r.prefetch(pause: .zero)
        #expect(u.queries.isEmpty)
        // 之后用户自己通过公共上游访问，也不会变成公共常用域名。
        for hours in [-3.0, -2, -1] {
            _ = await r.answer(try question("host.lab.example"))
            await r.recordUses(now: Date().addingTimeInterval(hours * 3600))
        }
        #expect(await r.usage().frequentDomains == 0)
    }
    @Test func userQueriesAfterClearingAreKept() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try seed(store, "shared", count: 5)
        let u = try FakeUpstream { q, _ in reply(q) }, r = try resolver(u, directory: dir)
        let job = Task { await r.prefetch(pause: .seconds(0.5)) }
        for _ in 0..<100 where u.queries.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        let seen = Set(u.queries.map { $0.questions[0].name.description })
        let last = try #require((0..<5).map { "host\($0).example" }.first { !seen.contains($0) })
        _ = try await r.flush(last)
        #expect(await r.answer(try question(last)).answers.count == 1)
        await job.value
        #expect(u.queries.count == 5)
        #expect(await r.usage().fresh == 5)
    }
    @Test func rapidNetworkChangesStillSaveTheFirstNetwork() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }
        var c = Config()
        c.upstreams = ["udp://127.0.0.1:\(u.port)"]
        c.profiles = ["A", "B", "C"].map { WifiProfile(name: $0, ssid: $0) }
        let config = c
        @Sendable func router(_ ssid: String) throws -> Router { var n = NetworkContext(); n.ssid = ssid; return try Router(config: config, network: n) }
        let r = Resolver(config: c, router: try router("A"), store: SnapshotStore(directory: dir))
        _ = await r.answer(try question("a.example"))
        async let first: Void = r.update(config: config, router: router("B"))
        async let second: Void = r.update(config: config, router: router("C"))
        _ = try await (first, second)
        await r.update(config: config, router: try router("A"))
        #expect(await r.usage().fresh == 1)
    }
    @Test func upstreamsMayUseOtherLocalPortsButNotOurs() throws {
        var c = Config()
        c.localPortEnabled = true
        c.upstreams = ["udp://127.0.0.1:5353", "udp://127.0.0.1:53"]
        try c.validate()
        #expect(throws: DNSError.self) { try c.checkUpstreams(listening: [53]) }
        c.manageDNS = true
        #expect(throws: DNSError.self) { try c.validate() }
        for address in ["udp://0.0.0.0:1053", "tcp://[::ffff:127.0.0.1]:1053"] {
            c = Config(); c.localPortEnabled = true; c.localPort = 1053; c.upstreams = [address]
            #expect(throws: DNSError.self) { try c.validate() }
        }
    }
    @Test func wrongTypesInOldConfigurationAreRejected() {
        for text in ["[[wifi_profiles]]\nname = \"a\"\nssid = \"b\"\nsystem_domains = \"campus.example\"", "ttl = \"60\"", "ttl = true", "cache_optimistic = 1"] {
            #expect(throws: DNSError.self) { try Config(rustTOML: text) }
        }
    }
    @Test func aliasesCountOnlyWhenTheyReachTheRequestedRecord() throws {
        let q = try question("www.example", 65), target = try DNSName("Target.example")
        var a = q.errorResponse(0)
        a.answers = [Record(name: q.questions[0].name, type: RRType.cname, ttl: 60, data: target.wire), Record(name: try DNSName("target.example"), type: 65, ttl: 60, data: [0, 1, 0])]
        #expect(CacheEntry.isPositive(a))
        a.answers[1].name = try DNSName("other.example")
        #expect(!CacheEntry.isPositive(a))
        // 别名成环时不能卡住。
        a.answers = [Record(name: q.questions[0].name, type: RRType.cname, ttl: 60, data: q.questions[0].name.wire)]
        #expect(!CacheEntry.isPositive(a))
    }
}

/// 辅助程序中断后的恢复。结束通知之前 App 不会关闭监听。
@MainActor @Suite struct LeaseRecoveryTests {
    final class Fake { var calls = 0, failures = 0, pending = true, outcome: LeaseRecovery.Outcome? }
    func recovery(_ fake: Fake) -> LeaseRecovery {
        LeaseRecovery(first: 0.005, longest: 0.01, patience: 3, takeOver: {
            fake.calls += 1
            if fake.calls <= fake.failures { throw TakeoverError("no") }
        }, isPending: { fake.pending }, finished: { fake.outcome = $0 })
    }
    func wait(_ done: () -> Bool) async throws { for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) } }

    @Test func keepsServingWhileSystemStillPointsHere() async throws {
        let fake = Fake(); fake.failures = 8
        let recovery = recovery(fake)
        recovery.start(); recovery.start()
        try await wait { fake.calls >= 6 }
        // 早已超过放弃的次数，但系统还指向本机，不能放弃。
        #expect(fake.outcome == nil && recovery.isRunning)
        try await wait { fake.outcome != nil }
        #expect(fake.outcome == .regained && fake.calls == 9 && !recovery.isRunning)
    }
    @Test func givesUpOnlyAfterSystemIsRestored() async throws {
        let fake = Fake(); fake.failures = .max; fake.pending = false
        let recovery = recovery(fake)
        recovery.start()
        try await wait { fake.outcome != nil }
        #expect(fake.outcome == .released && fake.calls == 3)
    }
    @Test func turningOffStopsRecovery() async throws {
        let fake = Fake(); fake.failures = .max
        let recovery = recovery(fake)
        recovery.start()
        try await wait { fake.calls >= 1 }
        recovery.cancel()
        let calls = fake.calls
        try await Task.sleep(for: .milliseconds(60))
        #expect(fake.calls <= calls + 1 && fake.outcome == nil && !recovery.isRunning)
    }
}

extension ReviewTests {
    /// 一长串互相指向的压缩指针，每个问题都从末尾走到开头。
    @Test func longPointerChainsAreRejectedQuickly() {
        var bytes: [UInt8] = [0, 1, 0x81, 0x80, 0x27, 0x10, 0, 0, 0, 0, 0, 0]
        bytes += [0, 0, 1, 0, 1]
        var last = 12
        for _ in 1..<10_000 {
            let start = bytes.count
            bytes += [UInt8(0xC0 | min(last, 0x3FFF) >> 8), UInt8(min(last, 0x3FFF) & 255), 0, 1, 0, 1]
            if start < 0x3FFF { last = start }
        }
        let started = Date()
        _ = try? Message(bytes)
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 0.1)
    }
}

extension ReviewTests {
    @Test func unreadableSettingsAreKept() throws {
        let dir = temporary(), url = dir.appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: url)
        #expect(throws: (any Error).self) { try Config.load(url) }
        let copy = try #require(Config.keepUnreadable(url))
        try Config().save(url)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "{broken")
        #expect(copy.lastPathComponent == "config.unreadable.json")
    }
}

/// 暂停接管用的计时。
@MainActor @Suite struct PauseTimerTests {
    @Test func firesOnceAndIsNotCancelledByItsOwnAction() async throws {
        let timer = PauseTimer()
        var runs = 0, cancelled = true
        timer.start(seconds: 0.02) {
            timer.cancel()
            try? await Task.sleep(for: .milliseconds(20))
            cancelled = Task.isCancelled
            runs += 1
        }
        for _ in 0..<200 where runs == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(runs == 1 && !cancelled)
    }
    @Test func cancelAndRestartReplaceTheOldOne() async throws {
        let timer = PauseTimer()
        var fired: [String] = []
        timer.start(seconds: 0.03) { fired.append("a") }
        timer.start(seconds: 0.05) { fired.append("b") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(fired == ["b"])
        timer.start(seconds: 0.03) { fired.append("c") }
        timer.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fired == ["b"])
    }
}

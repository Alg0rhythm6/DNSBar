import Foundation
import Testing
@testable import DNSCore
@testable import HelperShared

@Suite struct ResolverLifecycleTests {
    @Test(arguments: [false, true])
    func noRetryBetweenDifferentPrivateNetworks(_ direct: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try FakeUpstream { _, _ in nil }
        let next = try FakeUpstream { q, _ in reply(q) }
        var config = Config(), net = NetworkContext()
        config.profiles = ["A", "B"].map { WifiProfile(name: $0, ssid: $0, domains: ["internal.example"]) }
        net.ssid = "A"
        let first = try Router(config: config, network: net, networkPool: old.pool)
        let resolver = Resolver(config: config, router: first, store: SnapshotStore(directory: dir))
        var query = try question("payroll.internal.example")
        query.checkingDisabled = direct
        let waiting = Task { [query] in await resolver.answer(query) }
        for _ in 0..<200 where old.queries.isEmpty { try await Task.sleep(for: .milliseconds(4)) }
        try #require(old.queries.count == 1)
        net.ssid = "B"
        let second = try Router(config: config, network: net, networkPool: next.pool)
        await resolver.update(config: config, router: second)
        #expect(await waiting.value.rcode == RCode.servFail)
        #expect(next.queries.isEmpty)
        #expect(await resolver.answer(query).answers.count == 1)
        #expect(next.queries.count == 1)
    }

    @Test func conflictingHistoriesStayPrivate() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let upstream = try FakeUpstream { q, _ in reply(q) }
        let shared = try FrequentDomainsTests.history(["hr.example", "ok.example"])
        let local = try FrequentDomainsTests.history(["hr.example"])
        try store.save(FrequentDomains(shared: shared, internals: ["old": local]))
        let r = try resolver(upstream, directory: dir)
        await r.prefetch(pause: .zero)
        #expect(FrequentDomainsTests.asked(upstream) == ["ok.example"])
        try await r.save()
        #expect(try store.loadHistory(group: "shared").items.count == 1)
    }

    @Test func historyCleanupKeepsDirectoriesAndLinks() throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let folder = store.historyURL("shared"), link = store.historyURL("internal:test")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("notes")
        try Data([1, 2]).write(to: marker)
        try fm.createSymbolicLink(at: link, withDestinationURL: marker)
        try store.saveHistory(group: "shared", UsageHistory())
        try store.saveHistory(group: "internal:test", UsageHistory())
        try store.removeAllHistory()
        #expect(try Data(contentsOf: marker) == Data([1, 2]))
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == marker.path)
    }

    @Test func delayedPurgePreservesNewerHistory() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = SnapshotDisk(store)
        let history = try FrequentDomainsTests.history(["retained.example"])
        try await disk.saveHistory(FrequentDomains(shared: history, internals: [:]), order: 3)
        try await disk.removeAllHistory(order: 2)
        #expect(try store.loadHistory(group: "shared").items.count == 1)
        let attrs = try FileManager.default.attributesOfItem(atPath: store.historyURL("shared").path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
    }

    @Test func extendedAnswersAreNoLongerValidated() throws {
        let now = Date()
        var q = try question("signed.example")
        q.authenticData = true
        var answer = reply(q, ttl: 15)
        answer.authenticData = true
        // 最小 TTL 照常生效，但延长后不再声称已验证。
        let extended = CacheEntry(answer, minimumTTL: 3600, now: now)
        #expect(extended.expiresAt == now.addingTimeInterval(3600))
        #expect(!extended.response(to: q, now: now).authenticData)
        let entry = CacheEntry(answer, minimumTTL: 15, now: now)
        #expect(entry.expiresAt == now.addingTimeInterval(15))
        #expect(entry.response(to: q, now: now).authenticData)
        #expect(!entry.response(to: q, now: now.addingTimeInterval(16)).authenticData)
        var error = q.errorResponse(RCode.servFail)
        error.authenticData = true
        #expect(!CacheEntry(error, minimumTTL: 0, errorTTL: 5).response(to: q).authenticData)
    }

    @Test func referralKeepsItsTTL() throws {
        let q = try question("host.example")
        var referral = q.errorResponse(0)
        referral.authorities = [Record(name: try DNSName("example"), type: RRType.ns, ttl: 45, data: try DNSName("ns.example").wire)]
        let now = Date(), entry = CacheEntry(referral, minimumTTL: 3600, now: now)
        #expect(!entry.isFresh(now))
        #expect(entry.response(to: q, now: now).authorities.first?.ttl == 45)
    }

    @Test func restoreRejectsInvalidMessages() throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), now = Date()
        defer { try? FileManager.default.removeItem(at: dir) }
        let q = try question("test.example"), good = reply(q)
        var invalid = good, truncated = good, legacy = good
        invalid.answers[0].data = [1, 2, 3]
        truncated.truncated = true
        legacy.authenticData = true
        let items = [good, q, invalid, truncated, legacy].map {
            SnapshotStore.Item(stored: now, expires: now.addingTimeInterval(60), message: Data($0.encoded()))
        }
        try store.write(SnapshotStore.File(version: 2, identity: "test", items: items), to: store.url("test"))
        // 旧快照里已验证的回答去掉标记后保留。
        #expect(try store.load(group: "test", identity: "test").map(\.message) == [good, good])
    }

    @Test func invalidUpstreamSettings() {
        for value in [Double.infinity, .nan, -1, 0] {
            #expect(throws: DNSError.self) { try Upstream("udp://192.0.2.1", timeout: value) }
        }
        for port in ["0", "65536"] {
            #expect(throws: DNSError.self) { try Upstream("https://resolver.example:\(port)/dns-query", timeout: 1) }
        }
    }

    @Test(arguments: ["::ffff:127.0.0.1", "0:0:0:0:0:0:0:1", "127.0.0.2"])
    func takeoverRecognizesLocalAddresses(_ address: String) throws {
        let dir = temporary(), backend = FakeDNS([address])
        defer { try? FileManager.default.removeItem(at: dir) }
        let takeover = Takeover(backup: dir.appendingPathComponent("backup"), backend: backend)
        #expect(throws: TakeoverError.self) { try takeover.activate("Wi-Fi") }
        #expect(backend.servers == [address])
        #expect(!takeover.isPending)
    }

    @Test func serverLifecycle() async throws {
        let upstream = try FakeUpstream { q, _ in reply(q) }
        let resolver = try resolver(upstream)
        var unstarted: DNSServer? = try localServer(resolver)
        let port = try #require(unstarted?.port)
        unstarted = nil
        #expect(!DNSServer.isListening(port: port))
        let server = try localServer(resolver)
        server.start()
        server.start()
        let client = try Upstream("udp://127.0.0.1:\(server.port)", timeout: 2)
        #expect(try await client.query(question("ok.example")).answers.count == 1)
        server.stop()
        server.start()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!DNSServer.isListening(port: server.port))
    }
}

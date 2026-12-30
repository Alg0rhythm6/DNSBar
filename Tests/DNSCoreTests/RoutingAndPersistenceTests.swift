import Foundation
import Testing
@testable import DNSCore

@Suite struct RoutingAndPersistenceTests {
    @Test(arguments: [true, false])
    func searchDomainTakesPriority(_ genericFirst: Bool) throws {
        let generic = WifiProfile(name: "general", ssid: "shared")
        let office = WifiProfile(name: "office", ssid: "shared", searchDomain: "corp.example",
                                 domains: ["corp.example"], dnsServers: ["192.0.2.53"])
        var config = Config()
        config.profiles = genericFirst ? [generic, office] : [office, generic]
        try config.validate()
        var network = NetworkContext()
        network.ssid = "shared"
        network.searchDomains = ["CORP.Example."]
        let router = try Router(config: config, network: network)
        let pool = try router.select(DNSName("mail.corp.example"))
        #expect(pool.upstreams.map(\.endpoint) == ["udp://192.0.2.53"])
        #expect(config.selectedProfile(ssid: "shared", searchDomains: []) == generic)
        #expect(config.selectedProfile(ssid: "other", searchDomains: network.searchDomains) == nil)
        #expect(config.selectedProfile(ssid: nil, searchDomains: network.searchDomains) == office)
        #expect(config.selectedProfile(ssid: nil, searchDomains: []) == nil)
        config.fixedProfile = generic.name
        #expect(config.selectedProfile(ssid: "shared", searchDomains: network.searchDomains) == generic)
    }

    @Test func equalMatchesKeepOrder() {
        var config = Config()
        let first = WifiProfile(name: "first", ssid: "shared", searchDomain: "a.example")
        let second = WifiProfile(name: "second", ssid: "shared", searchDomain: "b.example")
        config.profiles = [first, second]
        #expect(config.selectedProfile(ssid: "shared", searchDomains: ["b.example", "a.example"]) == first)
    }

    @Test func flushSurvivesHistoryWriteFailure() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = Config(), router = try Router(config: config, network: NetworkContext())
        let deleted = try question("flush.example"), kept = try question("keep.example")
        let entries = [deleted, kept].map { CacheEntry(reply($0), minimumTTL: 3600) }
        try store.save(group: router.group, identity: "ttl=3600\n" + router.identity, entries: entries)
        let resolver = Resolver(config: config, router: router, store: store)
        try #require(resolver.cachedAnswer(kept) != nil)
        // 让历史写入失败，快照路径仍然可写。
        let history = store.historyURL("shared")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        await #expect(throws: DNSError.self) { try await resolver.flush("flush.example") }
        #expect(resolver.cachedAnswer(deleted) == nil)
        let restarted = Resolver(config: config, router: router, store: store)
        #expect(restarted.cachedAnswer(deleted) == nil)
        #expect(restarted.cachedAnswer(kept) != nil)
        try FileManager.default.removeItem(at: history)
        try await resolver.save()
        let retried = try store.loadHistory(group: "shared")
        #expect(retried.items[CacheKey(kept)] != nil)
    }
}

@Suite struct ResponseAndCacheTests {
    @Test func boundedBody() async throws {
        func body(_ count: Int) -> AsyncStream<UInt8> {
            AsyncStream { continuation in
                for _ in 0..<count { continuation.yield(0) }
                continuation.finish()
            }
        }
        let full = try await Upstream.readBody(body(65_535), expectedLength: -1)
        #expect(full.count == 65_535)
        await #expect(throws: DNSError.self) { try await Upstream.readBody(body(0), expectedLength: 65_536) }
        await #expect(throws: DNSError.self) { try await Upstream.readBody(body(65_536), expectedLength: 100) }
    }

    @Test func scanAcrossChunks() throws {
        let now = Date(), cache = SharedCache(ClockCache(capacity: 1100), Config())
        let name = try DNSName("keep.example")
        for i in 0..<1025 {
            let query = try question(i == 0 || i == 1024 ? "keep.example" : "n\(i).example", i == 0 ? RRType.aaaa : RRType.a)
            var response = reply(query)
            if i == 0 {
                response.answers = [Record(name: name, type: RRType.aaaa, ttl: 60, data: Array(repeating: 0, count: 16))]
            }
            let stored = i == 1 || i == 512 ? now.addingTimeInterval(-120) : now
            let entry = CacheEntry(response, minimumTTL: 60, now: stored)
            _ = cache.update { $0.insert(entry, for: CacheKey(query)) { _ in false } }
        }
        let kept = try DNSName("n512.example")
        let counts = cache.pruneAndCount(now: now) { $0.message.questions[0].name == kept }
        #expect(counts.fresh == 1023)
        #expect(counts.stale == 1)
        #expect(cache.matching(name).count == 2)
        #expect(cache.matching(kept).count == 1)
        #expect(try cache.matching(DNSName("n1.example")).isEmpty)
    }

    @Test func longAliasChainInReverseOrder() throws {
        let query = try question("n0.example")
        var response = query.errorResponse(0)
        let names = try (0...300).map { try DNSName("n\($0).example") }
        response.answers = [Record(name: names[300], type: RRType.a, ttl: 60, data: [192, 0, 2, 1])]
        for i in (0..<300).reversed() {
            response.answers.append(Record(name: names[i], type: RRType.cname, ttl: 60, data: names[i + 1].wire))
        }
        #expect(CacheEntry(response, minimumTTL: 60).isPositive)
        response.answers[0].klass = 3
        #expect(!CacheEntry.isPositive(response))
    }
}

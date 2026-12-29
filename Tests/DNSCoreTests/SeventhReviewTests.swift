import Foundation
import Testing
@testable import DNSCore

@Suite struct SeventhReviewTests {
    @Test(arguments: [true, false]) func oppositeDO(first: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try FakeUpstream { q, _ in
            if q.dnssecOK == first { return reply(q) }
            var neg = q.errorResponse(RCode.nxDomain)
            neg.authorities = [Record(name: try! DNSName("example"), type: RRType.soa, ttl: 60,
                                      data: [UInt8](repeating: 0, count: 21) + [60])]
            return neg
        }
        let r = try resolver(server, directory: dir)
        var old = try question("gone.example"), new = old
        old.edns = EDNS(dnssecOK: first)
        new.edns = EDNS(dnssecOK: !first)
        let original = await r.answer(old)
        try #require(original.answers.count == 1)
        let negative = await r.answer(new)
        try #require(negative.rcode == RCode.nxDomain)
        try #require(r.cachedAnswer(new)?.rcode == RCode.nxDomain)
        #expect(r.cachedAnswer(old) == nil)
    }

    @Test func oldFailureIsNotRestoredAfterShorteningTTL() throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try FakeUpstream { _, _ in nil }
        let router = Router(pool: try server.pool), store = SnapshotStore(directory: dir)
        let q = try question("down.example")
        let entry = CacheEntry(q.errorResponse(RCode.servFail), minimumTTL: 0, errorTTL: 30, now: Date().addingTimeInterval(-10))
        var c = Config()
        try store.save(group: router.group, identity: "ttl=\(c.minimumTTL)\n" + router.identity, entries: [entry])
        c.servfailTTL = 30
        #expect(Resolver(config: c, router: router, store: store).cachedAnswer(q) != nil)
        c.servfailTTL = 1
        #expect(Resolver(config: c, router: router, store: store).cachedAnswer(q) == nil)
    }

    @Test(arguments: [0, 1]) func shortenFailures(seconds: Int) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try FakeUpstream { q, _ in q.errorResponse(RCode.servFail) }
        let router = Router(pool: try server.pool)
        var c = Config()
        c.servfailTTL = 30
        let r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir))
        let q = try question("down.example")
        _ = await r.answer(q)
        try #require(r.cachedAnswer(q)?.rcode == RCode.servFail)
        c.servfailTTL = seconds
        await r.update(config: c, router: router)
        try await Task.sleep(for: .milliseconds(1150))
        #expect(r.cachedAnswer(q) == nil)
    }
}

import Foundation
import Testing
import os

@testable import DNSCore

@Suite struct RefreshTests {
    @Test(arguments: ["single", "all", "manual"])
    func supersededRefresh(_ mode: String) async throws {
        let dir = temporary()
        let store = SnapshotStore(directory: dir)
        let gate = DispatchSemaphore(value: 0)
        let count = OSAllocatedUnfairLock(initialState: 0)
        defer {
            gate.signal()
            try? FileManager.default.removeItem(at: dir)
        }
        let u = try FakeUpstream { q, _ in
            let step = count.withLock {
                $0 += 1
                return $0
            }
            if step == 1 { _ = gate.wait(timeout: .now() + 2) }
            var m = reply(q, ttl: 1)
            m.answers[0].data[3] = UInt8(step)
            return m
        }
        let router = try Router(pool: u.pool)
        var c = Config()
        c.minimumTTL = 1
        c.optimistic = true
        c.prefetch = false
        let q = try question("late.example")
        let initial = CacheEntry(reply(q, ttl: 1), minimumTTL: 1, now: Date().addingTimeInterval(-0.5))
        try store.save(group: router.group, identity: "ttl=1\n" + router.identity, entries: [initial])
        let r = Resolver(config: c, router: router, store: store)
        try #require(r.cachedAnswer(q)?.answers.first?.data.last == 0)
        try await Task.sleep(for: .milliseconds(650))
        let stale = await r.answer(q)
        try #require(stale.answers.first?.data.last == 0)
        for _ in 0..<100 where count.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(3)) }
        try #require(count.withLock({ $0 }) == 1)
        if mode == "manual" {
            _ = try await r.refresh("late.example")
        } else {
            if mode == "single" { _ = try await r.flush("late.example") } else { _ = try await r.flushAll() }
            _ = await r.answer(q)
        }
        try #require(r.cachedAnswer(q)?.answers.first?.data.last == 2)
        gate.signal()
        try await Task.sleep(for: .milliseconds(250))
        try #require(r.cachedAnswer(q)?.answers.first?.data.last == 2)
        try await Task.sleep(for: .milliseconds(900))
        let next = await r.answer(q)
        try #require(next.answers.first?.data.last == 2)
        for _ in 0..<100 where count.withLock({ $0 }) < 3 { try await Task.sleep(for: .milliseconds(5)) }
        let refreshed = count.withLock({ $0 })
        #expect(refreshed == 3)
    }

    @Test(arguments: [false, true])
    func resolverRace(_ recursive: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let early = try FakeUpstream { q, _ in BoundaryTests.referral(q) }
        let late = try FakeUpstream(delay: 0.15) { q, _ in reply(q) }
        let pool = try UpstreamPool([early, late].map { try Upstream("udp://127.0.0.1:\($0.port)", timeout: 2) })
        let r = Resolver(config: Config(), router: Router(pool: pool), store: SnapshotStore(directory: dir))
        let server = try localServer(r)
        server.start()
        defer { server.stop() }
        var q = try question("examplehost.example")
        q.recursionDesired = recursive
        var counts = [Int]()
        for transport in ["udp", "tcp"] {
            let client = try Upstream("\(transport)://127.0.0.1:\(server.port)", timeout: 3)
            let m = try await client.query(q)
            counts.append(m.answers.count)
        }
        if recursive { #expect(counts == [1, 1]) } else { #expect(counts == [0, 0]) }
    }

    @Test func burstAfterFlush() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream(delay: 0.07) { q, _ in reply(q) }
        let r = try resolver(u, directory: dir)
        let q = try question("burst.example")
        for round in 0..<8 {
            _ = try await r.flush("burst.example")
            let ok = await withTaskGroup(of: Bool.self) { group in
                for i in 0..<96 {
                    group.addTask {
                        var request = q
                        request.id = UInt16(i + round * 96)
                        request.authenticData = i % 2 == 0
                        if i % 3 == 0 { request.edns = EDNS() }
                        let m = await r.answer(request)
                        return m.id == request.id && m.questions == request.questions && m.answers.count == 1
                            && (m.edns == nil) == (request.edns == nil)
                    }
                }
                var n = 0
                for await good in group where good { n += 1 }
                return n
            }
            try #require(ok == 96)
        }
        #expect(u.queries.count == 8)
    }
}

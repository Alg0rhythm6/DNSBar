import Foundation
import Testing
@testable import DNSCore

/// 交给客户端的 TTL 上限可以设置，不影响 DNSBar 自己的缓存。
@Suite struct ClientTTLTests {
    private func sent(_ r: Resolver, _ name: String, udp: Bool = true) async throws -> UInt32 {
        let bytes = try #require(await DNSServer.reply(r, try question(name).encoded(), udp: udp))
        return try #require(try Message(bytes).answers.first?.ttl)
    }

    @Test(arguments: [true, false]) func limitIsConfigurable(udp: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q, ttl: 300) }, router = Router(pool: try u.pool)
        var c = Config()
        c.prefetch = false; c.minimumTTL = 1000
        let r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir))
        #expect(try await sent(r, "a.example", udp: udp) == 60)
        // 改设置后马上生效，不用重新问上游；剩余时间更短时按剩余时间。
        for (limit, expected) in [(300, 300...300), (5, 5...5), (86_400, 990...1000)] as [(Int, ClosedRange<UInt32>)] {
            c.clientTTL = limit
            await r.update(config: c, router: router)
            #expect(expected.contains(try await sent(r, "a.example", udp: udp)))
        }
        #expect(r.cachedAnswer(try question("a.example"))?.answers[0].ttl ?? 0 >= 990)
        #expect(u.queries.count == 1)
    }

    /// 真正的 UDP 入口走的是另一条路径：第一次等上游，第二次命中缓存。
    @Test func listenerUsesTheLimit() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q, ttl: 5000) }
        var c = Config()
        c.clientTTL = 300
        let server = try DNSServer(port: 0, resolver: Resolver(config: c, router: Router(pool: try u.pool), store: SnapshotStore(directory: dir)))
        server.start()
        defer { server.stop() }
        let pool = try UpstreamPool([Upstream("udp://127.0.0.1:\(server.port)", timeout: 5)])
        for _ in 0..<2 { #expect(try await pool.query(try question("a.example")).answers.first?.ttl == 300) }
        #expect(u.queries.count == 1)
    }

    /// 暂停时和登录检测域名不超过 60 秒；设得更短时仍按设置。
    @Test(arguments: [(3600, UInt32(60)), (10, 10)]) func pausedAndCaptiveStayShort(_ limit: Int, _ expected: UInt32) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q, ttl: 5000) }, pool = try u.pool
        var c = Config()
        c.clientTTL = limit; c.upstreams = ["udp://127.0.0.1:\(u.port)"]
        let r = Resolver(config: c, router: try Router(config: c, network: NetworkContext(), networkPool: pool), store: SnapshotStore(directory: dir)) { _ in pool }
        #expect(try await sent(r, "Captive.Apple.com") == expected)
        #expect(try await sent(r, "printer.local") == expected)
        #expect(try await sent(r, "a.example") == UInt32(limit))
        r.setPaused(true)
        #expect(try await sent(r, "a.example") == expected)
        r.setPaused(false)
        #expect(try await sent(r, "a.example") == UInt32(limit))
    }

    /// 暂停期间发给网络 DNS 的查询，恢复后才收到回答，仍然只能让系统记很短的时间。
    @Test func answerFromPauseStaysShortAfterResuming() async throws {
        let dir = temporary(), asked = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in asked.signal(); _ = gate.wait(timeout: .now() + 5); return reply(q, ttl: 5000) }, pool = try u.pool
        var c = Config()
        c.clientTTL = 3600
        let r = Resolver(config: c, router: Router(pool: pool), store: SnapshotStore(directory: dir)) { _ in pool }
        r.setPaused(true)
        let answer = Task { try await sent(r, "a.example") }
        await Task.detached { waitFor(asked) }.value
        r.setPaused(false)
        gate.signal()
        #expect(try await answer.value == 60)
    }
    private func waitFor(_ semaphore: DispatchSemaphore) { _ = semaphore.wait(timeout: .now() + 5) }

    @Test func settingIsValidatedAndDefaultsTo60() throws {
        #expect(try Config.decode(Data("{\"minimumTTL\": 600}".utf8)).clientTTL == 60)
        for (value, valid) in [(1, true), (86_400, true), (0, false), (-1, false), (86_401, false)] {
            var c = Config()
            c.clientTTL = value
            if valid { #expect(throws: Never.self) { try c.validate() } } else { #expect(throws: DNSError.self) { try c.validate() } }
        }
    }
}

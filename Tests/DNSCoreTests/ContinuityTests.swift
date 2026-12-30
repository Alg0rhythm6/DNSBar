import Foundation
import Testing

@testable import DNSCore

private final class Client {
    let fd: Int32
    init(_ port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        var addr = sockaddr_in()
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var yes: Int32 = 1
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            close(descriptor)
            throw DNSError("connect")
        }
        fd = descriptor
    }
    deinit { close(fd) }
    func write(_ bytes: [UInt8]) throws {
        var i = 0
        while i < bytes.count {
            let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + i, bytes.count - i, 0) }
            guard n > 0 else { throw DNSError("send") }
            i += n
        }
    }
    func frame(_ q: Message) -> [UInt8] {
        let bytes = q.encoded()
        return [UInt8(bytes.count >> 8), UInt8(bytes.count & 255)] + bytes
    }
    func read() throws -> Message {
        var h: [UInt8] = [0, 0]
        guard recv(fd, &h, 2, MSG_WAITALL) == 2 else { throw DNSError("no header") }
        let n = Int(h[0]) << 8 | Int(h[1])
        var b = [UInt8](repeating: 0, count: n)
        guard n > 0, recv(fd, &b, n, MSG_WAITALL) == n else { throw DNSError("incomplete response") }
        return try Message(b)
    }
}

@Suite struct ContinuityTests {
    @Test func longConnection() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try FakeUpstream { q, _ in
            var m = reply(q)
            m.answers[0].data[3] = 1
            return m
        }
        let second = try FakeUpstream { q, _ in
            var m = reply(q)
            m.answers[0].data[3] = 2
            return m
        }
        let hotspot = try FakeUpstream { q, _ in
            var m = reply(q)
            m.answers[0].data[3] = 3
            return m
        }
        let pools = try [first.pool, second.pool, hotspot.pool]
        let r = Resolver(config: Config(), router: Router(pool: pools[0]), store: SnapshotStore(directory: dir)) { _ in
            pools[2]
        }
        let server = try localServer(r)
        server.start()
        defer { server.stop() }
        let client = try Client(server.port)
        for pass in 0..<12 {
            let i = (pass / 3) % 2
            await r.update(config: Config(), router: Router(pool: pools[i]))
            r.setPaused(pass % 3 == 1)
            var packet: [UInt8] = []
            for j in 0..<20 {
                var q = try question("connection.example")
                q.id = UInt16(20 * pass + j)
                packet += client.frame(q)
            }
            try client.write([packet[0]])
            try await Task.sleep(for: .milliseconds(2))
            try client.write(Array(packet[1..<15]))
            try client.write(Array(packet[15...]))
            for j in 0..<20 {
                let m = try client.read()
                try #require(m.id == UInt16(20 * pass + j))
                try #require(m.answers.first?.data.last == UInt8(pass % 3 == 1 ? 3 : i + 1))
            }
        }
        #expect(hotspot.queries.count == 80)
    }
    @Test func stopPartial() async throws {
        let u = try FakeUpstream { q, _ in reply(q) }
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try resolver(u, directory: dir)
        for i in 0..<25 {
            let server = try localServer(r)
            server.start()
            let client = try Client(server.port)
            try client.write(client.frame(try question("one.example")))
            _ = try client.read()
            try client.write(i % 2 == 0 ? [0] : [0, 30, 1, 2])
            server.stop()
            var buf: UInt8 = 0
            let n = recv(client.fd, &buf, 1, 0)
            try #require(n == 0 || (n == -1 && errno == ECONNRESET))
        }
    }

    @Test(arguments: ["startup", "switch", "incremental"])
    func diskOrder(_ path: String) async throws {
        let dir = temporary()
        let store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }
        var c = FrequentDomainsTests.config(u)
        c.cacheCapacity = 2
        let office = try FrequentDomainsTests.router(c, "Office", u)
        let lab = try FrequentDomainsTests.router(c, "Lab", u)
        let old = Date().addingTimeInterval(-310)
        let q = try question("key.example")
        let b = try question("key.example", 28)
        let orphan = try question("other.example", 28)
        let id = "ttl=3600\n" + office.identity
        func negative(_ q: Message) -> CacheEntry {
            CacheEntry(message: SingleFamilyTests.nothing(q), storedAt: old, expiresAt: old.addingTimeInterval(3600))
        }
        let before = [negative(orphan), negative(b), CacheEntry(reply(q), minimumTTL: 3600, now: old)]
        try store.save(group: office.group, identity: id, entries: before)
        if path == "incremental" {
            try await SnapshotDisk(store).save(
                group: office.group,
                snapshot: .init(
                    identity: id, entries: [], changes: SnapshotChanges(), policy: SnapshotPolicy(office, c)), order: 1)
        }
        let r = Resolver(config: c, router: path == "switch" ? lab : office, store: store)
        if path == "switch" { await r.update(config: c, router: office) }
        try await r.save()
        let n = try store.load(group: office.group, identity: id).count
        #expect(r.cachedAnswer(q) != nil && r.cachedAnswer(b) != nil && n == 2)
    }

    @Test func disableAndRestart() async throws {
        let dir = temporary()
        let store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }
        var c = FrequentDomainsTests.config(u)
        let a = try FrequentDomainsTests.router(c, "Office", u)
        let b = try FrequentDomainsTests.router(c, "Lab", u)
        try store.saveHistory(group: "shared", FrequentDomainsTests.history(["popular.example"]))
        for router in [a, b] {
            try store.saveHistory(
                group: "internal:" + router.historyGroup, FrequentDomainsTests.history(["internal.example"]))
        }
        let r = Resolver(config: c, router: a, store: store)
        c.prefetch = false
        await r.update(config: c, router: a)
        for i in 0..<100 { _ = await r.answer(try question("new\(i).example")) }
        try await r.save()
        c.prefetch = true
        await r.update(config: c, router: a)
        try await r.save()
        let next = Resolver(config: c, router: b, store: store)
        await next.prefetch(pause: .zero)
        let history = try store.loadFrequentDomains()
        #expect(history.shared.items.isEmpty && history.internals.isEmpty && u.queries.count == 100)
    }

    @Test func clockCorrection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let q = try question("clock.example")
        var clock = ClockCache(capacity: 3)
        let e = CacheEntry(reply(q, ttl: 60), minimumTTL: 1, now: now)
        clock.insert(e, for: CacheKey(q)) { _ in false }
        var config = Config()
        config.optimistic = true
        let cache = SharedCache(clock, config)
        var stats = Stats()
        stats.record(now: now) { $0.requests += 1 }
        let earlier = now.addingTimeInterval(-3600)
        #expect(cache.lookup(CacheKey(q), now: earlier) == nil)
        #expect(stats.recent(now: earlier).requests == 0)
        stats.record(now: earlier) { $0.requests += 1 }
        #expect(stats.recent(now: earlier).requests == 1)
        #expect(stats.total.requests == 2)
    }
}

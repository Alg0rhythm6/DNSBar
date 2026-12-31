import Foundation
import Network
import Testing
import os
@testable import DNSCore

/// 第三轮外部审查时发现的问题，防止再次出现。
@Suite struct ThirdReviewTests {
    func waitForFirst(_ u: FakeUpstream) async throws {
        for _ in 0..<200 where u.queries.isEmpty { try await Task.sleep(for:.milliseconds(4)) }
        try #require(u.queries.count == 1)
    }

    @Test func resumeDuringDHCPRead() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let n = try FakeUpstream { q,_ in reply(q,ttl:7) }
        let p = try FakeUpstream { q,_ in
            var out = reply(q,ttl:88)
            out.answers[0].data = [192,0,2,88]
            return out
        }
        let pool = try n.pool, gate = DispatchSemaphore(value:0)
        let entered = OSAllocatedUnfairLock(initialState:false)
        let r = Resolver(config:Config(),router:Router(pool:try p.pool),store:SnapshotStore(directory:dir)) { _ in
            entered.withLock { $0 = true }
            _ = gate.wait(timeout:.now()+2)
            return pool
        }
        r.setPaused(true)
        let q = try question("hotel.example")
        let task = Task { await r.answer(q) }
        for _ in 0..<200 where !entered.withLock({$0}) { try await Task.sleep(for:.milliseconds(4)) }
        let didEnter = entered.withLock { $0 }
        r.setPaused(false)
        gate.signal()
        try #require(didEnter)
        let during = await task.value
        let normal = await r.answer(q)
        #expect(during.answers.first?.ttl == 7)
        #expect(p.queries.count == 1)
        #expect(normal.answers.first?.data == [192,0,2,88])
    }

    @Test func pauseAcrossUpdate() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let n1 = try FakeUpstream { q,_ in reply(q,ttl:7) }
        let n2 = try FakeUpstream { q,_ in reply(q,ttl:8) }
        let p = try FakeUpstream { q,_ in reply(q) }
        let a = try n1.pool, b = try n2.pool
        var c = Config(), wifi = NetworkContext()
        c.upstreams = ["udp://127.0.0.1:\(p.port)"]
        wifi.ssid = "Hotel A"
        let selected = OSAllocatedUnfairLock(initialState:a)
        let r = Resolver(config:c,router:try Router(config:c,network:wifi),store:SnapshotStore(directory:dir)) { _ in selected.withLock { $0 } }
        r.setPaused(true)
        let first = await r.answer(try question("first.example"))
        try #require(first.answers.first?.ttl == 7)
        wifi.ssid = "Hotel B"
        selected.withLock { $0 = b }
        await r.update(config:c,router:try Router(config:c,network:wifi))
        let next = await r.answer(try question("captive.apple.com"))
        #expect(next.answers.first?.ttl == 8)
        #expect(n1.queries.count == 1)
        #expect(p.queries.isEmpty)
    }

    @Test func manualWhilePaused() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let p = try FakeUpstream { q,_ in reply(q) }
        let n = try FakeUpstream { q,_ in reply(q,ttl:7) }
        let pool = try n.pool
        let r = Resolver(config:Config(),router:Router(pool:try p.pool),store:SnapshotStore(directory:dir)) { _ in pool }
        r.setPaused(true)
        _ = try? await r.refresh("login.example")
        #expect(p.queries.count == 0)
        let usage = await r.usage()
        #expect(usage.fresh == 0)
    }

    @Test func pendingRefreshAtPause() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let p = try FakeUpstream(delay:0.18) { q,_ in reply(q) }
        let r = try resolver(p,directory:dir)
        let job = Task { try? await r.refresh("login.example") }
        try await waitForFirst(p)
        r.setPaused(true)
        _ = await job.value
        let types = p.queries.map { $0.questions[0].type }
        #expect(types == [1])
    }

    @Test func manualDoesNotReplaceNewerQuery() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let gate = DispatchSemaphore(value:0), blocked = OSAllocatedUnfairLock(initialState:false)
        let index = OSAllocatedUnfairLock(initialState:0)
        let p = try FakeUpstream { q,_ in
            if q.questions[0].type == 28 {
                blocked.withLock { $0 = true }
                _ = gate.wait(timeout:.now()+2)
                return q.errorResponse(0)
            }
            let step = index.withLock { $0 += 1; return $0 }
            var answer = reply(q)
            answer.answers[0].data = [192,0,2,UInt8(step)]
            return answer
        }
        let r = try resolver(p,directory:dir)
        let job = Task { try? await r.refresh("host.example") }
        for _ in 0..<200 where !blocked.withLock({$0}) { try await Task.sleep(for:.milliseconds(4)) }
        let ready = blocked.withLock { $0 }
        try #require(ready)
        let q = try question("host.example")
        let user = await r.answer(q)
        gate.signal()
        _ = await job.value
        let after = await r.answer(q)
        #expect(after.answers.first?.data == user.answers.first?.data)
    }

    @Test func prefetchFailureIsNotSuccess() async throws {
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        let p = try FakeUpstream { q,_ in q.errorResponse(RCode.servFail) }
        var h = UsageHistory()
        let q = try question("soon.example")
        h.restore(CacheKey(q),.init(score:5,updated:Date()))
        try store.saveHistory(group:"shared",h)
        let router = Router(pool:try p.pool)
        let t = Date().addingTimeInterval(-3540)
        try store.save(group:"default",identity:"ttl=3600\n"+router.identity,entries:[CacheEntry(reply(q),minimumTTL:3600,now:t)])
        let r = Resolver(config:Config(),router:router,store:store)
        await r.prefetch(pause:.zero)
        try #require(p.queries.count == 1)
        let usage = await r.usage()
        #expect(usage.prefetched == 0)
        #expect(usage.fresh == 1)
    }

    @Test func portalChangesAndFailures() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let p = try FakeUpstream { q,_ in reply(q) }
        let n1 = try FakeUpstream { q,_ in q.errorResponse(2) }
        let n2 = try FakeUpstream { q,_ in
            var out = reply(q,ttl:11)
            out.answers[0].type = 28
            out.answers[0].data = [UInt8](repeating:0,count:15)+[1]
            return out
        }
        let pool = OSAllocatedUnfairLock(initialState:try n1.pool)
        let r = Resolver(config:Config(),router:Router(pool:try p.pool),store:SnapshotStore(directory:dir)) { _ in pool.withLock { $0 } }
        let q = try question("CAPTIVE.Apple.COM.",28)
        let one = await r.answer(q)
        let b = try n2.pool
        pool.withLock { $0 = b }
        let two = await r.answer(q)
        #expect(one.rcode == 2)
        #expect(two.answers.first?.ttl == 11)
        #expect(p.queries.isEmpty)
        #expect(await r.usage().fresh == 0)
    }
}


extension ThirdReviewTests {
    /// 与恢复相反的方向：查询开始后才暂停，仍按正常模式完成并缓存。
    @Test func pausingAfterAQueryStartedKeepsItNormal() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = try FakeUpstream(delay: 0.1) { q, _ in reply(q) }, n = try FakeUpstream { q, _ in reply(q, ttl: 7) }
        let pool = try n.pool
        let r = Resolver(config: Config(), router: Router(pool: try p.pool), store: SnapshotStore(directory: dir)) { _ in pool }
        let q = try question("a.example")
        async let first = r.answer(q)
        try await waitForFirst(p)
        r.setPaused(true)
        #expect(await r.answer(q).answers[0].ttl == 7)
        // 已经暂停，客户端不能记太久，否则暂停迟迟不生效。
        #expect(await first.answers[0].ttl == 60)
        r.setPaused(false)
        #expect(r.cachedAnswer(q)?.answers[0].ttl ?? 0 > 7)
        #expect(p.queries.count == 1 && n.queries.count == 1)
    }
    /// 频繁切换时，热点 DNS 的回答一次也不能进入缓存。
    @Test func rapidTogglingNeverCachesNetworkAnswers() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let n = try FakeUpstream { q, _ in reply(q, ttl: 7) }
        let p = try FakeUpstream { q, _ in var a = reply(q); a.answers[0].data = [192, 0, 2, 88]; return a }
        let pool = try n.pool
        let r = Resolver(config: Config(), router: Router(pool: try p.pool), store: SnapshotStore(directory: dir)) { _ in pool }
        let toggler = Task { while !Task.isCancelled { r.setPaused(true); await Task.yield(); r.setPaused(false); await Task.yield() } }
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 { group.addTask { _ = await r.answer(try! question("h\(index).example")) } }
        }
        toggler.cancel()
        await toggler.value
        r.setPaused(false)
        for index in 0..<200 { #expect(await r.answer(try question("h\(index).example")).answers[0].data == [192, 0, 2, 88]) }
    }
    /// 刷新完成时，更晚发出但还没回来的查询仍可写入。
    @Test func refreshDoesNotCancelLaterQueries() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let step = OSAllocatedUnfairLock(initialState: 0)
        let p = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.aaaa { Thread.sleep(forTimeInterval: 0.15); return q.errorResponse(0) }
            let turn = step.withLock { $0 += 1; return $0 }
            if turn == 2 { Thread.sleep(forTimeInterval: 0.3) }
            var a = reply(q)
            a.answers[0].data = [192, 0, 2, UInt8(turn)]
            return a
        }
        let r = try resolver(p, directory: dir), q = try question("host.example")
        let job = Task { try? await r.refresh("host.example") }
        for _ in 0..<200 where p.queries.count < 2 { try await Task.sleep(for: .milliseconds(4)) }
        async let user = r.answer(q)
        #expect(await job.value != nil)
        #expect(await user.answers[0].data == [192, 0, 2, 2])
        #expect(await r.answer(q).answers[0].data == [192, 0, 2, 2])
    }
    @Test func skippedSnapshotEntriesDoNotUseUpCapacity() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = try FakeUpstream { q, _ in reply(q) }, router = Router(pool: try p.pool)
        var c = Config()
        c.cacheCapacity = 1
        let entries = try ["captive.apple.com", "kept.example"].map { CacheEntry(reply(try question($0)), minimumTTL: 3600) }
        try store.save(group: "default", identity: "ttl=3600\n" + router.identity, entries: entries)
        let r = Resolver(config: c, router: router, store: store)
        #expect(r.cachedAnswer(try question("kept.example")) != nil)
    }
}

/// 上游使用 UDP 时的大量并发，例如暂停期间。
@Suite struct DatagramTests {
    @Test func hundredsOfSimultaneousQueriesSucceed() async throws {
        let u = try FakeUpstream { q, _ in reply(q) }, pool = try u.pool
        let good = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<400 { group.addTask { (try? await pool.query(question("d\(index).example")))?.answers.count == 1 } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(good == 400)
    }
    @Test func silentRefusedAndCancelledQueriesEnd() async throws {
        let silent = try FakeUpstream { _, _ in nil }, started = Date(), q = try question("a.example")
        let upstream = try Upstream("udp://127.0.0.1:\(silent.port)", timeout: 0.2)
        await #expect(throws: DNSError.self) { try await upstream.query(q) }
        let slow = try Upstream("udp://127.0.0.1:\(silent.port)", timeout: 5)
        let task = Task { try await slow.query(q) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(await task.result.isFailure)
        // 没有服务的端口会马上失败，不必等到超时。
        await #expect(throws: DNSError.self) { try await Upstream("udp://127.0.0.1:1", timeout: 5).query(q) }
        #expect(Date().timeIntervalSince(started) < 3)
    }
    /// 路由器可能下发带网卡名的本地 IPv6 地址。
    @Test func linkLocalAddressesKeepTheirInterface() async throws {
        let server = socket(AF_INET6, SOCK_DGRAM, 0)
        defer { close(server) }
        var address = sockaddr_in6(), size = socklen_t(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(server, $0, size); getsockname(server, $0, &size) } }
        let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin6_port))!
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 2048), peer = sockaddr_in6(), length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let count = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(server, &buffer, buffer.count, 0, $0, &length) } }
            guard count > 0, let query = try? Message(Array(buffer[..<count])) else { return }
            let packet = reply(query, ttl: 9).encoded()
            _ = withUnsafePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(server, packet, packet.count, 0, $0, length) } }
        }
        let host = NWEndpoint.Host.ipv6(try #require(IPv6Address("fe80::1%lo0")))
        let packet = try question("a.example").encoded()
        let answer = try await withThrowingTaskGroup(of: Message.self) { group in
            group.addTask { try await Datagram.exchange(host, port, packet) { try? Message($0) } }
            group.addTask { try await Task.sleep(for: .seconds(10)); throw DNSError("timeout") }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        #expect(answer.answers[0].ttl == 9)
    }
    /// 编号不符的回答要忽略，继续等正确的那个。
    @Test func mismatchedRepliesAreIgnored() async throws {
        let server = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(server) }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(server, $0, size); getsockname(server, $0, &size) } }
        let port = UInt16(bigEndian: address.sin_port)
        async let answer = Upstream("udp://127.0.0.1:\(port)", timeout: 10).query(question("a.example"))
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 2048), peer = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(server, &buffer, buffer.count, 0, $0, &length) } }
            guard count > 0, let query = try? Message(Array(buffer[..<count])) else { return }
            var wrong = reply(query, ttl: 1)
            wrong.id &+= 1
            for packet in [[1, 2, 3], wrong.encoded(), reply(query, ttl: 9).encoded()] {
                _ = withUnsafePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(server, packet, packet.count, 0, $0, length) } }
            }
        }
        #expect(try await answer.answers[0].ttl == 9)
    }
}
private extension Result { var isFailure: Bool { if case .failure = self { true } else { false } } }

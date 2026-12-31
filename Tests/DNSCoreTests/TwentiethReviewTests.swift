import Foundation
import Testing
import os
@testable import DNSCore

/// 作废或没有缓存的回答不能让客户端记很久；缓存满时“不存在”仍然作废更早的查询；连续切换时查看会等到读完。
@Suite(.timeLimit(.minutes(1))) struct TwentiethReviewTests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() { try await Task.sleep(for: .milliseconds(3)) }
        try #require(condition())
    }
    private func ask(_ r: Resolver, _ query: Message, udp: Bool = true) async throws -> Message {
        try Message(try #require(await DNSServer.reply(r, query.encoded(), udp: udp)))
    }

    /// 旧查询在清除或刷新之后才收到回答：有新结果就用新的，否则只供这一次使用。
    @Test(arguments: ["none", "flush", "flushAll", "refresh"], [true, false])
    func lateAnswerIsNotKeptByClients(_ action: String, udp: Bool) async throws {
        let dir = temporary(), gate = DispatchSemaphore(value: 0), first = OSAllocatedUnfairLock(initialState: true)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.aaaa { return q.errorResponse(RCode.noError) }
            let old = first.withLock { value in defer { value = false }; return value }
            if old { _ = gate.wait(timeout: .now() + 5) }
            var message = reply(q, ttl: 30)
            message.answers[0].data[3] = old ? 1 : 2
            return message
        }
        var c = Config()
        c.minimumTTL = 21600; c.clientTTL = 86400
        let r = Resolver(config: c, router: Router(pool: try u.pool), store: SnapshotStore(directory: dir)), q = try question("wait.example")
        let pending = Task { try await ask(r, q, udp: udp) }
        try await waitUntil { u.queries.count == 1 }
        switch action {
        case "flush": _ = try await r.flush("wait.example")
        case "flushAll": _ = try await r.flushAll()
        case "refresh": _ = try await r.refresh("wait.example")
        default: break
        }
        gate.signal()
        let message = try await pending.value, answer = try #require(message.answers.first)
        #expect(message.id == q.id && message.questions == q.questions)
        #expect(answer.data.last == (action == "refresh" ? 2 : 1))
        if action.hasPrefix("flush") { #expect(answer.ttl == 0 && r.cachedAnswer(q) == nil) } else { #expect(answer.ttl > 21000) }
    }

    /// 清除后新查询失败，迟到的正常回答不能被这次失败顶掉，但也不能让客户端记住。
    @Test func lateAnswerIsPreferredToAFailure() async throws {
        let dir = temporary(), gate = DispatchSemaphore(value: 0), first = OSAllocatedUnfairLock(initialState: true)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            guard first.withLock({ value in defer { value = false }; return value }) else { return q.errorResponse(RCode.servFail) }
            _ = gate.wait(timeout: .now() + 5)
            return reply(q)
        }
        let r = Resolver(config: Config(), router: Router(pool: try u.pool), store: SnapshotStore(directory: dir)), q = try question("wait.example")
        let pending = Task { await r.answer(q) }
        try await waitUntil { u.queries.count == 1 }
        _ = try await r.flush("wait.example")
        #expect(await r.answer(q).rcode == RCode.servFail)
        gate.signal()
        let message = await pending.value
        #expect(message.rcode == RCode.noError && message.answers.first?.ttl == 0)
        #expect(r.cachedAnswer(q)?.rcode == RCode.servFail)
    }

    /// 转介，或带有 0 秒记录的回答都没有缓存，最长 60 秒；设置更短时按设置。
    @Test(arguments: ["referral", "zero"], [(3600, UInt32(60)), (7, 7)])
    func uncachedAnswersStayShort(_ kind: String, _ limit: (Int, UInt32)) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            if kind == "referral" { return BoundaryTests.referral(q) }
            var message = reply(q, ttl: 7200)
            message.additionals = [Record(name: try! DNSName("edge.example"), type: RRType.a, ttl: 0, data: [1, 2, 3, 4])]
            return message
        }
        var c = Config()
        c.clientTTL = limit.0
        let r = Resolver(config: c, router: Router(pool: try u.pool), store: SnapshotStore(directory: dir))
        var q = try question("ttl.example")
        if kind == "zero" { q.edns = EDNS(dnssecOK: true) }
        let answer = try await ask(r, q)
        #expect((answer.answers + answer.authorities).map(\.ttl).max() == limit.1)
        #expect(r.cachedAnswer(q) == nil)
    }

    /// 没有位置保存“不存在”，更早发出的同名查询也不能再写入旧地址。
    @Test(arguments: [false, true]) func denialCountsWithoutRoom(full: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), old = DispatchSemaphore(value: 0), denial = DispatchSemaphore(value: 0)
        defer { old.signal(); denial.signal(); try? FileManager.default.removeItem(at: dir) }
        let a = try question("gone.example"), aaaa = try question("gone.example", RRType.aaaa), name = a.questions[0].name
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.aaaa {
                _ = denial.wait(timeout: .now() + 5)
                return SingleFamilyTests.nothing(q, rcode: RCode.nxDomain)
            }
            if q.questions[0].name == name { _ = old.wait(timeout: .now() + 5) }
            return reply(q)
        }
        var c = Config()
        c.cacheCapacity = 1000
        let router = Router(pool: try u.pool)
        let entries = try (0..<999).map { CacheEntry(reply(try question("saved\($0).example")), minimumTTL: 3600) }
        try store.save(group: router.group, identity: "ttl=3600\n" + router.identity, entries: entries)
        var history = UsageHistory()
        history.restore(CacheKey(aaaa), .init(score: 9, updated: Date()))
        try store.saveHistory(group: "shared", history)
        let r = Resolver(config: c, router: router, store: store)
        let pending = Task { try await ask(r, a) }
        try await waitUntil { u.queries.count == 1 }
        let prefetch = Task { await r.prefetch(pause: .zero) }
        try await waitUntil { u.queries.count == 2 }
        if full { _ = await r.answer(try question("fill.example")) }
        denial.signal()
        await prefetch.value
        #expect((r.cachedAnswer(aaaa) == nil) == full)
        old.signal()
        #expect(try await pending.value.answers.first?.ttl == 0)
        #expect(r.cachedAnswer(a) == nil)
        try await r.save()
        #expect(Resolver(config: c, router: router, store: store).cachedAnswer(a) == nil)
    }

    /// 客户端发完查询立刻断开，不能让整个程序被 SIGPIPE 结束。没有处理好时，测试进程会直接退出。
    @Test func resetConnectionsAreHarmless() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }, q = try question("reset.example"), packet = q.encoded()
        let r = Resolver(config: Config(), router: Router(pool: try u.pool), store: SnapshotStore(directory: dir))
        _ = await r.answer(q)
        let server = try localServer(r)
        server.start()
        defer { server.stop() }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_port = server.port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        for _ in 0..<1500 {
            let client = socket(AF_INET, SOCK_STREAM, 0)
            var yes: Int32 = 1, reset = linger(l_onoff: 1, l_linger: 0)
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
            setsockopt(client, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
            _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            let bytes = [0, UInt8(packet.count)] + packet
            send(client, bytes, bytes.count, 0)
            close(client)
        }
        let answer = try await Upstream("tcp://127.0.0.1:\(server.port)", timeout: 5).query(q)
        #expect(answer.answers.count == 1)
    }

    /// 等待期间又切换了网络，查看要等新网络的缓存读完。
    @Test func showWaitsForTheLatestLoad() async throws {
        let dir = temporary(), started = (0..<2).map { _ in AsyncStream<Void>.makeStream() }, gates = (0..<2).map { _ in AsyncStream<Void>.makeStream() }
        defer { gates.forEach { $0.continuation.finish() }; try? FileManager.default.removeItem(at: dir) }
        let loads = OSAllocatedUnfairLock(initialState: 0)
        var store = SnapshotStore(directory: dir)
        store.beforeLoad = {
            let index = loads.withLock { value in defer { value += 1 }; return value }
            guard index < 2 else { return }
            started[index].continuation.finish()
            for await _ in gates[index].stream {}
        }
        let u = try FakeUpstream { q, _ in reply(q) }, c = FrequentDomainsTests.config(u), q = try question("shown.example")
        let lab = try FrequentDomainsTests.router(c, "Lab", u), cafe = try FrequentDomainsTests.router(c, "Cafe", u)
        try store.save(group: cafe.group, identity: "ttl=\(c.minimumTTL)\n" + cafe.identity, entries: [CacheEntry(reply(q), minimumTTL: 3600)])
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Office", u), store: store)
        let one = Task { await r.update(config: c, router: lab) }
        for await _ in started[0].stream {}
        let show = Task { try await r.show("shown.example") }
        try await Task.sleep(for: .milliseconds(50))
        let two = Task { await r.update(config: c, router: cafe) }
        for await _ in started[1].stream {}
        try await Task.sleep(for: .milliseconds(50))
        gates.forEach { $0.continuation.finish() }
        await one.value; await two.value
        #expect(try await show.value.contains("10.0.0.0"))
    }
}

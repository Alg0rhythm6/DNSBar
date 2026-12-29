import Foundation
import Network
import Testing
import os
@testable import DNSCore

/// 第五轮外部审查时发现的问题，防止再次出现。
@Suite struct FifthReviewTests {
    private static func negative(_ q: Message, code: UInt16, ttl: UInt32 = 60) -> Message {
        var out = q.errorResponse(code)
        out.authoritative = true
        out.authorities = [Record(name:try! DNSName("example"),type:RRType.soa,ttl:ttl,data:[UInt8](repeating:0,count:21)+[60])]
        return out
    }

    @Test func cancelledBeforeExchange() async throws {
        let u = try FakeUpstream { q,_ in reply(q) }
        let packet = try question("cancel.example").encoded()
        let port = try #require(NWEndpoint.Port(rawValue:u.port))
        let t = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Datagram.exchange(.ipv4(.loopback),port,packet) { try? Message($0) }
        }
        do { _ = try await t.value; Issue.record("Expected cancellation") } catch is CancellationError {}
        try await Task.sleep(for:.milliseconds(120))
        #expect(u.queries.count == 0)
    }

    @Test func cancelledBeforeUpstreamQuery() async throws {
        let u = try FakeUpstream { q,_ in reply(q) }
        let q = try question("cancel-upstream.example")
        let upstream = try Upstream("udp://127.0.0.1:\(u.port)",timeout:1)
        let t = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await upstream.query(q)
        }
        _ = await t.result
        try await Task.sleep(for:.milliseconds(120))
        #expect(u.queries.count == 0)
    }

    @Test func zeroTTLNegativeStopsOldFlightReuse() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let order = OSAllocatedUnfairLock(initialState:0), gate = DispatchSemaphore(value:0)
        defer { gate.signal() }
        let u = try FakeUpstream { q,_ in
            let n = order.withLock { $0 += 1; return $0 }
            if n == 1 { _ = gate.wait(timeout:.now()+1.65); return reply(q) }
            return Self.negative(q,code:RCode.nxDomain,ttl:0)
        }
        let q = try question("gone.example")
        let r = try resolver(u,directory:dir)
        let old = Task { await r.answer(q) }
        for _ in 0..<200 where order.withLock({$0}) == 0 { try await Task.sleep(for:.milliseconds(4)) }
        let started = order.withLock { $0 == 1 }
        try #require(started)
        _ = try? await r.refresh("gone.example")
        try #require(u.queries.count == 3)
        let next = Task { await r.answer(q) }
        for _ in 0..<150 {
            let hits = await r.usage().total.coalesced; if u.queries.count > 3 || hits > 0 { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        gate.signal()
        _ = await old.value
        let received = await next.value
        let stats = await r.usage()
        print("After zero TTL: RCODE",received.rcode,"queries",u.queries.count,"coalesced",stats.total.coalesced,"fresh",stats.fresh)
        #expect(received.rcode == RCode.nxDomain)
        #expect(stats.total.coalesced == 0)
        #expect(stats.fresh == 0)
    }

    @Test func negativeSupersedesOldA() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let count = OSAllocatedUnfairLock(initialState:0)
        let u = try FakeUpstream { q,_ in
            let first = count.withLock { $0 += 1; return $0 == 1 }
            return first ? reply(q) : Self.negative(q,code:RCode.nxDomain)
        }
        let r = try resolver(u,directory:dir), q = try question("gone.example")
        let first = await r.answer(q)
        let negative = await r.answer(try question("gone.example",RRType.aaaa))
        try #require(first.rcode == 0 && negative.rcode == 3)
        let last = await r.answer(q)
        #expect(last.rcode == 3)
    }

    @Test func noDataStillTypeScoped() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let u = try FakeUpstream { q,_ in
            q.questions[0].type == RRType.a ? reply(q) : Self.negative(q,code:RCode.noError)
        }
        let r = try resolver(u,directory:dir)
        let one = await r.answer(try question("ok.example",RRType.aaaa))
        let two = await r.answer(try question("ok.example"))
        #expect(one.answers.isEmpty && two.answers.count == 1 && u.queries.count == 2)
    }

    @Test func purgeOnlyOwnedFiles() throws {
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        let sub = dir.appendingPathComponent("history-other.plist",isDirectory:true)
        try FileManager.default.createDirectory(at:sub,withIntermediateDirectories:true)
        let sentinel = sub.appendingPathComponent("keep.txt")
        try Data("temporary test".utf8).write(to:sentinel)
        let other = dir.appendingPathComponent("history-unrelated.plist")
        try Data("temporary test".utf8).write(to:other)
        var history = UsageHistory()
        _ = history.record(CacheKey(try question("ok.example")),now:Date())
        try store.saveHistory(group:"default",history)
        try store.removeAllHistory()
        #expect(!FileManager.default.fileExists(atPath:store.historyURL("default").path))
        #expect(FileManager.default.fileExists(atPath:sentinel.path))
        #expect(FileManager.default.fileExists(atPath:other.path))
    }
}

extension FifthReviewTests {
    /// 有些服务器只对 AAAA 误报“不存在”，A 记录仍要能查到。
    @Test func brokenAAAADoesNotHideTheAddress() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in q.questions[0].type == RRType.a ? reply(q) : Self.negative(q, code: RCode.nxDomain) }
        let r = try resolver(u, directory: dir), a = try question("broken.example"), aaaa = try question("broken.example", RRType.aaaa)
        #expect(await r.answer(a).answers.count == 1)
        #expect(await r.answer(aaaa).rcode == RCode.nxDomain)
        #expect(await r.answer(a).answers.count == 1)
        #expect(r.cachedAnswer(a) != nil && r.cachedAnswer(aaaa) != nil)
        #expect(u.queries.count == 3)
    }
    /// “不存在”比较早发出、比较晚回来时，不能删掉期间查到的地址；也不影响其他域名。
    @Test func lateNXDomainKeepsNewerSiblings() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let u = try FakeUpstream { q, _ in
            if q.questions[0].type == RRType.a { return reply(q) }
            _ = gate.wait(timeout: .now() + 5)
            return Self.negative(q, code: RCode.nxDomain)
        }
        let r = try resolver(u, directory: dir), other = try question("other.example"), a = try question("late.example")
        _ = await r.answer(other)
        let slow = Task { await r.answer(try! question("late.example", RRType.aaaa)) }
        for _ in 0..<400 where u.queries.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        _ = await r.answer(a)
        gate.signal()
        #expect(await slow.value.rcode == RCode.nxDomain)
        #expect(r.cachedAnswer(a) != nil && r.cachedAnswer(other) != nil)
    }
    /// 读取快照期间已确认失效的记录，不能被快照带回来；其余的照常恢复。
    @Test func removedWhileLoadingStaysRemoved() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = try FakeUpstream { q, _ in reply(q) }, after = try FakeUpstream { q, _ in Self.negative(q, code: RCode.nxDomain, ttl: 0) }
        let q = try question("gone.example"), kept = try question("n7.example"), target = Router(pool: try after.pool)
        // 内容足够多，读取需要一段时间，才能在期间插入查询。
        let entries = try (0..<40_000).map { CacheEntry(reply(try question("n\($0).example")), minimumTTL: 3600) } + [CacheEntry(reply(q), minimumTTL: 3600)]
        try store.save(group: "default", identity: "ttl=3600\n" + target.identity, entries: entries)
        let r = Resolver(config: Config(), router: Router(pool: try before.pool), store: store)
        let finished = OSAllocatedUnfairLock(initialState: false)
        let switching = Task { await r.update(config: Config(), router: target); finished.withLock { $0 = true } }
        for index in 0..<2000 where after.queries.isEmpty { _ = await r.answer(try question("probe\(index).test")) }
        #expect(await r.answer(q).rcode == RCode.nxDomain)
        let interleaved = finished.withLock { !$0 }
        await switching.value
        #expect(interleaved, "查询没有落在读取期间，这次没有测到")
        #expect(r.cachedAnswer(q) == nil)
        #expect(r.cachedAnswer(kept) != nil)
    }
    @Test func purgeIncludesDeletedProfiles() throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        var history = UsageHistory()
        _ = history.record(CacheKey(try question("ok.example")), now: Date())
        for group in ["default", "profile:old", "profile:宿舍 5G/a"] { try store.saveHistory(group: group, history) }
        let link = dir.appendingPathComponent("history-profile%3Alink.plist")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/dev/null"))
        try store.removeAllHistory()
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [link.lastPathComponent])
    }
}

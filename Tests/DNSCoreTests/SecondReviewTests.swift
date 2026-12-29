import Foundation
import Testing
import os
@testable import DNSCore
@testable import HelperShared

/// 第二轮外部审查时发现的问题，防止再次出现。
@Suite struct SecondReviewTests {
    func seed(_ dir: URL, _ name: String = "host.example", type: UInt16 = 1) throws {
        var h = UsageHistory()
        h.restore(CacheKey(try question(name,type)), .init(score:10, updated:Date(), isInternal:false))
        try SnapshotStore(directory:dir).saveHistory(group:"default",h)
    }
    func waitForFirst(_ u: FakeUpstream) async throws {
        for _ in 0..<150 where u.queries.isEmpty { try await Task.sleep(for:.milliseconds(5)) }
        try #require(u.queries.count == 1)
    }

    @Test func manualRefreshStopsOnSwitch() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try FakeUpstream(delay:0.25) { q,_ in reply(q) }
        let b = try FakeUpstream { q,_ in reply(q) }
        let r = try resolver(a,directory:dir)
        let task = Task { try? await r.refresh("host.example") }
        try await waitForFirst(a)
        await r.update(config:Config(),router:Router(pool:try b.pool))
        let result = await task.value
        #expect(result == nil)
        #expect(await r.usage().fresh == 0)
        let types = a.queries.map { $0.questions[0].type }
        #expect(types == [1])
    }

    @Test func prefetchDoesNotOverwriteNewerAnswer() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        try seed(dir)
        let gate = DispatchSemaphore(value:0)
        defer { gate.signal() }
        let started = OSAllocatedUnfairLock(initialState:false)
        let u = try FakeUpstream { q,_ in
            let first = started.withLock { old in defer { old = true }; return !old }
            if first { _ = gate.wait(timeout:.now()+1.2) }
            var a = reply(q)
            a.answers[0].data = [192,0,2,first ? 1 : 2]
            return a
        }
        let r = try resolver(u,directory:dir)
        let job = Task { await r.prefetch(pause:.zero) }
        for _ in 0..<150 where !started.withLock({$0}) { try await Task.sleep(for:.milliseconds(5)) }
        let ready = started.withLock { $0 }
        try #require(ready)
        let q = try question("host.example")
        let foreground = await r.answer(q)
        gate.signal()
        await job.value
        let after = await r.answer(q)
        #expect(after.answers[0].data == foreground.answers[0].data)
    }

    @Test func disabledPrefetchFinishes() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        try seed(dir)
        let u = try FakeUpstream(delay:0.25) { q,_ in reply(q) }
        let r = try resolver(u,directory:dir)
        let job = Task { await r.prefetch(pause:.zero) }
        try await waitForFirst(u)
        var c = Config(); c.prefetch = false
        await r.update(config:c,router:Router(pool:try u.pool))
        await job.value
        #expect(await r.usage().fresh == 0)
        #expect(!FileManager.default.fileExists(atPath:SnapshotStore(directory:dir).historyURL("default").path))
    }

    @Test func historyIsPrivateAcrossTypes() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q,_ in reply(q) }
        var h = UsageHistory()
        let name = "host.lab.example"
        h.restore(CacheKey(try question(name,1)),.init(score:10, updated:Date(),isInternal:true))
        h.restore(CacheKey(try question(name,28)),.init(score:10,updated:Date(),isInternal:false))
        try SnapshotStore(directory:dir).saveHistory(group:"default",h)
        let r = try resolver(u,directory:dir)
        await r.prefetch(pause:.zero)
        let sent = u.queries.map { $0.questions[0].type }
        #expect(sent.isEmpty)
    }

    @Test func historyWireNameRoundTrip() throws {
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        var h = UsageHistory()
        let name = DNSName(wire:[3,97,46,98,3,108,97,98,0])
        let key = CacheKey(Message.query(name,type:1))
        h.restore(key,.init(score:5,updated:Date()))
        try store.saveHistory(group:"default",h)
        let after = try store.loadHistory(group:"default")
        #expect(after.items.keys.first?.name.wire == name.wire)
    }

    @Test func negativeRemainingTTL() throws {
        let q = try question("host.example")
        var a = q.errorResponse(3)
        a.authorities = [Record(name:try DNSName("example"),type:RRType.soa,ttl:600,data:[UInt8](repeating:0,count:21)+[30])]
        let t = Date(), e = CacheEntry(a,minimumTTL:3600,now:t)
        try #require(e.expiresAt.timeIntervalSince(t) == 30)
        let returned = e.response(to:q,now:t.addingTimeInterval(25))
        #expect(returned.authorities[0].ttl <= 5)
    }

    final class ChangingDNS: DNSBackend {
        func serviceID(of name: String) -> String { name }
        var servers = ["192.0.2.10"]
        func read(_ service:String) throws -> [String]? { servers }
        func write(_ service: String, _ list: [String], expecting: [String]) throws -> Bool {
            guard servers == expecting else { return false }
            servers = list == ["127.0.0.1"] ? ["192.0.2.20"] : list
            return true
        }
    }
    @Test func rollbackRespectsExternalDNS() throws {
        let dir = temporary(), backend = ChangingDNS()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup:dir.appendingPathComponent("backup.json"),backend:backend)
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(backend.servers == ["192.0.2.20"])
    }

    @Test func invalidBracketTail() throws {
        #expect(throws: DNSError.self) { try Upstream("udp://[2001:db8::1]5353",timeout:1) }
    }

    @Test func noLateOvercountAfterFlush() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        try seed(dir)
        let u = try FakeUpstream(delay:0.25) { q,_ in reply(q) }
        let r = try resolver(u,directory:dir)
        let job = Task { await r.prefetch(pause:.zero) }
        try await waitForFirst(u)
        _ = try await r.flushAll()
        await job.value
        let usage = await r.usage()
        #expect(usage.fresh == 0)
        #expect(usage.prefetched == 0)
    }
}

extension SecondReviewTests {
    @Test func secondUnreadableConfigPreservesFirstCopy() throws {
        let dir = temporary(), url = dir.appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at:dir) }
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        try Data("{first".utf8).write(to:url)
        let first = try #require(Config.keepUnreadable(url))
        try Data("{second".utf8).write(to:url)
        let second = try #require(Config.keepUnreadable(url))
        #expect(try String(contentsOf:first,encoding:.utf8) == "{first")
        #expect(try String(contentsOf:second,encoding:.utf8) == "{second")
    }
    @Test func lateFailureDoesNotBlockNextNetwork() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        try seed(dir)
        let a = try FakeUpstream(delay:0.25) { q,_ in q.errorResponse(2) }
        let b = try FakeUpstream { q,_ in reply(q) }
        let r = try resolver(a,directory:dir)
        let job = Task { await r.prefetch(pause:.zero) }
        try await waitForFirst(a)
        await r.update(config:Config(), router:Router(pool:try b.pool))
        await job.value
        try #require(await r.usage().frequentDomains == 1)
        await r.prefetch(pause:.zero)
        #expect(b.queries.count == 1)
    }
}

extension SecondReviewTests {
    /// 用户的查询更晚发出却失败时，不能盖掉后台已经得到的结果。
    @Test func lateFailureKeepsFreshAnswer() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        try seed(dir)
        let calls = OSAllocatedUnfairLock(initialState: 0), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let u = try FakeUpstream { q, _ in
            if calls.withLock({ $0 += 1; return $0 }) == 1 { Thread.sleep(forTimeInterval: 0.1); return reply(q) }
            _ = gate.wait(timeout: .now() + 1.2)
            return q.errorResponse(2)
        }
        let r = try resolver(u, directory: dir), q = try question("host.example")
        let job = Task { await r.prefetch(pause: .zero) }
        for _ in 0..<150 where calls.withLock({ $0 }) < 1 { try await Task.sleep(for: .milliseconds(5)) }
        async let foreground = r.answer(q)
        await job.value
        gate.signal()
        #expect(await foreground.rcode == 0)
        #expect(await r.answer(q).rcode == 0)
        #expect(calls.withLock { $0 } == 2)
    }
    @Test(arguments: [false, true]) func manualRefreshStopsOnClear(all: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream(delay: 0.15) { q, _ in reply(q) }, r = try resolver(u, directory: dir)
        let task = Task { try? await r.refresh("host.example") }
        try await waitForFirst(u)
        _ = all ? try await r.flushAll() : try await r.flush("host.example")
        #expect(await task.value == nil)
        #expect(u.queries.count == 1)
    }

    final class ScriptedDNS: DNSBackend {
        func serviceID(of name: String) -> String { name }
        var servers = ["192.0.2.10"], ignoresLocal = false, failsAfterWrite = false
        func read(_ service: String) throws -> [String]? {
            if failsAfterWrite, servers == ["127.0.0.1"] { throw TakeoverError("read") }
            return servers
        }
        func write(_ service: String, _ list: [String], expecting: [String]) throws -> Bool {
            guard servers == expecting else { return false }
            if !(ignoresLocal && list == ["127.0.0.1"]) { servers = list }
            return true
        }
    }
    @Test func rollbackCleansUpOrKeepsBackup() throws {
        let dir = temporary(), backend = ScriptedDNS()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup: dir.appendingPathComponent("backup.json"), backend: backend)
        // 系统没接受写入：设置还是原样，不留备份。
        backend.ignoresLocal = true
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(backend.servers == ["192.0.2.10"] && !t.isPending)
        // 写入后读不到当前值：保留备份，以后还能恢复。
        backend.ignoresLocal = false; backend.failsAfterWrite = true
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(t.isPending)
        backend.failsAfterWrite = false
        try t.restore()
        #expect(backend.servers == ["192.0.2.10"] && !t.isPending)
    }
    @Test func upstreamAddressForms() throws {
        for good in ["udp://2001:db8::1", "udp://[2001:db8::1]", "tcp://[2001:db8::1]:5353", "udp://192.0.2.1:53"] { _ = try Upstream(good, timeout: 1) }
        for bad in ["udp://[2001:db8::1]:", "udp://[2001:db8::1]x", "udp://192.0.2.1:+53", "udp://192.0.2.1:0", "udp://[2001:db8::1"] {
            #expect(throws: DNSError.self) { try Upstream(bad, timeout: 1) }
        }
    }
    @Test func damagedOrAmbiguousHistoryNamesAreSkipped() throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        func item(_ name: String?, _ wire: [UInt8]?) -> SnapshotStore.HistoryFile.Item {
            .init(name: name, wire: wire.map { Data($0) }, type: 1, klass: 1, score: 5, updated: Date(), isInternal: nil)
        }
        let items = [item("ok.example", nil), item("a\\046b.example", nil), item(nil, [3, 97]), item(nil, []), item(nil, [1, 97, 0, 9]), item(nil, [0xC0, 0]), item(nil, [1, 97, 0])]
        try store.write(SnapshotStore.HistoryFile(items: items), to: store.historyURL("default"))
        #expect(Set(try store.loadHistory(group: "default").items.keys.map(\.name.description)) == ["ok.example", "a"])
    }
    /// 带内部标记的那条先被忘掉后，同名的其他记录仍受保护。
    @Test func internalMarkOutlivesItsRecord() throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        var h = UsageHistory()
        let a = CacheKey(try question("host.lab.example")), aaaa = CacheKey(try question("host.lab.example", 28))
        h.restore(a, .init(score: 0.1, updated: Date(), isInternal: true))
        h.restore(aaaa, .init(score: 9, updated: Date(), isInternal: false))
        try store.saveHistory(group: "default", h)
        let loaded = try store.loadHistory(group: "default")
        #expect(loaded.items.count == 1 && loaded.isInternal(aaaa) == true)
    }
    /// 换网络还在读旧历史时关闭功能，旧历史不能再回来。
    @Test func turningOffWhileLoadingLeavesNoHistory() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q) }
        var c = Config()
        c.upstreams = ["udp://127.0.0.1:\(u.port)"]
        c.profiles = ["A", "B"].map { WifiProfile(name: $0, ssid: $0) }
        let on = c
        c.prefetch = false
        let off = c
        func router(_ ssid: String) throws -> Router { var n = NetworkContext(); n.ssid = ssid; return try Router(config: on, network: n) }
        for _ in 0..<20 {
            var h = UsageHistory()
            for i in 0..<300 { h.restore(CacheKey(try question("h\(i).example")), .init(score: 9, updated: Date(), isInternal: false)) }
            try store.saveHistory(group: "profile:B", h)
            let r = Resolver(config: on, router: try router("A"), store: store), b = try router("B")
            async let first: Void = r.update(config: on, router: b)
            async let second: Void = r.update(config: off, router: b)
            _ = await (first, second)
            await r.update(config: off, router: b)
            #expect(await r.usage().frequentDomains == 0)
            #expect(!FileManager.default.fileExists(atPath: store.historyURL("profile:B").path))
        }
    }
    @Test func unreadableCopiesAreReusedAndBounded() throws {
        let dir = temporary(), url = dir.appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in [1, 1, 2, 3, 4, 5, 6, 7] { try Data("{\(n)".utf8).write(to: url); #expect(Config.keepUnreadable(url) != nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("unreadable") }.count == 5)
    }
}

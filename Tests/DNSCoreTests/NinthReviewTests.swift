import Foundation
import os
import Testing
@testable import DNSCore
import HelperShared

@Suite struct NinthReviewTests {
    @Test(arguments: ["known", "unknown", "paused", "toggled"]) func retryBoundary(mode: String) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try FakeUpstream { _, _ in nil }
        let local = try FakeUpstream { q, _ in reply(q) }
        let external = try FakeUpstream { q, _ in reply(q) }
        var c = Config()
        c.upstreams = ["udp://127.0.0.1:\(external.port)"]
        c.profiles = [WifiProfile(name: "Office", ssid: "Office", domains: ["corp.example"])]
        var net = NetworkContext()
        net.ssid = "Office"
        let office = try Router(config: c, network: net, networkPool: old.pool)
        let r = Resolver(config: c, router: office, store: SnapshotStore(directory: dir))
        let q = try question("hr.corp.example")
        r.setPaused(mode == "paused" || mode == "toggled")
        let waiting = Task { await r.answer(q) }
        for _ in 0..<200 where old.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(old.queries.count == 1)
        r.setPaused(false)
        if mode == "toggled" { r.setPaused(true) }
        net.ssid = mode == "unknown" ? nil : "Cafe"
        net.fingerprint = "different network"
        let other = try Router(config: c, network: net, networkPool: local.pool)
        await r.update(config: c, router: other)
        let answer = await waiting.value
        #expect(answer.rcode == RCode.servFail)
        #expect(local.queries.isEmpty && external.queries.isEmpty)
        if mode == "unknown" {
            // 显式新请求仍按未知网络的兜底规则处理。
            let fresh = await r.answer(q)
            #expect(fresh.answers.count == 1)
            #expect(local.queries.count == 1 && external.queries.isEmpty)
        }
    }

    @Test(arguments: [false, true], [false, true]) func olderPositiveAfterNegative(sameType: Bool, askAgain: Bool) async throws {
        let dir = temporary(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); try? FileManager.default.removeItem(at: dir) }
        let first = OSAllocatedUnfairLock(initialState: true)
        let u = try FakeUpstream { q, _ in
            if q.dnssecOK {
                var neg = q.errorResponse(RCode.nxDomain)
                neg.authorities = [Record(name: try! DNSName("example"), type: RRType.soa, ttl: 60, data: [UInt8](repeating: 0, count: 21) + [60])]
                return neg
            }
            if !first.withLock({ value in defer { value = false }; return value }) { return reply(q, count: 2) }
            _ = gate.wait(timeout: .now() + 4)
            return reply(q)
        }
        let r = try resolver(u, directory: dir), a = try question("late.example")
        var newer = try question("late.example", sameType ? RRType.a : RRType.aaaa)
        newer.edns = EDNS(dnssecOK: true)
        let task = Task { await r.answer(a) }
        for _ in 0..<200 where u.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(u.queries.count == 1)
        let n = await r.answer(newer)
        try #require(n.rcode == RCode.nxDomain)
        if askAgain {
            let fresh = await r.answer(a)
            #expect(fresh.answers.count == 2)
        }
        gate.signal()
        let original = await task.value
        // 已经有更新的结果时，迟到的查询也改用它。
        #expect(original.answers.count == (askAgain ? 2 : 1))
        try #require(r.cachedAnswer(newer)?.rcode == RCode.nxDomain)
        if askAgain { #expect(r.cachedAnswer(a)?.answers.count == 2) }
        else { #expect(r.cachedAnswer(a) == nil) }
    }

    @Test(arguments: ["flush", "save", "control", "all", "leave"]) func partialSnapshot(action: String) async throws {
        let dir = temporary(), gate = AsyncStream<Void>.makeStream(), ready = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); try? FileManager.default.removeItem(at: dir) }
        var store = SnapshotStore(directory: dir)
        let first = OSAllocatedUnfairLock(initialState: true)
        store.beforeLoad = {
            guard first.withLock({ first in defer { first = false }; return first }) else { return }
            ready.continuation.finish()
            for await _ in gate.stream {}
        }
        let old = try FakeUpstream { q, _ in reply(q) }, new = try FakeUpstream { q, _ in reply(q) }
        let target = Router(pool: try new.pool), identity = "ttl=3600\n" + target.identity
        let keep = try question("keep.example"), drop = try question("drop.example")
        try store.save(group: target.group, identity: identity, entries: [keep, drop].map { CacheEntry(reply($0), minimumTTL: 3600) })
        let r = Resolver(config: Config(), router: Router(pool: try old.pool), store: store)
        let switching = Task { await r.update(config: Config(), router: target) }
        for await _ in ready.stream {}
        if action == "flush" { _ = try await r.flush("drop.example") }
        let added = try question("new.example")
        if action == "all" { _ = try await r.flushAll() }
        if action == "save" || action == "leave" { _ = await r.answer(added) }
        if action == "save" { try await r.save() }
        if action == "leave" { await r.update(config: Config(), router: Router(pool: try old.pool)) }
        gate.continuation.finish()
        await switching.value
        let disk = try store.load(group: target.group, identity: identity)
        var expected = [keep, drop]
        if action == "flush" { expected = [keep] }
        if action == "all" { expected = [] }
        if action == "save" || action == "leave" { expected.append(added) }
        #expect(Set(disk.map { CacheKey($0.message) }) == Set(expected.map(CacheKey.init)))
        #expect(disk.count == expected.count)
        if action == "leave" { await r.update(config: Config(), router: target) }
        for q in [keep, drop, added] {
            #expect((r.cachedAnswer(q) != nil) == expected.contains { CacheKey($0) == CacheKey(q) })
        }
    }

    @Test func failedApplicationAfterCommitRollsBack() throws {
        let dir = temporary(), backend = EighthReviewTests.Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup: dir.appendingPathComponent("backup"), backend: backend)
        backend.failApply = true
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(backend.persisted == ["192.0.2.1"])
        try #require(t.isPending)
        backend.failApply = false
        try t.restore()
        #expect(!t.isPending && backend.applied == ["192.0.2.1"])
    }

    @Test func precommitConflict() throws {
        final class Backend: DNSBackend {
            var servers = ["192.0.2.1"]
            func serviceID(of name: String) throws -> String { "A" }
            func read(_ id: String) throws -> [String]? { servers }
            func write(_ id: String, _ values: [String], expecting: [String]) throws -> Bool {
                if values == ["127.0.0.1"] {
                    servers = ["127.0.0.1"] // 锁失败前另一个程序已设置本机地址。
                    throw TakeoverError("simulated lock failure", commitState: .notCommitted)
                }
                guard servers == expecting else { return false }
                servers = values
                return true
            }
        }
        let dir = temporary(), backend = Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup: dir.appendingPathComponent("backup"), backend: backend)
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(backend.servers == ["127.0.0.1"])
        #expect(!t.isPending)
        try t.restore()
        #expect(backend.servers == ["127.0.0.1"])
    }
}

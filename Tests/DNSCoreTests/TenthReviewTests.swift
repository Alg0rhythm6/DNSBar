import Foundation
import Testing
import os
import HelperShared
@testable import DNSCore

@Suite struct TenthReviewTests {
    static func config(_ upstream: FakeUpstream) -> Config {
        var c = Config()
        c.upstreams = ["udp://127.0.0.1:\(upstream.port)"]
        c.profiles = [WifiProfile(name: "Office", ssid: "Office", domains: ["corp.example"])]
        return c
    }

    @Test(arguments: [true, false]) func unknownPrefetch(matched: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = try FakeUpstream { q, _ in reply(q) }, external = try FakeUpstream { q, _ in reply(q) }
        let c = Self.config(external)
        var net = NetworkContext()
        if matched { net.ssid = "Office" }
        let router = try Router(config: c, network: net, networkPool: local.pool)
        let key = CacheKey(try question("hr.corp.example"))
        var h = UsageHistory()
        h.restore(key, .init(score: 5, updated: Date()))
        try store.saveHistory(group: "internal:" + router.historyGroup, h)
        let r = Resolver(config: c, router: router, store: store)
        await r.prefetch(pause: .zero)
        #expect(local.queries.count == (matched ? 1 : 0))
        #expect(external.queries.isEmpty)
    }

    @Test(arguments: [true, false]) func pausedAcrossNetworks(stillPaused: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try FakeUpstream { _, _ in nil }, next = try FakeUpstream { q, _ in reply(q) }
        let external = try FakeUpstream { q, _ in reply(q) }
        let c = Self.config(external)
        var net = NetworkContext()
        net.ssid = "Office"
        let r = Resolver(config: c, router: try Router(config: c, network: net, networkPool: old.pool), store: SnapshotStore(directory: dir))
        r.setPaused(true)
        let q = try question("hr.corp.example")
        let pending = Task { await r.answer(q) }
        for _ in 0..<200 where old.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(old.queries.count == 1)
        r.setPaused(stillPaused)
        net.ssid = "Cafe"
        await r.update(config: c, router: try Router(config: c, network: net, networkPool: next.pool))
        let result = await pending.value
        #expect(result.rcode == RCode.servFail)
        #expect(next.queries.isEmpty && external.queries.isEmpty)
    }

    @Test(arguments: [true, false]) func partialCapacity(save: Bool) async throws {
        let dir = temporary(), gate = AsyncStream<Void>.makeStream(), ready = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); try? FileManager.default.removeItem(at: dir) }
        var store = SnapshotStore(directory: dir)
        store.beforeLoad = { ready.continuation.finish(); for await _ in gate.stream {} }
        let old = try FakeUpstream { q, _ in reply(q) }, next = try FakeUpstream { q, _ in reply(q) }
        var c = Self.config(next)
        c.cacheCapacity = 2
        c.servfailTTL = 0
        let target = Router(pool: try next.pool), identity = "ttl=3600\n" + target.identity
        let keep = try question("keep.example"), bad = try question("fail.example")
        let entries = [CacheEntry(bad.errorResponse(RCode.servFail), minimumTTL: 0, errorTTL: 30), CacheEntry(reply(keep), minimumTTL: 3600)]
        try store.save(group: target.group, identity: identity, entries: entries)
        let r = Resolver(config: c, router: Router(pool: try old.pool), store: store)
        let job = Task { [c] in await r.update(config: c, router: target) }
        for await _ in ready.stream {}
        _ = await r.answer(try question("new.example"))
        if save { try await r.save() }
        gate.continuation.finish()
        await job.value
        let disk = try store.load(group: target.group, identity: identity)
        if save {
            #expect(disk.count == 2)
            #expect(disk.allSatisfy { $0.message.rcode == RCode.noError })
        }
        #expect(r.cachedAnswer(keep) != nil)
        #expect(r.cachedAnswer(bad) == nil)
    }

    @Test(arguments: [true, false]) func manualNegative(midBatch: Bool) async throws {
        let dir = temporary(), first = DispatchSemaphore(value: 0), late = DispatchSemaphore(value: 0)
        defer { first.signal(); late.signal(); try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in
            if q.dnssecOK {
                _ = late.wait(timeout: .now() + 4)
                return reply(q)
            }
            if q.questions[0].type == RRType.a {
                _ = first.wait(timeout: .now() + 4)
                return q.errorResponse(RCode.noError)
            }
            var neg = q.errorResponse(RCode.nxDomain)
            neg.authorities = [Record(name: try! DNSName("example"), type: RRType.soa, ttl: 60, data: [UInt8](repeating: 0, count: 21) + [60])]
            return neg
        }
        let r = try resolver(u, directory: dir)
        var q = try question("late.example")
        q.edns = EDNS(dnssecOK: true)
        func waitFor(_ n: Int) async throws {
            for _ in 0..<200 where u.queries.count < n { try await Task.sleep(for: .milliseconds(5)) }
            try #require(u.queries.count == n)
        }
        var pending: Task<Message, Never>?
        if !midBatch { pending = Task { [q] in await r.answer(q) }; try await waitFor(1) }
        let refresh = Task { try await r.refresh("late.example") }
        try await waitFor(midBatch ? 1 : 2)
        if midBatch { pending = Task { [q] in await r.answer(q) }; try await waitFor(2) }
        first.signal()
        _ = try await refresh.value
        let aaaa = try question("late.example", RRType.aaaa)
        try #require(r.cachedAnswer(aaaa)?.rcode == RCode.nxDomain)
        late.signal()
        _ = await pending?.value
        #expect(r.cachedAnswer(q) == nil)
    }

    @Test func twoUnnamedNetworks() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try FakeUpstream { q, _ in reply(q) }, next = try FakeUpstream { q, _ in reply(q) }
        let external = try FakeUpstream { q, _ in reply(q) }
        let c = Self.config(external)
        var net = NetworkContext()
        net.fingerprint = "first"
        let r = Resolver(config: c, router: try Router(config: c, network: net, networkPool: old.pool), store: SnapshotStore(directory: dir))
        let q = try question("hr.corp.example")
        let now = Date()
        for seconds in [-10800.0, -7200.0, -3600.0] {
            _ = await r.answer(q)
            await r.recordUses(now: now.addingTimeInterval(seconds))
        }
        net.fingerprint = "second"
        await r.update(config: c, router: try Router(config: c, network: net, networkPool: next.pool))
        try #require(next.queries.isEmpty)
        await r.prefetch(now: now, pause: .zero)
        #expect(next.queries.isEmpty)
    }

    @Test(arguments: [true, false]) func uncertainCommit(recoveryFails: Bool) throws {
        final class Backend: DNSBackend {
            var servers = ["192.0.2.1"]
            var blockRecovery = false
            func serviceID(of name: String) -> String { "office" }
            func read(_ id: String) -> [String]? { servers }
            func write(_ id: String, _ values: [String], expecting: [String]) throws -> Bool {
                guard servers == expecting else { return false }
                if values == ["127.0.0.1"] {
                    servers = values
                    throw TakeoverError("commit result unknown")
                }
                if blockRecovery { throw TakeoverError("busy", commitState: .notCommitted) }
                servers = values
                return true
            }
        }
        let dir = temporary(), backend = Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backup = dir.appendingPathComponent("backup")
        let t = Takeover(backup: backup, backend: backend)
        backend.blockRecovery = recoveryFails
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(t.isPending == recoveryFails)
        #expect(backend.servers == (recoveryFails ? ["127.0.0.1"] : ["192.0.2.1"]))
        backend.blockRecovery = false
        try Takeover(backup: backup, backend: backend).restore()
        #expect(backend.servers == ["192.0.2.1"] && !t.isPending)
    }

    @Test func clearWhileSwitchingThenLeave() async throws {
        let dir = temporary(), gate = AsyncStream<Void>.makeStream(), ready = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish(); try? FileManager.default.removeItem(at: dir) }
        var store = SnapshotStore(directory: dir)
        let first = OSAllocatedUnfairLock(initialState: true)
        store.beforeLoad = {
            guard first.withLock({ value in defer { value = false }; return value }) else { return }
            ready.continuation.finish()
            for await _ in gate.stream {}
        }
        let upstream = try FakeUpstream { q, _ in reply(q) }
        let c = Self.config(upstream)
        var office = NetworkContext()
        office.ssid = "Office"
        let target = try Router(config: c, network: office, networkPool: upstream.pool)
        let initial = Router(pool: try upstream.pool)
        let drop = CacheKey(try question("drop.corp.example")), keep = CacheKey(try question("keep.corp.example"))
        var history = UsageHistory()
        for key in [drop, keep] { history.restore(key, .init(score: 5, updated: Date())) }
        try store.saveHistory(group: "internal:" + target.historyGroup, history)
        let r = Resolver(config: c, router: initial, store: store)
        let switching = Task { await r.update(config: c, router: target) }
        for await _ in ready.stream {}
        _ = try await r.flush("drop.corp.example")
        let newQuery = try question("added.corp.example")
        _ = await r.answer(newQuery)
        await r.update(config: c, router: initial)
        gate.continuation.finish()
        await switching.value
        let saved = try store.loadFrequentDomains()
        #expect(Set(try #require(saved.internals[target.historyGroup]).items.keys) == [keep, CacheKey(newQuery)])
        await r.update(config: c, router: target)
        await r.prefetch(pause: .zero)
        #expect(!upstream.queries.contains { CacheKey($0) == drop })
        #expect(upstream.queries.contains { CacheKey($0) == keep })
    }
}

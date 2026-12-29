import Foundation
import Localization
import Testing
import Network
import os
@testable import DNSCore

/// 第四轮外部审查时发现的问题，防止再次出现。
@Suite struct FourthReviewTests {
    @Test func scopeThroughUpstream() throws {
        try #require(IPv6Address("fe80::1%lo0") != nil)
        let upstream = try? Upstream("udp://[fe80::1%lo0]:53", timeout:1)
        #expect(upstream != nil)
    }
    @Test func scopeInNetworkSettings() throws {
        let list = NetworkReader.servers(manual: ["127.0.0.1"], original: ["fe80::1%lo0","192.0.2.1"], active: [], dhcp: [])
        let loaded = try UpstreamPool.system(list,timeout:1)
        let system = try #require(loaded)
        let host = try #require(IPv6Address(list[0].description))
        let expected = try #require(IPv6Address("fe80::1%lo0"))
        print("System pool:",system.identity,"interface:",host.interface?.name ?? "nil")
        #expect(host.interface?.index == expected.interface?.index)
        #expect(host.rawValue == expected.rawValue)
    }
    @Test func pausedPortalAfterDHCPDisappears() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let old = try FakeUpstream { q,_ in reply(q,ttl:8) }, publicDNS = try FakeUpstream { q,_ in reply(q) }
        let pool = try old.pool
        let online = OSAllocatedUnfairLock(initialState:true)
        let r = Resolver(config:Config(),router:Router(pool:try publicDNS.pool),store:SnapshotStore(directory:dir)) { _ in online.withLock { $0 } ? pool : nil }
        r.setPaused(true)
        let initial = await r.answer(try question("first.example"))
        try #require(initial.answers.first?.ttl == 8)
        online.withLock { $0 = false }
        let result = await r.answer(try question("captive.apple.com"))
        #expect(result.rcode == RCode.servFail)
        #expect(old.queries.count == 1)
        #expect(publicDNS.queries.isEmpty)
    }
    @Test func refreshSupersededReportsNoWrites() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let next = OSAllocatedUnfairLock(initialState:0)
        let gate = DispatchSemaphore(value:0)
        let fake = try FakeUpstream { q,_ in
            let i = next.withLock { $0 += 1; return $0 }
            if i == 1 { _ = gate.wait(timeout:.now()+1.5) }
            if q.questions[0].type == RRType.aaaa { return q.errorResponse(0) }
            var a = reply(q)
            a.answers[0].data = [192,0,2,UInt8(i)]
            return a
        }
        let r = try resolver(fake,directory:dir)
        let job = Task { try? await r.refresh("new.example") }
        for _ in 0..<200 where next.withLock({$0}) == 0 { try await Task.sleep(for:.milliseconds(4)) }
        let ready = next.withLock { $0 == 1 }
        try #require(ready)
        let q = try question("new.example")
        let foreground = await r.answer(q)
        gate.signal()
        let output = await job.value
        let cached = await r.answer(q)
        try #require(cached.answers.first?.data == [192,0,2,2])
        #expect(foreground.answers == cached.answers)
        print("Superseded:",output ?? "nil")
        #expect(output == nil || output?.contains("1") == false)
    }
    @Test func expiredRefreshDoesNotClaimSuccess() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let fake = try FakeUpstream { q,_ in
            if q.questions[0].type == RRType.aaaa {
                Thread.sleep(forTimeInterval:1.15)
                return q.errorResponse(0)
            }
            return reply(q,ttl:1)
        }
        let r = try resolver(fake, { $0.minimumTTL = 1 },directory:dir)
        let output = try? await r.refresh("short.example")
        let usage = await r.usage()
        print("Expired:",output ?? "nil", "fresh:",usage.fresh)
        #expect(output == nil || usage.fresh > 0)
    }
    @Test func staleAfterDirectNegative() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let fake = try FakeUpstream { q,_ in
            var negative = q.errorResponse(RCode.nxDomain)
            // 公共 DNS 转来的回答没有权威标志。
            negative.authoritative = false
            negative.authorities = [Record(name: q.questions[0].name, type: RRType.soa, ttl: 0, data: [UInt8](repeating:0,count:22))]
            return negative
        }
        let store = SnapshotStore(directory:dir), router = Router(pool:try fake.pool)
        var c = Config(); c.optimistic = true; c.minimumTTL = 1
        let q = try question("removed.example")
        try store.save(group:"default",identity:"ttl=1\n"+router.identity,entries:[CacheEntry(reply(q,ttl:1),minimumTTL:1)])
        let r = Resolver(config:c,router:router,store:store)
        try await Task.sleep(for:.milliseconds(1100))
        let first = await r.answer(q)
        try #require(first.rcode == 0)
        for _ in 0..<150 where fake.queries.isEmpty { try await Task.sleep(for:.milliseconds(5)) }
        try #require(fake.queries.count == 1)
        try await Task.sleep(for:.milliseconds(130))
        let second = await r.answer(q)
        #expect(second.rcode == RCode.nxDomain)
    }
    @Test func portalHandoffWhilePaused() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let a = try FakeUpstream { q,_ in reply(q,ttl:7) }, b = try FakeUpstream { q,_ in reply(q,ttl:9) }
        let selected = OSAllocatedUnfairLock(initialState:try a.pool)
        let r = Resolver(config:Config(),router:Router(pool:try a.pool),store:SnapshotStore(directory:dir)) { _ in selected.withLock { $0 } }
        r.setPaused(true)
        _ = await r.answer(try question("before.example"))
        let newPool = try b.pool
        selected.withLock { $0 = newPool }
        let portal = await r.answer(try question("captive.apple.com"))
        try #require(portal.answers.first?.ttl == 9)
        let login = await r.answer(try question("login.example"))
        #expect(login.answers.first?.ttl == 9)
    }
}

extension FourthReviewTests {
    /// 过期后先返回旧地址，再按上游的新回答决定旧地址能不能继续用。
    private func secondAnswer(_ handler: @escaping @Sendable (Message) -> Message) async throws -> Message {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = try FakeUpstream { q, _ in handler(q) }, store = SnapshotStore(directory: dir), router = Router(pool: try fake.pool)
        var c = Config()
        c.optimistic = true
        c.minimumTTL = 1
        c.servfailTTL = 0
        let q = try question("old.example")
        let old = CacheEntry(reply(q, ttl: 1), minimumTTL: 1)
        try store.save(group: "default", identity: "ttl=1\n" + router.identity, entries: [old])
        let r = Resolver(config: c, router: router, store: store)
        // 快照不保存已过期的记录，只能等它自然过期。
        try await Task.sleep(for: .milliseconds(1100))
        try #require(await r.answer(q).answers.count == 1)
        for _ in 0..<200 where fake.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        return await r.answer(q)
    }
    @Test func conclusiveAnswersEndStaleRecords() async throws {
        #expect(try await secondAnswer { $0.errorResponse(RCode.nxDomain) }.rcode == RCode.nxDomain)
        #expect(try await secondAnswer { $0.errorResponse(RCode.noError) }.answers.isEmpty)
    }
    @Test func failuresAndReferralsKeepStaleRecords() async throws {
        #expect(try await secondAnswer { $0.errorResponse(RCode.servFail) }.answers.count == 1)
        #expect(try await secondAnswer { $0.errorResponse(5) }.answers.count == 1)
        #expect(try await secondAnswer { q in
            var referral = q.errorResponse(RCode.noError)
            referral.authorities = [Record(name: q.questions[0].name, type: RRType.ns, ttl: 60, data: [0])]
            return referral
        }.answers.count == 1)
    }
    /// 较早发出、较晚回来的“不存在”，不能删掉后来查到的地址。
    @Test func lateNegativeDoesNotRemoveNewerAnswer() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let turn = OSAllocatedUnfairLock(initialState: 0), gate = DispatchSemaphore(value: 0)
        let fake = try FakeUpstream { q, _ in
            if turn.withLock({ $0 += 1; return $0 }) > 1 { return reply(q) }
            _ = gate.wait(timeout: .now() + 5)
            return q.errorResponse(RCode.nxDomain)
        }
        let r = try resolver(fake, directory: dir), q = try question("host.example")
        let job = Task { try? await r.refresh("host.example") }
        for _ in 0..<400 where turn.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await r.answer(q).answers.count == 1)
        gate.signal()
        _ = await job.value
        #expect(r.cachedAnswer(q)?.answers.count == 1)
    }
    @Test func refreshRemovesRecordsThatNoLongerExist() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gone = OSAllocatedUnfairLock(initialState: false)
        let fake = try FakeUpstream { q, _ in gone.withLock { $0 } ? q.errorResponse(RCode.nxDomain) : reply(q) }
        let r = try resolver(fake, directory: dir), q = try question("host.example")
        _ = await r.answer(q)
        gone.withLock { $0 = true }
        #expect(try await r.refresh("host.example").contains(tr("已删除", "removed")))
        #expect(await r.answer(q).rcode == RCode.nxDomain)
    }
}

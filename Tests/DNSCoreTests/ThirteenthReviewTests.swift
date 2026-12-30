import Foundation
import Testing
@testable import DNSCore

@Suite struct ThirteenthReviewTests {
    @Test(arguments: [false, true]) func restoredFailures(_ restart: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q,_ in reply(q) }, router = Router(pool:try u.pool)
        var c = Config()
        c.servfailTTL = 30
        let q = try question("fail.example")
        let item = CacheEntry(q.errorResponse(RCode.servFail),minimumTTL:0,errorTTL:30)
        try store.save(group:router.group,identity:"ttl=3600\n"+router.identity,entries:[item])
        let initial = Resolver(config:c,router:router,store:store)
        try #require(initial.cachedAnswer(q)?.rcode == RCode.servFail)
        c.servfailTTL = 0
        let r = restart ? Resolver(config:c,router:router,store:store) : initial
        if !restart { await r.update(config:c,router:router) }
        try #require(r.cachedAnswer(q) == nil)
        try await r.save()
        c.servfailTTL = 30
        await r.update(config:c,router:router)
        try await r.save()
        let again = Resolver(config:c,router:router,store:store)
        let hit = again.cachedAnswer(q) != nil
        #expect(!hit)
    }

    @Test(arguments: ["snapshot","otherFile","folder","default"]) func migration(_ kind: String) throws {
        let dir = temporary(), fm = FileManager.default, store = SnapshotStore(directory: dir)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = store.url(kind == "default" ? "default" : "profile:Office")
        var marker = url
        switch kind {
        case "snapshot","default": try store.save(group:kind == "default" ? "default" : "profile:Office", identity:"old", entries:[])
        case "otherFile": try Data("user notes".utf8).write(to:url)
        default:
            try fm.createDirectory(at:url,withIntermediateDirectories:true)
            marker = url.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to:marker)
        }
        let u = try FakeUpstream { q,_ in reply(q) }
        _ = Resolver(config:Config(),router:try Router(pool:u.pool),store:store)
        let exists = fm.fileExists(atPath:marker.path)
        #expect(exists == (kind != "snapshot"))
    }

    @Test(arguments: [100, 300]) func mailExchange(_ count: Int) async throws {
        let q = try question("mail.example",RRType.mx)
        var raw = q.errorResponse(0).encoded()
        raw[6] = UInt8(count >> 8); raw[7] = UInt8(count & 255)
        let target = try DNSName(String(repeating:String(repeating:"m",count:50)+".",count:4)+"example").wire
        let offset = raw.count + 14
        for n in 0..<count {
            let host = n == 0 ? target : [UInt8(192),UInt8(offset)]
            raw += [192,12,0,15,0,1,0,0,0,60,0,UInt8(host.count+2)]
            raw += [UInt8(n >> 8), UInt8(n & 255)] + host
        }
        let m = try Message(raw)
        try #require(m.answers.count == count)
        try #require(m.answers.allSatisfy { $0.data.dropFirst(2).elementsEqual(target) })
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        let u = try FakeUpstream { q,_ in reply(q) }, router = Router(pool:try u.pool)
        try store.save(group:router.group,identity:"ttl=3600\n"+router.identity,entries:[CacheEntry(m,minimumTTL:1)])
        let r = Resolver(config:Config(),router:router,store:store)
        let result = await DNSServer.reply(r,q.encoded(),udp:false)
        let tcp = try Message(#require(result))
        try #require(u.queries.isEmpty)
        try #require(r.cachedAnswer(q)?.answers.count == count)
        #expect(tcp.answers.count == count)
    }

    @Test(arguments: [false,true]) func capacityChange(_ shrink: Bool) async throws {
        let dir = temporary(), store = SnapshotStore(directory:dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        let u = try FakeUpstream { q,_ in reply(q) }, router = Router(pool:try u.pool)
        var c = Config()
        c.cacheCapacity = 3
        let r = Resolver(config:c,router:router,store:store)
        for i in 1...3 { _ = await r.answer(try question("a\(i).example")) }
        try await r.save()
        if shrink { c.cacheCapacity = 1 }
        await r.update(config:c,router:router)
        try await r.save()
        let memory = await r.usage().fresh
        let disk = try store.load(group:router.group,identity:"ttl=3600\n"+router.identity).count
        c.cacheCapacity = 3
        await r.update(config:c,router:router)
        try await r.save()
        let restored = await Resolver(config:c,router:router,store:store).usage().fresh
        #expect(disk == memory && restored == memory)
    }

    /// 切换到另一个网络时，按现在的设置舍弃的失败记录也要从磁盘删除。
    @Test func failuresDroppedWhenSwitchingNetworks() async throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), u = try FakeUpstream { q, _ in reply(q) }
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = FrequentDomainsTests.config(u)
        c.servfailTTL = 0
        let office = try FrequentDomainsTests.router(c, "Office", u), q = try question("fail.corp.example")
        let identity = "ttl=\(c.minimumTTL)\n" + office.identity
        try store.save(group: office.group, identity: identity, entries: [CacheEntry(q.errorResponse(RCode.servFail), minimumTTL: 0, errorTTL: 30), CacheEntry(reply(try question("ok.corp.example")), minimumTTL: 60)])
        let r = Resolver(config: c, router: try FrequentDomainsTests.router(c, "Cafe", u), store: store)
        await r.update(config: c, router: office)
        try await r.save()
        #expect(try store.load(group: office.group, identity: identity).map { $0.message.questions[0].name.description } == ["ok.corp.example"])
    }

    /// 链接和损坏的文件都不删，链接指向的内容也不受影响。
    @Test func cleanupLeavesLinksAndDamagedFiles() throws {
        let dir = temporary(), store = SnapshotStore(directory: dir), files = FileManager.default
        defer { try? files.removeItem(at: dir) }
        try store.save(group: "profile:Office", identity: "old", entries: [])
        try store.save(group: "elsewhere", identity: "old", entries: [])
        try files.createSymbolicLink(at: store.url("profile:Link"), withDestinationURL: store.url("elsewhere"))
        try PropertyListEncoder().encode(["items": "other"]).write(to: store.url("profile:Damaged"))
        store.removeNamedCaches()
        #expect(try Set(files.contentsOfDirectory(atPath: dir.path)) == ["cache-elsewhere.plist", "cache-profile%3ALink.plist", "cache-profile%3ADamaged.plist"])
    }
}

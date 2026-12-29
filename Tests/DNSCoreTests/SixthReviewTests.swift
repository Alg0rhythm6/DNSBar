import Foundation
import Testing
import os
import SystemConfiguration
@testable import DNSCore
@testable import HelperShared

/// 第六轮外部审查和自查发现的问题，防止再次出现。
@Suite struct SixthReviewTests {
    @Test(arguments:[true,false]) func bootstrapTTL(legacy:Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let u = try FakeUpstream { q,_ in reply(q,ttl:1) }
        var c = Config()
        c.upstreams = ["https://doh.example/dns-query"]
        c.optimistic = !legacy
        let router = try Router(config:c,network:NetworkContext(),networkPool:u.pool)
        let store = SnapshotStore(directory:dir), q = try question("doh.example")
        if legacy {
            let old = CacheEntry(reply(q,ttl:1),minimumTTL:3600,now:Date().addingTimeInterval(-10))
            try store.save(group:router.group,identity:"ttl=3600\n"+router.identity,entries:[old])
        }
        let r = Resolver(config:c,router:router,store:store)
        if !legacy {
            let first = await r.answer(q)
            try #require(first.answers.first?.ttl == 1)
            try await Task.sleep(for:.milliseconds(1100))
        }
        let cached = r.cachedAnswer(q)
        #expect(cached == nil)
    }
    @Test(arguments:[UInt16(1),UInt16(44)]) func siblingInvalidation(type:UInt16) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let u = try FakeUpstream { q,_ in
            if q.questions[0].type == RRType.aaaa {
                var n = q.errorResponse(RCode.nxDomain)
                n.authorities = [Record(name:try! DNSName("example"),type:RRType.soa,ttl:60,data:[UInt8](repeating:0,count:21)+[60])]
                return n
            }
            var positive = reply(q)
            if type == 44 { positive.answers = [Record(name:q.questions[0].name,type:44,ttl:60,data:[1,2]+[UInt8](repeating:1,count:32))] }
            return positive
        }
        let r = try resolver(u,directory:dir), q = try question("gone.example",type)
        _ = await r.answer(q)
        try #require(r.cachedAnswer(q)?.answers.first?.type == type)
        let negative = await r.answer(try question("gone.example",RRType.aaaa))
        try #require(negative.rcode == RCode.nxDomain)
        #expect(r.cachedAnswer(q) == nil)
    }
}

extension SixthReviewTests {
    @Test func noRetryAfterRouterChange() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let original = try FakeUpstream { _,_ in nil }
        let next = try FakeUpstream { q,_ in reply(q) }
        let q = try question("before-change.example")
        let r = try resolver(original,directory:dir)
        let started = Task { await r.answer(q) }
        for _ in 0..<200 where original.queries.isEmpty { try await Task.sleep(for:.milliseconds(2)) }
        try #require(original.queries.count == 1)
        await r.update(config:Config(),router:Router(pool:try next.pool))
        try #require(original.queries.count == 1)
        let after = await r.answer(q)
        try #require(after.rcode == 0 && next.queries.count == 1)
        _ = await started.value
        #expect(original.queries.count == 1)
        #expect(r.cachedAnswer(q)?.rcode == 0)
    }
}

extension SixthReviewTests {
    /// 两个网络位置各有一个“Wi-Fi”。只在内存里修改，不影响真实的系统设置。
    @Test(arguments: [false, true]) func restoresInTheOriginalLocation(otherLocal: Bool) throws {
        let dir = temporary(), file = dir.appendingPathComponent("preferences.plist").path
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func location(_ name: String, _ servers: [String]) -> [String: Any] {
            ["UserDefinedName": name, "Network": ["Service": [name: ["__LINK__": "/NetworkServices/\(name)"]], "Global": ["IPv4": ["ServiceOrder": [name]]]]]
        }
        func service(_ dns: [String: Any]) -> [String: Any] {
            ["UserDefinedName": "Wi-Fi", "DNS": dns, "IPv4": ["ConfigMethod": "DHCP"], "Interface": ["DeviceName": "en0", "Hardware": "AirPort", "Type": "Ethernet", "UserDefinedName": "Wi-Fi"]]
        }
        let other = otherLocal ? ["127.0.0.1"] : ["198.51.100.1"]
        let settings: [String: Any] = [
            "CurrentSet": "/Sets/A", "Sets": ["A": location("A", []), "B": location("B", [])],
            "NetworkServices": ["A": service(["ServerAddresses": ["192.0.2.1"], "SearchDomains": ["corp.example"]]), "B": service(["ServerAddresses": other])],
        ]
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0).write(to: URL(fileURLWithPath: file))
        let draft = try #require(SCPreferencesCreate(nil, "test" as CFString, file as CFString))
        let system = SystemDNS(draft: draft), takeover = Takeover(backup: dir.appendingPathComponent("backup.json"), backend: system)
        #expect(try system.serviceID(of: "Wi-Fi") == "A")
        try takeover.activate("Wi-Fi")
        #expect(try system.read("A") == ["127.0.0.1"] && system.read("B") == other)
        // 用户切换到另一个位置。
        SCPreferencesSetValue(draft, "CurrentSet" as CFString, "/Sets/B" as CFString)
        #expect(try system.serviceID(of: "Wi-Fi") == "B")
        #expect(try system.legacyServiceID(of: "Wi-Fi") == nil)
        try takeover.restore()
        #expect(try system.read("A") == ["192.0.2.1"] && system.read("B") == other && !takeover.isPending)
        // 搜索域等其他设置不变；改回自动配置时只去掉服务器地址。
        #expect(try !system.write("A", [], expecting: ["127.0.0.1"]))
        #expect(try system.write("A", [], expecting: ["192.0.2.1"]))
        #expect(try system.read("A") == [])
        let services = try #require(SCPreferencesGetValue(draft, "NetworkServices" as CFString) as? [String: [String: Any]])
        #expect((services["A"]?["DNS"] as? [String: Any])?["SearchDomains"] as? [String] == ["corp.example"])
        #expect(try system.read("missing") == nil)
        #expect(throws: TakeoverError.self) { _ = try system.write("missing", [], expecting: []) }
    }

    /// 交给系统的 TTL 很短，DNSBar 自己仍按设置保存。
    @Test func clientsKeepAnswersOnlyBriefly() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q, ttl: q.questions[0].name.description.hasPrefix("short") ? 7 : 300) }
        let r = try resolver(u, directory: dir), long = try question("long.example"), short = try question("short.example")
        for udp in [true, false] {
            let answer = try Message(try #require(await DNSServer.reply(r, long.encoded(), udp: udp)))
            #expect(answer.answers[0].ttl == 60)
        }
        #expect(r.cachedAnswer(long)?.answers[0].ttl ?? 0 > 3000)
        r.setPaused(true)
        let direct = try Message(try #require(await DNSServer.reply(try resolver(u, directory: dir), short.encoded(), udp: true)))
        #expect(direct.answers[0].ttl <= 60)
    }

    /// 旧网络没有回答时，正在等待的客户端改由新网络回答，不必等到超时。
    @Test(arguments: [false, true]) func waitingClientsMoveToTheNewNetwork(direct: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let silent = try FakeUpstream { _, _ in nil }, next = try FakeUpstream { q, _ in reply(q) }
        let r = try resolver(silent, directory: dir)
        // 带 CD 标志的查询不经过缓存。
        let q = try { var q = try question("moving.example"); q.checkingDisabled = direct; return q }()
        let waiting = (0..<3).map { _ in Task { await r.answer(q) } }
        for _ in 0..<400 where silent.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let started = Date()
        await r.update(config: Config(), router: Router(pool: try next.pool))
        for task in waiting { #expect(await task.value.answers.count == 1) }
        #expect(Date().timeIntervalSince(started) < 1)
        #expect(next.queries.count == (direct ? 3 : 1))
        #expect(await r.usage().upstreamFailures == 0)
    }
    /// 只改缓存时间时，在途的查询照常等到原来的回答。
    @Test func unrelatedSettingsDoNotStopQueries() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream(delay: 0.2) { q, _ in reply(q) }
        let r = try resolver(u, directory: dir), q = try question("steady.example")
        let waiting = Task { await r.answer(q) }
        for _ in 0..<400 where u.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        var c = Config(); c.minimumTTL = 7200
        await r.update(config: c, router: Router(pool: try u.pool))
        #expect(await waiting.value.answers.count == 1 && u.queries.count == 1)
    }
    /// 读取快照期间得知域名不存在，快照里它的其他类型也不再恢复。
    @Test func goneWhileLoadingCoversEveryType() async throws {
        let dir = temporary(), gate = AsyncStream<Void>.makeStream()
        var store = SnapshotStore(directory: dir)
        store.beforeLoad = { for await _ in gate.stream {} }
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = try FakeUpstream { q, _ in reply(q) }, after = try FakeUpstream { q, _ in
            var n = q.errorResponse(RCode.nxDomain)
            n.authorities = [Record(name: try! DNSName("example"), type: RRType.soa, ttl: 60, data: [UInt8](repeating: 0, count: 21) + [60])]
            return n
        }
        let target = Router(pool: try after.pool), old = try question("gone.example", 44)
        var positive = reply(old)
        positive.answers = [Record(name: old.questions[0].name, type: 44, ttl: 60, data: [1, 2, 3])]
        let entries = [CacheEntry(reply(try question("n7.example")), minimumTTL: 3600), CacheEntry(positive, minimumTTL: 3600)]
        try store.save(group: "default", identity: "ttl=3600\n" + target.identity, entries: entries)
        let r = Resolver(config: Config(), router: Router(pool: try before.pool), store: store)
        let switching = Task { await r.update(config: Config(), router: target) }
        for index in 0..<2000 where after.queries.isEmpty { _ = await r.answer(try question("probe\(index).test")) }
        #expect(await r.answer(try question("gone.example")).rcode == RCode.nxDomain)
        gate.continuation.finish()
        await switching.value
        #expect(r.cachedAnswer(old) == nil)
        #expect(r.cachedAnswer(try question("n7.example")) != nil)
    }
}

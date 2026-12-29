import Foundation
import HelperShared
import Testing
import os
@testable import DNSCore

/// 通读源码时发现的问题，防止再次出现。
@Suite struct SelfReviewTests {
    @Test func lostDatagramsAreSentAgain() async throws {
        let turn = OSAllocatedUnfairLock(initialState: 0)
        let upstream = try FakeUpstream { q, _ in turn.withLock { $0 += 1; return $0 } == 1 ? nil : reply(q) }
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pool = try UpstreamPool([Upstream("udp://127.0.0.1:\(upstream.port)", timeout: 10)])
        let r = Resolver(config: Config(), router: Router(pool: pool), store: SnapshotStore(directory: dir)), started = Date()
        #expect(await r.answer(try question("a.example")).answers.count == 1)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(upstream.queries.count == 2)
        // 重发的是同一个查询，迟到的回答也能对上。
        #expect(Set(upstream.queries.map(\.id)).count == 1)
    }
    @Test func finishedQueriesAreNotSentAgain() async throws {
        let upstream = try FakeUpstream { q, _ in q.questions[0].type == RRType.a ? reply(q) : nil }
        let endpoint = "udp://127.0.0.1:\(upstream.port)"
        _ = try await Upstream(endpoint, timeout: 5).query(question("a.example"))
        await #expect(throws: DNSError.self) { try await Upstream(endpoint, timeout: 0.5).query(question("b.example", RRType.aaaa)) }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(upstream.queries.count == 2)
    }

    /// 可以改名和删除服务的假系统设置。
    private final class Services: DNSBackend {
        var names = ["id-1": "Wi-Fi"], dns: [String: [String]] = ["id-1": ["192.0.2.1"]], readable = true
        func serviceID(of name: String) throws -> String {
            guard let found = names.first(where: { $0.value == name })?.key else { throw TakeoverError("missing \(name)") }
            return found
        }
        func read(_ id: String) throws -> [String]? {
            guard readable else { throw TakeoverError("unreadable") }
            return dns[id]
        }
        func write(_ id: String, _ servers: [String], expecting: [String]) throws -> Bool {
            guard dns[id] == expecting else { return false }
            dns[id] = servers
            return true
        }
    }
    private func takeover(_ body: (Takeover, Services) throws -> Void) throws {
        let dir = temporary(), system = Services()
        defer { try? FileManager.default.removeItem(at: dir) }
        let value = Takeover(backup: dir.appendingPathComponent("backup.json"), backend: system)
        try value.activate("Wi-Fi")
        #expect(system.dns["id-1"] == ["127.0.0.1"])
        try body(value, system)
    }
    @Test func renamedServiceIsRestored() throws {
        try takeover { value, system in
            system.names["id-1"] = "Home"
            try value.restore()
            #expect(system.dns["id-1"] == ["192.0.2.1"] && !value.isPending)
            try value.activate("Home")
            #expect(system.dns["id-1"] == ["127.0.0.1"])
        }
    }
    @Test func nameReusedByAnotherServiceIsNotTouched() throws {
        try takeover { value, system in
            system.names = ["id-1": "Old", "id-2": "Wi-Fi"]
            system.dns["id-2"] = ["198.51.100.1"]
            try value.restore()
            #expect(system.dns == ["id-1": ["192.0.2.1"], "id-2": ["198.51.100.1"]])
        }
    }
    @Test func deletedServiceNeedsNoRestore() throws {
        try takeover { value, system in
            system.names = ["id-2": "Ethernet"]; system.dns = ["id-2": []]
            try value.restore()
            #expect(!value.isPending)
            try value.activate("Ethernet")
        }
    }
    /// 读不到系统设置不等于服务已删除，备份必须留着。
    @Test func unreadableSettingsKeepTheBackup() throws {
        try takeover { value, system in
            system.readable = false
            #expect(throws: TakeoverError.self) { try value.restore() }
            #expect(value.isPending)
            system.readable = true
            try value.restore()
            #expect(system.dns["id-1"] == ["192.0.2.1"])
        }
    }
    @Test func backupsFromOlderVersionsStillLoad() throws {
        let old = try JSONDecoder().decode(DNSBackup.self, from: Data(#"{"service":"Wi-Fi","servers":["192.0.2.1"]}"#.utf8))
        #expect(old == DNSBackup(service: "Wi-Fi", servers: ["192.0.2.1"]))
    }
    /// 只读取真实的系统设置。
    @Test func systemServicesCanBeRead() throws {
        #expect(try SystemDNS().read("no-such-service") == nil)
        #expect(throws: TakeoverError.self) { try SystemDNS().serviceID(of: "no such service") }
        if let id = try? SystemDNS().serviceID(of: "Wi-Fi") { #expect(try SystemDNS().read(id) != nil) }
    }

    /// DoH 上游的域名按原来的 TTL 缓存，其他域名仍按最小 TTL 延长。
    @Test func upstreamHostNamesKeepTheirTTL() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let network = try FakeUpstream { q, _ in reply(q, ttl: 7) }
        var c = Config()
        c.upstreams = ["https://doh.example/dns-query"]
        c.profiles = [WifiProfile(name: "p", ssid: "Test", domains: ["internal.example"])]
        var context = NetworkContext()
        context.ssid = "Test"
        let router = try Router(config: c, network: context, networkPool: network.pool)
        let r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir))
        #expect(await r.answer(try question("DoH.example")).answers[0].ttl == 7)
        #expect(await r.answer(try question("a.internal.example")).answers[0].ttl == 3600)
        _ = try await r.refresh("doh.example")
        #expect(r.cachedAnswer(try question("doh.example"))?.answers[0].ttl ?? 0 <= 7)
    }

    @Test func bootstrapServersReplaceTheNetworkDNS() throws {
        var c = Config(), network = NetworkContext()
        network.dnsServers = [IPAddress("192.0.2.53")!]
        c.upstreams = ["https://doh.example/dns-query"]
        let name = try DNSName("doh.example"), automatic = try Router(config: c, network: network)
        #expect(try automatic.select(name).identity == "udp://192.0.2.53")
        c.bootstrapServers = ["9.9.9.9", "2620:fe::fe"]
        try c.validate()
        let chosen = try Router(config: c, network: network)
        #expect(try chosen.select(name).identity == "udp://9.9.9.9\nudp://[2620:fe::fe]")
        // 只影响上游自己的域名。
        #expect(try chosen.select(DNSName("www.example")).identity == "https://doh.example/dns-query")
        // 换了解析方式，旧缓存不再使用。
        #expect(chosen.identity != automatic.identity)
        for wrong in ["dns.example", "127.0.0.1", "::1", "9.9.9.9:53"] {
            c.bootstrapServers = [wrong]
            #expect(throws: DNSError.self) { try c.validate() }
        }
    }
    /// 没用到 DoH 域名时，这项设置不影响缓存；旧设置文件里没有它也能读取。
    @Test func bootstrapServersAreOptional() throws {
        var c = Config()
        let before = try Router(config: c, network: NetworkContext()).identity
        c.bootstrapServers = ["9.9.9.9"]
        #expect(try Router(config: c, network: NetworkContext()).identity == before)
        #expect(try Config.decode(Data(#"{"timeout":7}"#.utf8)).bootstrapServers.isEmpty)
        #expect(try Config.decode(JSONEncoder().encode(c)) == c)
    }
}

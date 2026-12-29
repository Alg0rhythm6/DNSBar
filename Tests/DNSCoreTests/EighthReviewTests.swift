import Foundation
import SystemConfiguration
import Testing
@testable import HelperShared
@testable import DNSCore

@Suite struct EighthReviewTests {
    final class Backend: DNSBackend {
        var persisted = ["192.0.2.1"], applied = ["192.0.2.1"]
        var failApply = false, concurrentChange = false
        func serviceID(of name: String) throws -> String { "B" }
        func read(_ id: String) throws -> [String]? { persisted }
        func write(_ id: String, _ servers: [String], expecting: [String]) throws -> Bool {
            if concurrentChange {
                persisted = ["198.51.100.1"]
                applied = persisted
                concurrentChange = false
            }
            guard persisted == expecting else { return false }
            persisted = servers
            if failApply { throw TakeoverError("simulated apply failure", commitState: .committed) }
            applied = persisted
            return true
        }
    }

    @Test func failedApplyRetry() throws {
        let dir = temporary(), b = Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup: dir.appendingPathComponent("backup"), backend: b)
        try t.activate("Wi-Fi")
        b.failApply = true
        #expect(throws: TakeoverError.self) { try t.restore() }
        try #require(t.isPending)
        b.failApply = false
        try t.restore()
        #expect(!t.isPending && b.applied == ["192.0.2.1"])
    }

    @Test func concurrentActivation() throws {
        let dir = temporary(), b = Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup: dir.appendingPathComponent("backup"), backend: b)
        b.concurrentChange = true
        #expect(throws: TakeoverError.self) { try t.activate("Wi-Fi") }
        #expect(!t.isPending && b.applied == ["198.51.100.1"])
    }

    @Test func originalServersRequireMatchingID() {
        let backup = DNSBackup(service: "Wi-Fi", servers: ["192.0.2.1"], serviceID: "A")
        #expect(backup.servers(for: "A") == backup.servers)
        #expect(backup.servers(for: "B") == nil)
        #expect(DNSBackup(service: "Wi-Fi", servers: backup.servers).servers(for: "A") == nil)
    }

    @Test func concurrentRestore() throws {
        let dir = temporary(), b = Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Takeover(backup: dir.appendingPathComponent("backup"), backend: b)
        try t.activate("Wi-Fi")
        b.concurrentChange = true
        try t.restore()
        #expect(b.applied == ["198.51.100.1"])
    }

    @Test func legacyBackup() throws {
        let dir = temporary(), b = Backend()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("backup")
        try JSONEncoder().encode(DNSBackup(service: "Wi-Fi", servers: ["192.0.2.1"])).write(to: url)
        b.persisted = ["198.51.100.1"]
        let t = Takeover(backup: url, backend: b)
        #expect(throws: TakeoverError.self) { try t.restore() }
        #expect(t.isPending)
    }

    @Test(arguments: [true, false], [true, false]) func internalReroute(direct: Bool, stillInternal: Bool) async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try FakeUpstream { _,_ in nil }, next = try FakeUpstream { q,_ in reply(q) }
        var c = Config()
        c.upstreams = ["udp://127.0.0.1:\(next.port)"]
        c.profiles = [WifiProfile(name: "Office", ssid: "Office", domains: ["corp.example"])]
        var net = NetworkContext()
        net.ssid = "Office"
        let original = try Router(config: c, network: net, networkPool: old.pool)
        var q = try question("hr.corp.example")
        q.checkingDisabled = direct
        try #require(original.isInternal(q.questions[0].name))
        let r = Resolver(config: c, router: original, store: SnapshotStore(directory: dir))
        let task = Task { [q] in await r.answer(q) }
        for _ in 0..<200 where old.queries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(old.queries.count == 1 && next.queries.isEmpty)
        net.ssid = stillInternal ? "Office" : "Cafe"
        let changed = try Router(config: c, network: net, networkPool: stillInternal ? next.pool : nil)
        try #require(changed.isInternal(q.questions[0].name) == stillInternal)
        await r.update(config: c, router: changed)
        let result = await task.value
        #expect(result.rcode == (stillInternal ? RCode.noError : RCode.servFail))
        #expect(next.queries.count == (stillInternal ? 1 : 0))
    }

    @Test func unrelatedChangePreservesBootstrap() async throws {
        let dir = temporary()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try FakeUpstream { q, _ in reply(q, ttl: 120) }
        var c = Config()
        c.upstreams = ["https://doh.example/dns-query"]
        c.servfailTTL = 0
        let router = try Router(config: c, network: NetworkContext(), networkPool: u.pool)
        let r = Resolver(config: c, router: router, store: SnapshotStore(directory: dir))
        let q = try question("doh.example")
        _ = await r.answer(q)
        try #require(r.cachedAnswer(q) != nil)
        c.syncInterval += 10
        await r.update(config: c, router: router)
        #expect(r.cachedAnswer(q) != nil)
    }
}

extension EighthReviewTests {
    /// 没有编号的旧备份：名称唯一时，仍指向本机就恢复，已被改成别的地址就清掉备份；有同名服务时保留。
    @Test(arguments: [(["127.0.0.1"], false), (["9.9.9.9"], false), (["9.9.9.9"], true)])
    func legacyBackupWithRealSettings(current: [String], duplicated: Bool) throws {
        let dir = temporary(), file = dir.appendingPathComponent("preferences.plist"), backup = dir.appendingPathComponent("backup.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let service: [String: Any] = [
            "UserDefinedName": "Wi-Fi", "DNS": ["ServerAddresses": current], "IPv4": ["ConfigMethod": "DHCP"],
            "Interface": ["DeviceName": "en0", "Hardware": "AirPort", "Type": "Ethernet", "UserDefinedName": "Wi-Fi"],
        ]
        func location(_ id: String) -> [String: Any] {
            ["UserDefinedName": id, "Network": ["Service": [id: ["__LINK__": "/NetworkServices/\(id)"]], "Global": ["IPv4": ["ServiceOrder": [id]]]]]
        }
        let ids = duplicated ? ["A", "B"] : ["A"]
        let settings: [String: Any] = [
            "CurrentSet": "/Sets/A", "Sets": Dictionary(uniqueKeysWithValues: ids.map { ($0, location($0)) }),
            "NetworkServices": Dictionary(uniqueKeysWithValues: ids.map { ($0, service) }),
        ]
        try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0).write(to: file)
        try JSONEncoder().encode(DNSBackup(service: "Wi-Fi", servers: ["192.0.2.1"])).write(to: backup)
        let system = SystemDNS(draft: try #require(SCPreferencesCreate(nil, "test" as CFString, file.path as CFString)))
        let takeover = Takeover(backup: backup, backend: system)
        if duplicated {
            #expect(throws: TakeoverError.self) { try takeover.restore() }
            #expect(try takeover.isPending && system.read("A") == current && system.read("B") == current)
        } else {
            try takeover.restore()
            #expect(try !takeover.isPending && system.read("A") == (current == ["127.0.0.1"] ? ["192.0.2.1"] : current))
            // 之后能重新接管。
            try takeover.activate("Wi-Fi")
            #expect(try system.read("A") == ["127.0.0.1"])
        }
    }
}

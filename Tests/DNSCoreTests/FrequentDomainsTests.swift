import Foundation
import Testing
@testable import DNSCore

/// 公共域名的使用历史由所有网络共用；配置里的内部域名另外按网络保存。
@Suite struct FrequentDomainsTests {
    let dir = temporary()
    var store: SnapshotStore { SnapshotStore(directory: dir) }
    static func config(_ upstream: FakeUpstream) -> Config {
        var c = Config()
        c.upstreams = ["udp://127.0.0.1:\(upstream.port)"]
        c.profiles = [WifiProfile(name: "Office", ssid: "Office", domains: ["corp.example"]), WifiProfile(name: "Lab", ssid: "Lab", domains: ["lab.example"])]
        return c
    }
    static func router(_ c: Config, _ ssid: String?, _ local: FakeUpstream) throws -> Router {
        var net = NetworkContext()
        net.ssid = ssid
        return try Router(config: c, network: net, networkPool: local.pool)
    }
    static func history(_ names: [String], score: Double = 5, updated: Date = Date()) throws -> UsageHistory {
        var h = UsageHistory()
        for name in names { h.restore(CacheKey(try question(name)), .init(score: score, updated: updated)) }
        return h
    }
    static func names(_ history: UsageHistory?) -> Set<String> { Set(history?.items.keys.map(\.name.description) ?? []) }
    static func asked(_ upstream: FakeUpstream) -> Set<String> { Set(upstream.queries.map { $0.questions[0].name.description }) }
    func load() throws -> FrequentDomains { try store.loadFrequentDomains() }

    @Test func publicDomainsFollowInternalOnesStay() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }, local = try FakeUpstream { q, _ in reply(q) }
        let c = Self.config(open), office = try Self.router(c, "Office", local), cafe = try Self.router(c, "Cafe", local)
        let r = Resolver(config: c, router: office, store: store), now = Date()
        for hours in [-3.0, -2, -1] {
            for name in ["www.example", "hr.corp.example", "pc.lab.example"] { _ = await r.answer(try question(name)) }
            await r.recordUses(now: now.addingTimeInterval(hours * 3600))
        }
        #expect(await r.usage().frequentDomains == 2)
        // 换到没有配置的网络：公共域名马上可以刷新，内部域名哪里都不发。
        let before = local.queries.count
        await r.update(config: c, router: cafe)
        #expect(await r.usage().frequentDomains == 1)
        let sent = open.queries.count
        await r.prefetch(now: now, pause: .zero)
        #expect(open.queries.dropFirst(sent).map { $0.questions[0].name.description } == ["www.example"])
        #expect(local.queries.count == before)
        // 磁盘上也分开；另一个配置里的域名即使在这里走了公共上游，也不记录。
        try await r.save()
        let saved = try load()
        #expect(Self.names(saved.shared) == ["www.example"])
        #expect(Self.names(saved.internals[office.historyGroup]) == ["hr.corp.example"])
        // 重启后回到原来的网络，内部域名仍算常用。
        #expect(await Resolver(config: c, router: office, store: store).usage().frequentDomains == 2)
    }

    /// 旧版本的文件里公共域名和内部域名混在一起，直接删除，重新记录。
    @Test func oldFilesAreDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }, c = Self.config(open)
        for group in ["default", "profile:Office", "profile:gone"] { try store.saveHistory(group: group, try Self.history(["www.example", "hr.corp.example"])) }
        try store.save(FrequentDomains(shared: try Self.history(["new.example"]), internals: [:]))
        // 损坏的文件不影响其他的。
        try Data("x".utf8).write(to: store.historyURL("internal:profile:Lab"))
        let r = Resolver(config: c, router: try Self.router(c, "Office", open), store: store)
        #expect(await r.usage().frequentDomains == 1)
        await r.prefetch(pause: .zero)
        #expect(Self.asked(open) == ["new.example"])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == [store.historyURL("shared").lastPathComponent, store.historyURL("internal:profile:Lab").lastPathComponent])
    }

    @Test func domainsAddedToTheConfigLeaveThePublicHistory() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }
        var c = Self.config(open)
        try store.save(FrequentDomains(shared: try Self.history(["www.example", "new.site.example"]), internals: [:]))
        let r = Resolver(config: c, router: try Self.router(c, "Cafe", open), store: store)
        #expect(await r.usage().frequentDomains == 2)
        c.profiles[0].domains.append("site.example")
        let router = try Self.router(c, "Cafe", open)
        await r.update(config: c, router: router)
        #expect(await r.usage().frequentDomains == 1)
        #expect(Self.names(try load().shared) == ["www.example"])
    }

    /// 正在积累的数量按域名计，不含已经常用的，也不含别的网络的内部域名。
    @Test func countsDomainsStillBeingLearned() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }, c = Self.config(open)
        var shared = try Self.history(["often.example"])
        for (name, type) in [("often.example", RRType.aaaa), ("once.example", RRType.a), ("once.example", RRType.aaaa), ("two.example", RRType.a)] {
            shared.restore(CacheKey(try question(name, type)), .init(score: 1, updated: Date()))
        }
        try store.save(FrequentDomains(shared: shared, internals: [c.profiles[0].historyGroup: try Self.history(["hr.corp.example"], score: 1), c.profiles[1].historyGroup: try Self.history(["pc.lab.example"], score: 1)]))
        let r = Resolver(config: c, router: try Self.router(c, "Office", open), store: store)
        var usage = await r.usage()
        #expect(usage.frequentDomains == 1 && usage.learningDomains == 3)
        await r.update(config: c, router: try Self.router(c, "Cafe", open))
        usage = await r.usage()
        #expect(usage.frequentDomains == 1 && usage.learningDomains == 2)
    }

    @Test func clearingAndTurningOff() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let open = try FakeUpstream { q, _ in reply(q) }
        var c = Self.config(open)
        let office = try Self.router(c, "Office", open), internals = [c.profiles[0].historyGroup: try Self.history(["hr.corp.example"]), c.profiles[1].historyGroup: try Self.history(["pc.lab.example"])]
        try store.save(FrequentDomains(shared: try Self.history(["www.example", "b.example"]), internals: internals))
        let r = Resolver(config: c, router: office, store: store)
        // 清除一个域名对所有网络都有效。
        _ = try await r.flush("www.example")
        _ = try await r.flush("pc.lab.example")
        var saved = try load()
        #expect(Self.names(saved.shared) == ["b.example"] && Self.names(saved.internals[c.profiles[1].historyGroup]).isEmpty)
        // 清空：公共记录和当前网络的内部记录，其他网络的保留。
        try store.save(FrequentDomains(shared: try Self.history(["b.example"]), internals: internals))
        let second = Resolver(config: c, router: office, store: store)
        _ = try await second.flushAll()
        saved = try load()
        #expect(Self.names(saved.shared).isEmpty && Self.names(saved.internals[office.historyGroup]).isEmpty)
        #expect(Self.names(saved.internals[c.profiles[1].historyGroup]) == ["pc.lab.example"])
        // 关闭功能删除全部。
        c.prefetch = false
        await second.update(config: c, router: office)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.hasPrefix("history-") })
    }
}

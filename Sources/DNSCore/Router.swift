import Foundation
import Localization

public struct NetworkContext: Hashable, Sendable {
    /// 区分未命名网络，避免不同网络共用缓存。
    public var fingerprint = ""
    public var ssid: String?
    public var dnsServers: [IPAddress] = []
    public var searchDomains: [String] = []
    public init() {}
}

public struct Router: Sendable {
    struct Route: Sendable {
        let suffix: DNSName; let pool: UpstreamPool?
        /// 属于当前配置。否则只是可能属于当前网络，照样不发给公共上游，但不记入这个配置的历史。
        var isOwn = true
    }

    /// macOS 用它检测 Wi-Fi 是否需要登录。只有当前网络的 DNS 在登录前能回答，结果登录后还会变，所以不缓存。
    static let captivePortal = try! DNSName("captive.apple.com")
    /// 先比较长度，普通域名几乎没有额外开销。
    static func isCaptivePortal(_ name: DNSName) -> Bool {
        name.wire.count == captivePortal.wire.count && name.lowercased == captivePortal
    }

    /// 只在局域网里有意义的名称和私有地址的反向查询（RFC 6303、6761、8375）。公共 DNS 回答不了，还会看到设备名称。
    private static let localSuffixes: [DNSName] = {
        let names = ["localhost", "local", "localdomain", "lan", "home", "home.arpa", "corp", "internal", "intranet", "private",
                     "10.in-addr.arpa", "127.in-addr.arpa", "254.169.in-addr.arpa", "168.192.in-addr.arpa",
                     "c.f.ip6.arpa", "d.f.ip6.arpa", "8.e.f.ip6.arpa", "9.e.f.ip6.arpa", "a.e.f.ip6.arpa", "b.e.f.ip6.arpa"]
            + (16...31).map { "\($0).172.in-addr.arpa" } + (64...127).map { "\($0).100.in-addr.arpa" }
        return names.map { try! DNSName($0) }
    }()
    private static let localTopLabels = Set(localSuffixes.map { topLabel($0) })
    private static func topLabel(_ name: DNSName) -> ArraySlice<UInt8> {
        var index = 0, last = 0
        while name.wire[index] != 0 { last = index; index += Int(name.wire[index]) + 1 }
        return name.wire[last...]
    }
    /// 由当前网络的 DNS 回答，不发给公共上游，也不缓存：换网络后含义不同，设备地址也常变。
    /// 配置里写明的内部域名和 DoH 上游的主机名按各自的规则处理。
    func isLocalNetwork(_ name: DNSName) -> Bool {
        let name = name.lowercased
        guard name != .root, bootstrap[name] == nil, !isInternal(name) else { return false }
        // 只有一段的名称，例如 printer。
        if Int(name.wire[0]) + 2 == name.wire.count { return true }
        // 先比较最后一段，普通域名不必逐个比较。
        return Self.localTopLabels.contains(Self.topLabel(name)) && Self.localSuffixes.contains { name.isWithin($0) }
    }

    let publicPool: UpstreamPool
    let networkPool: UpstreamPool?
    let routes: [Route]
    /// 未识别网络上的兜底规则只处理新请求，不能承接之前网络的内部查询。
    let hasMatchedProfile: Bool
    /// 所有配置里的内部域名，包括当前没有生效的。
    let internalSuffixes: [DNSName]
    let bootstrap: [DNSName: UpstreamPool]
    /// 缓存分组名称，每组一个快照文件。
    public let group: String
    /// 配置改名仍沿用原历史；删除后同名新建，或改用于别的网络，则另起一份。以 `group` 开头。
    let historyGroup: String
    /// 上游、规则或网络变化后，旧答案不能继续使用。
    public let identity: String

    public init(pool: UpstreamPool) {
        hasMatchedProfile = false
        publicPool = pool; networkPool = nil; routes = []; internalSuffixes = []; bootstrap = [:]; group = "default"; historyGroup = "default"; identity = pool.identity
    }

    public init(config: Config, network: NetworkContext) throws { try self.init(config: config, network: network, networkPool: nil) }

    /// 测试时可以指定网络 DNS，因为本机地址平时会被排除。
    init(config: Config, network: NetworkContext, networkPool given: UpstreamPool?) throws {
        let timeout = Double(config.timeout)
        func systemPool(_ servers: [IPAddress]) throws -> UpstreamPool? { try UpstreamPool.system(servers, timeout: timeout) }
        publicPool = try UpstreamPool(config.upstreams.map { try Upstream($0, timeout: timeout) })
        networkPool = try given ?? systemPool(network.dnsServers)

        let names = publicPool.upstreams.compactMap(\.bootstrapName)
        if names.isEmpty {
            bootstrap = [:]
        } else {
            // 指定了就只用指定的，不再依赖当前网络的 DNS。
            let pool = try systemPool(config.bootstrapServers.compactMap(IPAddress.init)) ?? networkPool ?? UpstreamPool([Upstream("udp://1.1.1.1", timeout: timeout), Upstream("udp://8.8.8.8", timeout: timeout)])
            bootstrap = Dictionary(names.map { ($0, pool) }, uniquingKeysWith: { first, _ in first })
        }

        let profile = config.selectedProfile(ssid: network.ssid, searchDomains: network.searchDomains)
        // 无法确认网络时，已配置的内部域名仍只交给当前网络，不泄漏给公共上游。
        hasMatchedProfile = profile != nil
        let uncertain = profile == nil && network.ssid == nil
        var routes: [Route] = []
        for item in profile.map({ [$0] }) ?? (uncertain ? config.profiles : []) {
            let fixed = uncertain ? [] : item.dnsServers.compactMap(IPAddress.init)
            let pool = fixed.isEmpty ? networkPool : try systemPool(fixed)
            for domain in item.domains { routes.append(Route(suffix: try DNSName(domain).lowercased, pool: pool)) }
        }
        // 读不到 SSID，又有几个配置的搜索域相同时，不能确定选对了，其余配置的内部域名也只交给当前网络。
        let chosen = routes.map(\.suffix)
        let alternatives = config.alternativeProfiles(ssid: network.ssid, searchDomains: network.searchDomains)
        for item in alternatives {
            for domain in item.domains {
                let suffix = try DNSName(domain).lowercased
                if !chosen.contains(where: suffix.isWithin) { routes.append(Route(suffix: suffix, pool: networkPool, isOwn: false)) }
            }
        }
        self.routes = routes.sorted { $0.suffix.labelCount > $1.suffix.labelCount }
        internalSuffixes = try config.profiles.flatMap(\.domains).map { try DNSName($0).lowercased }
        group = profile?.cacheGroup ?? "default"
        historyGroup = profile?.historyGroup ?? "default"
        var parts = [publicPool.identity, profile == nil ? "network:\(network.ssid ?? "")|\(network.fingerprint)" : historyGroup]
        // 不能确定是哪一个网络时，换了地方要重新查询，即使两处的 DNS 地址相同。
        if !alternatives.isEmpty { parts.append("network:|\(network.fingerprint)") }
        parts += self.routes.map { "\($0.suffix)=\($0.pool?.identity ?? "unavailable")" }
        // 网络原有 DNS 变化后，上游主机名的地址要重新解析。
        parts += bootstrap.map { "bootstrap:\($0.key)=\($0.value.identity)" }.sorted()
        identity = parts.joined(separator: "\n--\n")
    }

    /// 当前由内部域名规则处理。
    func isInternal(_ name: DNSName) -> Bool {
        let name = name.lowercased
        return routes.contains { name.isWithin($0.suffix) }
    }
    /// 属于已识别的配置，可以记入它的历史并提前刷新。
    func isOwnInternal(_ name: DNSName) -> Bool {
        let name = name.lowercased
        return hasMatchedProfile && routes.contains { $0.isOwn && name.isWithin($0.suffix) }
    }
    /// 属于任何一个配置的内部域名，包括当前没有生效的。
    func isConfigured(_ name: DNSName) -> Bool {
        let name = name.lowercased
        return internalSuffixes.contains { name.isWithin($0) }
    }

    public func select(_ name: DNSName) throws -> UpstreamPool {
        let name = name.lowercased
        if Self.isCaptivePortal(name) {
            guard let networkPool else { throw DNSError(tr("网络 DNS 暂不可用，登录检测没有发送到公共上游", "The network DNS is unavailable; the login check was not sent to public upstreams")) }
            return networkPool
        }
        // 内部域名规则优先：即使它也是上游主机名，也不能交给公共 DNS。
        if let route = routes.first(where: { name.isWithin($0.suffix) }) {
            guard let pool = route.pool else { throw DNSError(tr("\(route.suffix) 的网络 DNS 暂不可用，未发送到公共上游", "The network DNS for \(route.suffix) is unavailable; the query was not sent to public upstreams")) }
            return pool
        }
        if let pool = bootstrap[name] { return pool }
        if isLocalNetwork(name) {
            guard let networkPool else { throw DNSError(tr("网络 DNS 暂不可用，局域网名称没有发送到公共上游", "The network DNS is unavailable; the local name was not sent to public upstreams")) }
            return networkPool
        }
        return publicPool
    }
}

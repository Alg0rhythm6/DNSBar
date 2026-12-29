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
    struct Route: Sendable { let suffix: DNSName; let pool: UpstreamPool? }

    /// macOS 用它检测 Wi-Fi 是否需要登录。只有当前网络的 DNS 在登录前能回答，结果登录后还会变，所以不缓存。
    static let captivePortal = try! DNSName("captive.apple.com")
    /// 先比较长度，普通域名几乎没有额外开销。
    static func isCaptivePortal(_ name: DNSName) -> Bool {
        name.wire.count == captivePortal.wire.count && name.lowercased == captivePortal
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
    /// 上游、规则或网络变化后，旧答案不能继续使用。
    public let identity: String

    public init(pool: UpstreamPool) {
        hasMatchedProfile = false
        publicPool = pool; networkPool = nil; routes = []; internalSuffixes = []; bootstrap = [:]; group = "default"; identity = pool.identity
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
        self.routes = routes.sorted { $0.suffix.labelCount > $1.suffix.labelCount }
        internalSuffixes = try config.profiles.flatMap(\.domains).map { try DNSName($0).lowercased }
        group = profile.map { "profile:\($0.name)" } ?? "default"
        var parts = [publicPool.identity, profile.map { "profile:\($0.name)" } ?? "network:\(network.ssid ?? "")|\(network.fingerprint)"]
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
    /// 不能因为换了网络，就在用户没有访问时把内部域名发给公共上游。
    func mayPrefetch(_ name: DNSName, wasInternal: Bool?) -> Bool {
        // 未知网络的兜底 DNS 只能响应客户端新请求，不能根据历史主动发送内部名称。
        if isInternal(name) { return hasMatchedProfile }
        // 不知道来源的旧记录，只要属于任何一个配置的内部域名就不自动查询。
        let name = name.lowercased
        return !(wasInternal ?? internalSuffixes.contains { name.isWithin($0) })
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
        return publicPool
    }
}

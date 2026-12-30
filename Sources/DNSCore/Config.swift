import Foundation
import Localization

public struct WifiProfile: Codable, Hashable, Sendable, Identifiable {
    public var id = UUID()
    var historyGroup: String { "id:\(id.uuidString)" }
    public var name: String
    public var ssid: String
    public var searchDomain: String
    public var domains: [String]
    /// 留空时使用网络原有 DNS。
    public var dnsServers: [String]

    public init(name: String = "", ssid: String = "", searchDomain: String = "", domains: [String] = [], dnsServers: [String] = []) {
        self.name = name; self.ssid = ssid; self.searchDomain = searchDomain
        self.domains = domains; self.dnsServers = dnsServers
    }
}

public struct Config: Codable, Hashable, Sendable {
    public var upstreams = ["https://1.1.1.1/dns-query", "https://dns.google/dns-query"]
    /// 用来解析 DoH 上游域名的普通 DNS（不加密）。留空时使用当前网络的 DNS。
    public var bootstrapServers: [String] = []
    /// 成功响应的最小 TTL，更长的保持不变。
    public var minimumTTL = 3600
    public var cacheCapacity = 66_666
    public var syncInterval = 1800
    public var timeout = 5
    public var optimistic = false
    public var optimisticMaxAge = 3600
    public var optimisticAnswerTTL = 10
    public var servfailTTL = 5
    /// 常用域名快过期时在后台提前刷新。
    public var prefetch = true
    /// 仅供测试的本机端口，默认关闭；接管系统 DNS 使用的是 53，不依赖它。
    public var localPortEnabled = false
    public var localPort = 1053
    public var manageDNS = false
    public var networkService = "Wi-Fi"
    /// 手动固定的配置名称；为空则自动识别。
    public var fixedProfile: String?
    public var profiles: [WifiProfile] = []

    public init() {}

    public func validate() throws {
        func require(_ condition: Bool, _ message: String) throws { if !condition { throw DNSError(message) } }
        try require(!upstreams.isEmpty, tr("至少配置一个公共上游", "At least one public upstream is required"))
        try checkUpstreams(listening: (localPortEnabled ? [localPort] : []) + (manageDNS ? [53] : []))
        for server in bootstrapServers {
            guard let address = IPAddress(server), !address.isLocal else { throw DNSError(tr("解析 DoH 域名的 DNS 必须是 IP 地址，且不能是本机：\(server)", "The DNS for DoH host names must be an IP address other than this Mac: \(server)")) }
        }
        try require((1...604_800).contains(minimumTTL), tr("最小 TTL 必须为 1–604800 秒", "Minimum TTL must be 1–604800 seconds"))
        try require((1...1_000_000).contains(cacheCapacity), tr("缓存容量必须为 1–1000000", "Cache capacity must be 1–1000000"))
        try require((10...86_400).contains(syncInterval), tr("保存间隔必须为 10–86400 秒", "Save interval must be 10–86400 seconds"))
        try require((1...30).contains(timeout), tr("上游超时必须为 1–30 秒", "Upstream timeout must be 1–30 seconds"))
        try require((1...604_800).contains(optimisticMaxAge) && (1...3600).contains(optimisticAnswerTTL), tr("过期缓存的保留时间或回答 TTL 超出范围", "The retention time or answer TTL for expired entries is out of range"))
        try require((0...30).contains(servfailTTL), tr("SERVFAIL 缓存必须为 0–30 秒", "Failure caching must be 0–30 seconds"))
        try require((1024...65_535).contains(localPort), tr("本地端口必须为 1024–65535", "The local port must be 1024–65535"))
        try require(!networkService.isEmpty && !networkService.hasPrefix("-"), tr("网络服务名称无效", "Invalid network service name"))
        var names = Set<String>()
        var ids = Set<UUID>()
        for profile in profiles {
            try require(ids.insert(profile.id).inserted, tr("Wi-Fi 配置标识重复", "Duplicate Wi-Fi profile ID"))
            try require(!profile.name.isEmpty && names.insert(profile.name).inserted, tr("Wi-Fi 配置名称为空或重复", "A Wi-Fi profile name is empty or duplicated"))
            try require(!profile.ssid.isEmpty, tr("“\(profile.name)”缺少 Wi-Fi 名称", "“\(profile.name)” has no Wi-Fi name"))
            for domain in profile.domains + (profile.searchDomain.isEmpty ? [] : [profile.searchDomain]) { _ = try DNSName(domain) }
            for server in profile.dnsServers {
                guard let address = IPAddress(server), !address.isLocal else { throw DNSError(tr("网络 DNS 地址无效：\(server)", "Invalid network DNS address: \(server)")) }
            }
        }
        if let fixedProfile { try require(names.contains(fixedProfile), tr("找不到配置 \(fixedProfile)", "Can't find the profile \(fixedProfile)")) }
    }

    /// 上游不能是本程序自己监听的端口，否则查询会一直等待自己。
    public func checkUpstreams(listening ports: [Int]) throws {
        for upstream in upstreams {
            if let port = try Upstream(upstream, timeout: 1).loopbackPort, ports.contains(port) {
                throw DNSError(tr("上游 \(upstream) 指向 DNSBar 自己监听的端口，查询会循环", "The upstream \(upstream) points to a port DNSBar itself listens on, so queries would loop"))
            }
        }
    }

    public func selectedProfile(ssid: String?, searchDomains: [String]) -> WifiProfile? {
        if let fixedProfile { return profiles.first { $0.name == fixedProfile } }
        let found = Set(searchDomains.compactMap { try? DNSName($0).lowercased })
        return profiles.first { profile in
            // 名称不可读时，只有带搜索域条件的配置才能自动匹配。
            guard ssid == profile.ssid || (ssid == nil && !profile.searchDomain.isEmpty) else { return false }
            if profile.searchDomain.isEmpty { return true }
            guard let wanted = try? DNSName(profile.searchDomain).lowercased else { return false }
            return found.contains(wanted)
        }
    }

    /// 旧版本的设置文件缺少新增项时使用默认值，不影响其余设置。
    static func decode(_ data: Data) throws -> Config {
        guard var values = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as? [String: Any],
              let saved = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DNSError(tr("设置文件格式错误", "The settings file is malformed")) }
        values.merge(saved) { _, new in new }
        return try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: values))
    }

    public static func load(_ url: URL) throws -> Config {
        let config = try decode(Data(contentsOf: url))
        try config.validate()
        return config
    }
    /// 无法读取的设置另存一份，之后保存新设置时不会丢掉其中的内容。返回副本的位置。
    /// 内容相同时沿用已有的副本；最多保留 5 份，再多就替换最早的。
    public static func keepUnreadable(_ url: URL) -> URL? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let base = url.deletingPathExtension()
        let slots = (1...5).map { base.appendingPathExtension($0 == 1 ? "unreadable.json" : "unreadable-\($0).json") }
        if let same = slots.first(where: { (try? Data(contentsOf: $0)) == data }) { return same }
        func modified(_ file: URL) -> Date { (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast }
        let copy = slots.first { !FileManager.default.fileExists(atPath: $0.path) } ?? slots.min { modified($0) < modified($1) }!
        return (try? data.write(to: copy, options: .atomic)).map { copy }
    }
    public func save(_ url: URL) throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// 导入 Rust 版的 config.toml。只处理它会生成的 TOML 子集；接管开关不自动沿用。
    public init(rustTOML text: String) throws {
        var section = "", pending = "", start = 0
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var quoted = false
            let line = String(raw.prefix { character in
                if character == "\"" { quoted.toggle() }
                return character != "#" || quoted
            }).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if pending.isEmpty, line.hasPrefix("["), line.hasSuffix("]"), !line.contains("=") {
                section = line
                if section == "[[wifi_profiles]]" { profiles.append(WifiProfile()) }
                continue
            }
            if pending.isEmpty { start = index + 1 }
            pending += line
            guard let equals = pending.firstIndex(of: "=") else { throw DNSError(tr("无法识别旧配置：\(line)", "Can't interpret the old configuration: \(line)")) }
            let key = pending[..<equals].trimmingCharacters(in: .whitespaces)
            var value = pending[pending.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("["), !value.hasSuffix("]") { continue }
            pending = ""
            if value.hasPrefix("[") { value = value.replacingOccurrences(of: ",\\s*\\]$", with: "]", options: .regularExpression) }
            let invalid = DNSError(tr("旧配置第 \(start) 行的 \(key) 无效", "Invalid \(key) on line \(start) of the old configuration"))
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed) else { throw invalid }
            // 类型不对时报错，不能悄悄丢掉内部域名规则。
            func read<T>(_ type: T.Type) throws -> T {
                let isFlag = value == "true" || value == "false"
                guard let result = parsed as? T, isFlag == (type == Bool.self) else { throw invalid }
                return result
            }
            if section == "[[wifi_profiles]]" {
                let index = profiles.count - 1
                switch key {
                case "name": profiles[index].name = try read(String.self)
                case "ssid": profiles[index].ssid = try read(String.self)
                case "match_search_domain": profiles[index].searchDomain = try read(String.self)
                case "system_domains": profiles[index].domains = try read([String].self)
                case "dns_servers": profiles[index].dnsServers = try read([String].self)
                default: break
                }
            } else if section == "[macos]" {
                if key == "network_service" { networkService = try read(String.self) }
                if key == "profile" { fixedProfile = try read(String.self) }
            } else {
                switch key {
                case "upstreams": upstreams = try read([String].self)
                case "ttl": minimumTTL = try read(Int.self)
                case "cache_capacity": cacheCapacity = try read(Int.self)
                case "sync_interval": syncInterval = try read(Int.self)
                case "timeout": timeout = try read(Int.self)
                case "cache_optimistic": optimistic = try read(Bool.self)
                case "cache_optimistic_max_age": optimisticMaxAge = try read(Int.self)
                case "cache_optimistic_answer_ttl": optimisticAnswerTTL = try read(Int.self)
                case "cache_servfail_ttl": servfailTTL = try read(Int.self)
                default: break
                }
            }
        }
        guard pending.isEmpty else { throw DNSError(tr("旧配置不完整：第 \(start) 行的列表没有结束", "The old configuration is incomplete: the list on line \(start) is never closed")) }
        try validate()
    }
}

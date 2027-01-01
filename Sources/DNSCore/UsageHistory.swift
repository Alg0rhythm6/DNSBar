import Foundation

/// 记住哪些域名是常用的。
///
/// 同一小时内用多少次都只算一次，避免某个应用频繁查询就被当成常用；分数每 3 天减半，不再访问的域名会自动退出。
/// 一天内在 3 个不同小时用过，或连续几天每天用一次，都会成为常用域名。
struct UsageHistory {
    struct Item {
        var score: Double
        var updated: Date
    }

    static let halfLife = 3 * 86_400.0
    static let threshold = 2.5
    static let capacity = 2000
    /// 最多自动刷新这么多条，限制后台查询量。
    static let refreshLimit = 500

    private(set) var items: [CacheKey: Item] = [:]
    private static func score(_ item: Item, _ now: Date) -> Double {
        item.score * pow(0.5, max(0, now.timeIntervalSince(item.updated)) / halfLife)
    }
    private static func hour(_ date: Date) -> Int { Int(date.timeIntervalSince1970) / 3600 }

    /// 返回 true 表示内容有变化。
    mutating func record(_ key: CacheKey, now: Date) -> Bool {
        if let item = items[key] {
            guard Self.hour(item.updated) != Self.hour(now) else { return false }
            items[key] = Item(score: Self.score(item, now) + 1, updated: now)
        } else {
            items[key] = Item(score: 1, updated: now)
        }
        if items.count > Self.capacity { prune(now) }
        return true
    }
    private mutating func prune(_ now: Date) {
        let kept = items.sorted { Self.score($0.value, now) > Self.score($1.value, now) }.prefix(Self.capacity * 9 / 10)
        items = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
    /// 达到常用标准的域名及其分数，不排序。
    func frequent(now: Date) -> [(key: CacheKey, score: Double)] {
        items.map { ($0.key, Self.score($0.value, now)) }.filter { $0.1 >= Self.threshold }
    }
    mutating func remove(_ name: DNSName) { removeNames { $0 == name } }
    mutating func removeNames(where matches: (DNSName) -> Bool) {
        items = items.filter { !matches($0.key.name) }
    }
    mutating func restore(_ key: CacheKey, _ item: Item) { items[key] = item }
    /// 很久没用过的不再保存。
    func remembered(now: Date) -> [CacheKey: Item] { items.filter { Self.score($0.value, now) >= 0.4 } }
}

/// 所有网络的常用域名。
///
/// 公共域名只有一份，换了网络也继续使用。配置文件里的内部域名不放进去，
/// 而是按网络各存一份，只在对应的网络里提前刷新。
struct FrequentDomains {
    private(set) var shared = UsageHistory()
    /// 以配置 UUID 和所在网络为键。旧版按名称保存的历史仅用于识别内部域名，不参与预取。
    private(set) var internals: [String: UsageHistory] = [:]

    init() {}
    init(shared: UsageHistory, internals: [String: UsageHistory]) { self.shared = shared; self.internals = internals }

    /// 返回 true 表示内容有变化。
    mutating func record(_ keys: [CacheKey], _ router: Router, now: Date) -> Bool {
        if keys.isEmpty { return false }
        // 用内部规则解析过的域名，即使配置已经删除，也不当成公共域名。
        let known = Set(internals.values.flatMap { $0.items.keys.map(\.name) })
        var changed = false
        for key in keys {
            if router.isInternal(key.name) {
                // 无法确认网络时只回答，不记录。
                guard router.isOwnInternal(key.name) else { continue }
                if internals[router.historyGroup, default: UsageHistory()].record(key, now: now) { changed = true }
            } else if !router.isConfigured(key.name), !known.contains(key.name) {
                if shared.record(key, now: now) { changed = true }
            }
        }
        return changed
    }

    /// 现在的网络里可以主动刷新这条记录。
    func canRefresh(_ key: CacheKey, _ router: Router) -> Bool {
        if router.isInternal(key.name) { return router.isOwnInternal(key.name) && internals[router.historyGroup]?.items[key] != nil }
        return shared.items[key] != nil && !router.isConfigured(key.name)
    }
    /// 现在的网络里可以刷新的常用域名，最常用的在前。
    func frequent(_ router: Router, now: Date) -> [CacheKey] {
        (shared.frequent(now: now) + (internals[router.historyGroup]?.frequent(now: now) ?? [])).filter { canRefresh($0.key, router) }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.key.name != $1.key.name { return $0.key.name.wire.lexicographicallyPrecedes($1.key.name.wire) }
                return ($0.key.type, $0.key.klass) < ($1.key.type, $1.key.klass)
            }.prefix(UsageHistory.refreshLimit).map(\.key)
    }

    /// 现在的网络里用过、但还没有达到常用标准的域名数。
    func learningCount(_ router: Router, now: Date) -> Int {
        let histories = [shared, internals[router.historyGroup] ?? UsageHistory()]
        func names(_ keys: [CacheKey]) -> Set<DNSName> { Set(keys.filter { canRefresh($0, router) }.map(\.name)) }
        return names(histories.flatMap { $0.remembered(now: now).keys }).subtracting(names(histories.flatMap { $0.frequent(now: now).map(\.key) })).count
    }

    /// 域名后来加进了配置，就从公共记录里去掉。返回 true 表示内容有变化。
    mutating func removeConfigured(_ router: Router) -> Bool {
        // 上次分文件写入中断时，两份历史可能同时包含同一域名。内部记录优先。
        guard !shared.items.isEmpty else { return false }
        let known = Set(internals.values.flatMap { $0.items.keys.map(\.name) })
        let count = shared.items.count
        shared.removeNames { known.contains($0) || router.isConfigured($0) }
        return shared.items.count != count
    }
    mutating func remove(_ name: DNSName) {
        shared.remove(name)
        for group in internals.keys { internals[group]?.remove(name) }
    }
    /// 配置已删除，不再保留它的内部域名。
    mutating func forget(_ group: String) { internals = internals.filter { $0.key != group && !$0.key.hasPrefix(group + ":") } }
    /// 清空公共记录和这个配置的内部记录，包括它以前用于别的网络时留下的。留下空记录，保存时才会删除对应的文件。
    mutating func removeAll(in group: String) {
        shared = UsageHistory()
        for key in internals.keys where key.hasPrefix(group) { internals[key] = UsageHistory() }
    }
}

extension SnapshotStore {
    struct HistoryFile: Codable {
        struct Item: Codable { let wire: Data; let type: UInt16; let klass: UInt16; let score: Double; let updated: Date
            /// 磁盘内容要重新校验。
            var name: DNSName? {
                var reader = Reader(bytes: Array(wire))
                guard let name = try? reader.name(), reader.offset == wire.count else { return nil }
                return name.lowercased
            }
        }
        var version = 1
        let items: [Item]
    }
    static let sharedHistory = "shared", internalPrefix = "internal:"
    func historyURL(_ group: String) -> URL { url(group, prefix: "history") }

    func save(_ domains: FrequentDomains) throws {
        try saveHistory(group: Self.sharedHistory, domains.shared)
        for (group, history) in domains.internals { try saveHistory(group: Self.internalPrefix + group, history) }
    }

    /// 读取所有网络的记录；某个文件损坏时不影响其他的。
    /// 旧版本每个网络一个文件，公共域名和内部域名混在一起，直接删除，重新记录。
    func loadFrequentDomains() throws -> FrequentDomains {
        var shared = UsageHistory(), internals: [String: UsageHistory] = [:]
        for file in try historyFiles() {
            guard let group = historyGroup(file) else { continue }
            if group == Self.sharedHistory {
                shared = (try? loadHistory(group: group)) ?? shared
            } else if group.hasPrefix(Self.internalPrefix) {
                internals[String(group.dropFirst(Self.internalPrefix.count))] = try? loadHistory(group: group)
            } else {
                do { try removeFile(file) } catch { log.error("删除旧的使用历史失败：\(error.localizedDescription)") }
            }
        }
        return FrequentDomains(shared: shared, internals: internals)
    }

    /// 只删除本程序生成的历史文件。
    func removeAllHistory() throws { for file in try historyFiles() { try removeFile(file) } }

    private func historyFiles() throws -> [URL] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [] }
        return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]).filter { historyGroup($0) != nil }
    }

    /// 名称符合本程序的规则，而且是普通文件；包括旧版本的，以及已经删除的配置留下的。
    private func historyGroup(_ file: URL) -> String? {
        let name = file.lastPathComponent
        guard name.hasPrefix("history-"), name.hasSuffix(".plist"), let group = String(name.dropFirst(8).dropLast(6)).removingPercentEncoding,
              [Self.sharedHistory, "default"].contains(group) || group.hasPrefix("profile:") || group.hasPrefix(Self.internalPrefix),
              historyURL(group).lastPathComponent == name,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return group
    }

    /// 没有内容时删除文件，不留下访问记录。
    func saveHistory(group: String, _ history: UsageHistory) throws {
        let target = historyURL(group), kept = history.remembered(now: Date())
        if kept.isEmpty {
            if historyGroup(target) == group { try removeFile(target) }
            return
        }
        let items = kept.map { HistoryFile.Item(wire: Data($0.key.name.wire), type: $0.key.type, klass: $0.key.klass, score: $0.value.score, updated: $0.value.updated) }
        try write(HistoryFile(items: items), to: target)
    }
    func loadHistory(group: String) throws -> UsageHistory {
        let source = historyURL(group)
        var history = UsageHistory()
        guard FileManager.default.fileExists(atPath: source.path) else { return history }
        let file = try PropertyListDecoder().decode(HistoryFile.self, from: Data(contentsOf: source))
        guard file.version == 1 else { return history }
        let now = Date()
        for item in file.items.prefix(UsageHistory.capacity) where item.updated <= now && item.score.isFinite && item.score > 0 {
            guard item.updated.timeIntervalSince1970.isFinite, item.updated >= Date.distantPast,
                  ![RRType.opt, 251, 252].contains(item.type), !RRType.dnssec.contains(item.type) else { continue }
            guard let name = item.name else { continue }
            history.restore(CacheKey(name: name, type: item.type, klass: item.klass, dnssecOK: false), .init(score: item.score, updated: item.updated))
        }
        return history
    }
}

import Foundation

/// 记住哪些域名是常用的。
///
/// 同一小时内用多少次都只算一次，避免某个应用频繁查询就被当成常用；分数每 3 天减半，不再访问的域名会自动退出。
/// 一天内在 3 个不同小时用过，或连续几天每天用一次，都会成为常用域名。
struct UsageHistory {
    struct Item {
        var score: Double
        var updated: Date
        /// 是否曾由网络 DNS 按内部域名规则解析；旧版本的记录不知道来源，为 nil。
        var isInternal: Bool? = nil
    }

    static let halfLife = 3 * 86_400.0
    static let threshold = 2.5
    static let capacity = 2000
    /// 最多自动刷新这么多条，限制后台查询量。
    static let refreshLimit = 500

    private(set) var items: [CacheKey: Item] = [:]
    /// 任何一种记录走过内部规则，整个域名都算内部的。
    private var internalNames: Set<DNSName> = []
    func isInternal(_ key: CacheKey) -> Bool? { internalNames.contains(key.name) ? true : items[key]?.isInternal }

    private static func score(_ item: Item, _ now: Date) -> Double {
        item.score * pow(0.5, max(0, now.timeIntervalSince(item.updated)) / halfLife)
    }
    private static func hour(_ date: Date) -> Int { Int(date.timeIntervalSince1970) / 3600 }

    /// 返回 true 表示内容有变化。
    mutating func record(_ key: CacheKey, isInternal: Bool = false, now: Date) -> Bool {
        // 用内部规则解析过一次，就一直算内部域名。
        if isInternal { internalNames.insert(key.name) }
        let known = internalNames.contains(key.name)
        if let item = items[key] {
            guard Self.hour(item.updated) != Self.hour(now) else {
                guard known != item.isInternal else { return false }
                items[key]?.isInternal = known
                return true
            }
            items[key] = Item(score: Self.score(item, now) + 1, updated: now, isInternal: known)
        } else {
            items[key] = Item(score: 1, updated: now, isInternal: known)
        }
        if items.count > Self.capacity { prune(now) }
        return true
    }
    private mutating func prune(_ now: Date) {
        let kept = items.sorted { Self.score($0.value, now) > Self.score($1.value, now) }.prefix(Self.capacity * 9 / 10)
        items = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        internalNames.formIntersection(Set(items.keys.map(\.name)))
    }
    /// 最常用的在前。
    func frequent(now: Date) -> [CacheKey] {
        items.map { ($0.key, Self.score($0.value, now)) }.filter { $0.1 >= Self.threshold }
            .sorted { $0.1 > $1.1 }.prefix(Self.refreshLimit).map(\.0)
    }
    mutating func remove(_ name: DNSName) {
        items = items.filter { $0.key.name != name }
        internalNames.remove(name)
    }
    /// 并入之前保存的记录。读完之前可能已经有新的访问，两边的分数相加，但同一小时仍只算一次：
    /// 保存过的内容可能已经包含这次访问，再读回来也不会重复加分。
    mutating func restore(_ key: CacheKey, _ saved: Item) {
        if saved.isInternal == true { internalNames.insert(key.name) }
        guard let recent = items[key] else { items[key] = saved; return }
        let isCounted = Self.hour(saved.updated) >= Self.hour(recent.updated)
        let updated = max(saved.updated, recent.updated)
        items[key] = Item(score: isCounted ? max(saved.score, recent.score) : Self.score(saved, updated) + recent.score,
                          updated: updated, isInternal: internalNames.contains(key.name) ? true : recent.isInternal)
    }
    /// 很久没用过的不再保存。
    func remembered(now: Date) -> [CacheKey: Item] {
        var kept = items.filter { Self.score($0.value, now) >= 0.4 }
        // 带标记的那条可能先被忘掉，把标记写到同名的其他记录上。
        for key in kept.keys { kept[key]?.isInternal = isInternal(key) }
        return kept
    }
}

extension SnapshotStore {
    struct HistoryFile: Codable {
        /// 第 1 版把域名存成文字，标签里的特殊字符无法准确还原；第 2 版改存线格式。
        struct Item: Codable { var name: String?; var wire: Data?; let type: UInt16; let klass: UInt16; let score: Double; let updated: Date; let isInternal: Bool?
            /// 磁盘内容要重新校验；第 1 版里带转义的名称不能确定原样，跳过。
            var savedName: DNSName? {
                if let wire {
                    var reader = Reader(bytes: Array(wire))
                    guard let name = try? reader.name(), reader.offset == wire.count else { return nil }
                    return name
                }
                return name.flatMap { $0.contains("\\") ? nil : try? DNSName($0) }
            }
        }
        var version = 2
        let items: [Item]
    }
    func historyURL(_ group: String) -> URL { url(group, prefix: "history") }

    /// 只删除本程序生成的历史文件。
    func removeAllHistory() throws {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return }
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) where isHistory(file) { try files.removeItem(at: file) }
    }

    /// 名称符合本程序的缓存组，而且是普通文件；包括已经删除的配置留下的。
    private func isHistory(_ file: URL) -> Bool {
        let name = file.lastPathComponent
        guard name.hasPrefix("history-"), name.hasSuffix(".plist"), let group = String(name.dropFirst(8).dropLast(6)).removingPercentEncoding,
              group == "default" || group.hasPrefix("profile:"), historyURL(group).lastPathComponent == name else { return false }
        return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    /// 没有内容时删除文件，不留下访问记录。
    func saveHistory(group: String, _ history: UsageHistory) throws {
        let target = historyURL(group), kept = history.remembered(now: Date())
        if kept.isEmpty {
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            return
        }
        let items = kept.map { HistoryFile.Item(wire: Data($0.key.name.wire), type: $0.key.type, klass: $0.key.klass, score: $0.value.score, updated: $0.value.updated, isInternal: $0.value.isInternal) }
        try write(HistoryFile(items: items), to: target)
    }
    func loadHistory(group: String) throws -> UsageHistory {
        let source = historyURL(group)
        var history = UsageHistory()
        guard FileManager.default.fileExists(atPath: source.path) else { return history }
        let file = try PropertyListDecoder().decode(HistoryFile.self, from: Data(contentsOf: source))
        guard file.version == 1 || file.version == 2 else { return history }
        let now = Date()
        for item in file.items.prefix(UsageHistory.capacity) where item.updated <= now && item.score.isFinite {
            guard let name = item.savedName?.lowercased else { continue }
            history.restore(CacheKey(name: name, type: item.type, klass: item.klass, dnssecOK: false), .init(score: item.score, updated: item.updated, isInternal: item.isInternal))
        }
        return history
    }
}

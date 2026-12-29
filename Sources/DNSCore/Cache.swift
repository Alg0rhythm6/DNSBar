import Foundation

public struct CacheKey: Hashable, Sendable {
    let name: DNSName
    let type: UInt16
    let klass: UInt16
    let dnssecOK: Bool
    init(name: DNSName, type: UInt16, klass: UInt16, dnssecOK: Bool) {
        self.name = name; self.type = type; self.klass = klass; self.dnssecOK = dnssecOK
    }
    init(_ query: Message) {
        let question = query.questions[0].lowercased
        name = question.name; type = question.type; klass = question.klass; dnssecOK = query.dnssecOK
    }
}

public struct CacheEntry: Sendable {
    public let message: Message
    public let storedAt: Date
    public let expiresAt: Date
    /// 每次命中都要用到，保存时算好。
    let isPositive: Bool
    /// 只在上游给出的有效期内使用：不延长，过期后也不再用来回答。
    let isExact: Bool

    init(message: Message, storedAt: Date, expiresAt: Date, isExact: Bool = false) {
        isPositive = Self.isPositive(message)
        self.isExact = isExact
        self.message = message; self.storedAt = storedAt; self.expiresAt = expiresAt
    }

    /// `message` 应包含本次请求的问题和 DO 标志。
    public init(_ source: Message, minimumTTL: UInt32, errorTTL: UInt32 = 0, isExact: Bool = false, now: Date = Date()) {
        var message = source, ttl: UInt32 = 0
        message.id = 0
        if message.truncated {
            ttl = 0
        } else if Self.isPositive(message) {
            // 不延长签名相关数据的有效期。
            let floor = isExact || message.dnssecOK || RRType.dnssec.contains(message.questions.first?.type ?? 0) ? 0 : minimumTTL
            message.mapTTL { max($0, floor) }
            // 最早一条记录到期时整份响应失效。
            ttl = (message.answers + message.authorities + message.additionals).map(\.ttl).min() ?? 0
        } else if message.rcode == RCode.noError || message.rcode == RCode.nxDomain {
            if !message.authorities.contains(where: { $0.type == RRType.ns }) {
                ttl = message.authorities.compactMap { record in record.soaMinimum.map { min(record.ttl, $0) } }.min() ?? 0
                // 只有别名而没有最终记录时，也不能超过别名自己的有效期。
                ttl = message.answers.map(\.ttl).reduce(ttl, min)
            }
        } else if message.rcode == RCode.servFail {
            ttl = min(errorTTL, 30)
        }
        self.init(message: message, storedAt: now, expiresAt: now.addingTimeInterval(Double(ttl)), isExact: isExact)
    }

    /// 沿别名找到了所查询的记录才算有结果；只有别名属于否定回答（RFC 2308 第 2.2 节）。
    static func isPositive(_ message: Message) -> Bool {
        guard message.rcode == RCode.noError, let question = message.questions.first else { return false }
        let records = message.answers.filter { question.klass == 255 || $0.klass == question.klass }
        if question.type == 255 { return !records.isEmpty }
        var name = question.name.lowercased
        for _ in 0...records.count {
            let owned = records.filter { $0.name.lowercased == name }
            if owned.contains(where: { $0.type == question.type }) { return true }
            guard let alias = owned.first(where: { $0.type == RRType.cname }), alias.data.count <= 255 else { return false }
            name = DNSName(wire: alias.data).lowercased
        }
        return false
    }

    /// 带别名的 NXDOMAIN 可能只否定别名目标。
    var deniesName: Bool { message.rcode == RCode.nxDomain && message.answers.isEmpty && !message.truncated }

    /// 上游明确回答了“有”或“没有”，即使这个回答本身不能缓存，旧记录也不该再用。
    /// 不看权威标志：公共 DNS 转来的回答通常没有。报错、被截断或只是指向其他服务器的回答不算。
    var isConclusive: Bool {
        if message.truncated { return false }
        if message.rcode == RCode.nxDomain || isPositive { return true }
        guard message.rcode == RCode.noError else { return false }
        return message.authorities.contains { $0.type == RRType.soa } || !message.authorities.contains { $0.type == RRType.ns }
    }

    /// 收紧失败缓存上限时以原写入时间为准，不重新计时或延长旧记录。
    func limitingFailureTTL(_ seconds: Int, now: Date) -> CacheEntry? {
        guard message.rcode == RCode.servFail else { return self }
        let deadline = min(expiresAt, storedAt.addingTimeInterval(Double(seconds)))
        guard seconds > 0, deadline > now else { return nil }
        return CacheEntry(message: message, storedAt: storedAt, expiresAt: deadline, isExact: isExact)
    }

    func isFresh(_ now: Date = Date()) -> Bool { expiresAt > now }
    func isStaleUsable(maxAge: Double, _ now: Date = Date()) -> Bool {
        isPositive && !isExact && !message.dnssecOK && !RRType.dnssec.contains(message.questions.first?.type ?? 0)
            && expiresAt.addingTimeInterval(maxAge) > now
    }

    /// 按当前客户端重建 ID、问题、AD 和 OPT，并扣除已经过的 TTL。
    public func response(to query: Message, staleTTL: UInt32? = nil, now: Date = Date()) -> Message {
        var reply = message
        reply.id = query.id
        reply.isResponse = true
        reply.authoritative = false
        reply.recursionAvailable = true
        reply.recursionDesired = query.recursionDesired
        reply.checkingDisabled = query.checkingDisabled
        reply.authenticData = staleTTL == nil && message.authenticData && (query.authenticData || query.dnssecOK)
        reply.questions = query.questions
        reply.edns = query.edns.map { _ in
            var edns = EDNS(dnssecOK: query.dnssecOK)
            edns.extendedRCode = message.edns?.extendedRCode ?? 0
            return edns
        }
        // 没有 EDNS 就无法表示扩展错误码，不能让它变成 NOERROR。
        if reply.edns == nil, message.rcode > 0xF { reply.flags = reply.flags & ~0xF | RCode.servFail }
        if !query.dnssecOK {
            let wanted = query.questions.first?.type
            if wanted != 255 { reply.answers.removeAll { RRType.dnssec.contains($0.type) && $0.type != wanted } }
            reply.authorities.removeAll { RRType.dnssec.contains($0.type) }
            reply.additionals.removeAll { RRType.dnssec.contains($0.type) }
        }
        let elapsed = UInt32(clamping: Int(max(0, now.timeIntervalSince(storedAt))))
        // 否定回答按 SOA 里更短的时间缓存，客户端看到的 TTL 也不能超过这里剩余的时间。
        let limit = isPositive ? UInt32.max : UInt32(clamping: Int(max(0, expiresAt.timeIntervalSince(now)).rounded()))
        reply.mapTTL { staleTTL ?? min(limit, $0 > elapsed ? $0 - elapsed : 0) }
        return reply
    }
}

/// 启动、切组和磁盘增量合并都在计入容量前检查同一套恢复规则。
struct SnapshotPolicy: Sendable {
    let capacity: Int
    let failureTTL: Int
    let bootstrap: Set<DNSName>

    init(_ router: Router, _ config: Config) {
        capacity = config.cacheCapacity
        failureTTL = config.servfailTTL
        bootstrap = Set(router.bootstrap.keys)
    }

    func restore(_ entry: CacheEntry, now: Date) -> CacheEntry? {
        guard entry.isFresh(now), let name = entry.message.questions.first?.name,
              !Router.isCaptivePortal(name), !bootstrap.contains(name.lowercased) else { return nil }
        return entry.limitingFailureTTL(failureTTL, now: now)
    }
}

/// 目标组尚未加载完时，内存仅包含新查询。合并到内存和写回磁盘共用失效规则。
struct SnapshotChanges: Sendable {
    struct Owner: Hashable, Sendable {
        let name: DNSName
        let klass: UInt16
        init(_ key: CacheKey) { name = key.name; klass = key.klass }
    }
    var cleared: Set<DNSName> = []
    var changed: Set<CacheKey> = []
    var gone: Set<Owner> = []

    func excludes(_ key: CacheKey) -> Bool {
        cleared.contains(key.name) || changed.contains(key) || gone.contains(Owner(key))
    }
}

/// 在后台依次读写快照；排在后面的旧快照不会覆盖新的。
actor SnapshotDisk {
    private let store: SnapshotStore
    private var written: [String: Int] = [:]
    private var historyRemoved = 0
    init(_ store: SnapshotStore) { self.store = store }

    struct Snapshot: Sendable {
        let identity: String
        let entries: [CacheEntry]
        let changes: SnapshotChanges?
        let policy: SnapshotPolicy
    }

    func save(group: String, snapshot: Snapshot, order: Int) throws {
        guard order > written[group] ?? 0 else { return }
        var entries = snapshot.entries
        // 读、合并、写之间不挂起。只有加载期间的保存或连续切组才需要补读。
        if let changes = snapshot.changes {
            let now = Date()
            entries.removeAll { !$0.isFresh(now) }
            if entries.count < snapshot.policy.capacity {
                var seen = Set(entries.map { CacheKey($0.message) })
                for old in try store.load(group: group, identity: snapshot.identity) {
                    guard let valid = snapshot.policy.restore(old, now: now) else { continue }
                    let key = CacheKey(valid.message)
                    guard !changes.excludes(key), seen.insert(key).inserted else { continue }
                    entries.append(valid)
                    if entries.count == snapshot.policy.capacity { break }
                }
            }
        }
        try store.save(group: group, identity: snapshot.identity, entries: entries)
        written[group] = order
    }
    struct HistorySnapshot: Sendable {
        let history: UsageHistory
        /// nil 表示已加载完整历史，否则只合并未被清除的旧记录。
        let clearedWhileLoading: Set<DNSName>?
    }

    func saveHistory(group: String, _ snapshot: HistorySnapshot, order: Int) throws {
        guard order > max(historyRemoved, written["history:" + group] ?? 0) else { return }
        var history = snapshot.history
        if let cleared = snapshot.clearedWhileLoading {
            let old = try store.loadHistory(group: group)
            for (key, item) in old.items where !cleared.contains(key.name) { history.restore(key, item) }
        }
        try store.saveHistory(group: group, history)
        written["history:" + group] = order
    }
    /// 离开一个缓存组时一次写完，之后再读回这一组不会读到旧内容。
    func leave(group: String, snapshot: Snapshot?, history: HistorySnapshot?, order: Int) {
        do { if let history { try saveHistory(group: group, history, order: order) } } catch { log.error("保存使用历史失败：\(error.localizedDescription)") }
        do { if let snapshot { try save(group: group, snapshot: snapshot, order: order) } } catch {
            log.error("切换前保存快照失败：\(error.localizedDescription)")
        }
    }
    /// 删除所有网络的使用历史；在此之前排队的保存不会再把它写回来。
    func removeAllHistory(order: Int) throws {
        historyRemoved = max(historyRemoved, order)
        try store.removeAllHistory()
    }
    func loadHistory(group: String) async throws -> UsageHistory {
        await store.beforeHistoryLoad?()
        return try store.loadHistory(group: group)
    }
    func load(group: String, identity: String) async throws -> [CacheEntry] {
        await store.beforeLoad?()
        return try store.load(group: group, identity: identity)
    }
}

/// 每个缓存组一个文件，整体原子替换。
public struct SnapshotStore: Sendable {
    struct Item: Codable { let stored: Date; let expires: Date; let message: Data }
    /// 第 1 版把部分只有别名的回答当成了有结果，读取时丢弃这些记录。
    struct File: Codable { var version = 2; let identity: String; let items: [Item] }

    public let directory: URL
    /// 测试用：切换缓存组时，读取快照之前先等它完成。
    var beforeLoad: (@Sendable () async -> Void)?
    var beforeHistoryLoad: (@Sendable () async -> Void)?
    public init(directory: URL) { self.directory = directory }

    func url(_ group: String, prefix: String = "cache") -> URL {
        let safe = group.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "invalid"
        return directory.appendingPathComponent("\(prefix)-\(safe).plist")
    }

    func save(group: String, identity: String, entries: [CacheEntry]) throws {
        let now = Date()
        let items = entries.filter { $0.isFresh(now) }.map { Item(stored: $0.storedAt, expires: $0.expiresAt, message: Data($0.message.encoded())) }
        try write(File(identity: identity, items: items), to: url(group))
    }

    func write(_ value: some Encodable, to target: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(value).write(to: target, options: .atomic)
        // 缓存会暴露访问过的域名，只允许本人读取。
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    func load(group: String, identity: String) throws -> [CacheEntry] {
        let source = url(group)
        guard FileManager.default.fileExists(atPath: source.path) else { return [] }
        let file = try PropertyListDecoder().decode(File.self, from: Data(contentsOf: source))
        guard file.version == 1 || file.version == 2, file.identity == identity else { return [] }
        let now = Date()
        return file.items.compactMap { item in
            guard item.expires > now, item.stored <= now, let message = try? Message(Array(item.message)), message.questions.count == 1 else { return nil }
            let entry = CacheEntry(message: message, storedAt: item.stored, expiresAt: item.expires)
            return file.version == 1 && !entry.isPositive && !message.answers.isEmpty ? nil : entry
        }
    }

    public func fileBytes(group: String) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url(group).path)[.size] as? Int) ?? 0
    }
}

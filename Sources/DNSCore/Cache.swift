import Darwin
import Foundation

public struct CacheKey: Hashable, Sendable {
    let name: DNSName
    let type: UInt16
    let klass: UInt16
    let dnssecOK: Bool
    init(name: DNSName, type: UInt16, klass: UInt16, dnssecOK: Bool) {
        self.name = name; self.type = type; self.klass = klass; self.dnssecOK = dnssecOK
    }
    var otherAddress: CacheKey? {
        guard klass == 1, !dnssecOK, type == RRType.a || type == RRType.aaaa else { return nil }
        return CacheKey(name: name, type: type == RRType.a ? RRType.aaaa : RRType.a, klass: klass, dnssecOK: false)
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
        let positive = Self.isPositive(message)
        if message.truncated {
            ttl = 0
        } else if positive {
            // 不延长签名相关数据的有效期。
            let floor = isExact || message.dnssecOK || RRType.dnssec.contains(message.questions.first?.type ?? 0) ? 0 : minimumTTL
            var extended = false
            message.mapTTL { if $0 < floor { extended = true }; return max($0, floor) }
            // 验证结果只在原来的有效期内成立，延长后不再声称已验证。
            if extended { message.authenticData = false }
            // 最早一条记录到期时整份响应失效。
            ttl = (message.answers + message.authorities + message.additionals).map(\.ttl).min() ?? 0
        } else if message.rcode == RCode.noError || message.rcode == RCode.nxDomain {
            ttl = Self.negativeTTL(message)
        } else if message.rcode == RCode.servFail {
            ttl = min(errorTTL, 30)
        }
        self.message = message
        self.storedAt = now
        self.expiresAt = now.addingTimeInterval(Double(ttl))
        self.isExact = isExact
        self.isPositive = positive
    }

    /// 上游给“没有结果”的有效期，由 SOA 决定，同时带有 NS 也一样（RFC 2308 第 2.2 节）；没有给出时为 0，不能保存。
    private static func negativeTTL(_ message: Message) -> UInt32 {
        let ttl = message.authorities.compactMap { record in record.soaMinimum.map { min(record.ttl, $0) } }.min() ?? 0
        // 只有别名而没有最终记录时，也不能超过别名自己的有效期。
        return message.answers.map(\.ttl).reduce(ttl, min)
    }

    /// 上游明确回答“没有”：域名不存在，或没有所查询的类型。
    private var isNegative: Bool { !isPositive && isConclusive }
    private var upstreamExpiry: Date { storedAt.addingTimeInterval(Double(Self.negativeTTL(message))) }

    /// 按设置重新确定“没有结果”保存多久，都从写入时算起，不短于上游给的有效期。partner 是同一域名的另一种地址。
    ///
    /// 只有 IPv4 或只有 IPv6 的域名，没有的那一种不必反复询问：另一种有可用地址时按最小 TTL 保存，
    /// 但不超过那个地址的有效期；地址不可用后恢复原来的时间。
    /// 不需要改变时返回 nil；返回的记录可能已经过期。
    func adjusted(for partner: CacheEntry?, config: Config, now: Date) -> CacheEntry? {
        guard isNegative, !isExact, isFresh(now), !message.dnssecOK, let type = message.questions.first?.type,
              !RRType.dnssec.contains(type) else { return nil }
        let isAddress = type == RRType.a || type == RRType.aaaa
        let original = upstreamExpiry
        guard original > storedAt else { return nil }
        let deadline: Date
        if isAddress, message.rcode == RCode.noError, let partner, partner.isPositive,
           !partner.isExact, partner.isFresh(now), partner.aliasChain == aliasChain {
            // 单地址族独立于“没有地址”设置，只限制额外延长的时间。
            // 两者的别名要指向同一处：旧目标的地址不能说明新目标也只有一种地址。
            deadline = max(original, min(storedAt.addingTimeInterval(Double(config.minimumTTL)), partner.expiresAt))
        } else {
            let seconds = message.rcode == RCode.nxDomain ? config.nxDomainTTL : isAddress ? config.noAddressTTL : config.noRecordTTL
            deadline = max(original, storedAt.addingTimeInterval(Double(seconds)))
        }
        guard abs(deadline.timeIntervalSince(expiresAt)) > 0.001 else { return nil }
        var message = message
        // 延长后不再声称已验证。
        if deadline > original { message.authenticData = false }
        return CacheEntry(message: message, storedAt: storedAt, expiresAt: deadline)
    }

    /// 从所查询的域名开始依次经过的别名；直接回答时为空。
    var aliasChain: [DNSName] {
        guard let question = message.questions.first else { return [] }
        var aliases: [DNSName: DNSName] = [:], chain: [DNSName] = []
        for record in message.answers where record.type == RRType.cname && record.klass == question.klass && record.data.count <= 255 {
            let name = record.name.lowercased
            if aliases[name] == nil { aliases[name] = DNSName(wire: record.data).lowercased }
        }
        // 每条别名只走一次，遇到循环也会停止。
        var name = question.name.lowercased
        while let next = aliases.removeValue(forKey: name) { chain.append(next); name = next }
        return chain
    }

    /// 沿别名找到了所查询的记录才算有结果；只有别名属于否定回答（RFC 2308 第 2.2 节）。
    static func isPositive(_ message: Message) -> Bool {
        guard message.rcode == RCode.noError, let question = message.questions.first else { return false }
        let owner = question.name.lowercased
        var aliases: [DNSName: DNSName] = [:]
        var targets: Set<DNSName> = []
        for record in message.answers where question.klass == 255 || record.klass == question.klass {
            if question.type == 255 { return true }
            let name = record.name.lowercased
            if record.type == question.type {
                if name == owner { return true }
                targets.insert(name)
            } else if record.type == RRType.cname, aliases[name] == nil, record.data.count <= 255 {
                aliases[name] = DNSName(wire: record.data).lowercased
            }
        }
        // 每条别名只走一次，遇到循环也会停止。
        var name = owner
        while let next = aliases.removeValue(forKey: name) {
            if targets.contains(next) { return true }
            name = next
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

    func isFresh(_ now: Date = Date()) -> Bool { storedAt <= now && expiresAt > now }
    func isStaleUsable(maxAge: Double, _ now: Date = Date()) -> Bool {
        storedAt <= now && isPositive && !isExact && !message.dnssecOK && !RRType.dnssec.contains(message.questions.first?.type ?? 0)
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
        reply.authenticData = staleTTL == nil && isFresh(now) && message.authenticData
            && (message.rcode == RCode.noError || message.rcode == RCode.nxDomain)
            && (query.authenticData || query.dnssecOK)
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
        let limit = isPositive || !isConclusive ? UInt32.max : UInt32(clamping: Int(max(0, expiresAt.timeIntervalSince(now)).rounded()))
        reply.mapTTL { staleTTL ?? min(limit, $0 > elapsed ? $0 - elapsed : 0) }
        if isNegative && expiresAt > upstreamExpiry.addingTimeInterval(0.001) {
            // 只延长否定回答的 SOA 和它的别名，附加地址等记录仍按各自的 TTL 到期。
            for index in reply.answers.indices { reply.answers[index].ttl = limit }
            for index in reply.authorities.indices where reply.authorities[index].type == RRType.soa {
                reply.authorities[index].ttl = limit
            }
            reply.authorities.removeAll { $0.type != RRType.soa && $0.ttl == 0 }
            reply.additionals.removeAll { $0.ttl == 0 }
        }
        return reply
    }
}

/// 启动、切组和磁盘增量合并都在计入容量前检查同一套恢复规则。
struct SnapshotPolicy: Sendable {
    var capacity: Int { config.cacheCapacity }
    private let config: Config
    private let router: Router

    init(_ router: Router, _ config: Config) {
        self.config = config
        self.router = router
    }

    private func restore(_ entry: CacheEntry, now: Date) -> CacheEntry? {
        guard entry.isFresh(now), let name = entry.message.questions.first?.name,
              !Router.isCaptivePortal(name), router.bootstrap[name.lowercased] == nil, !router.isLocalNetwork(name) else { return nil }
        return entry.limitingFailureTTL(config.servfailTTL, now: now)
    }

    /// 切组期间的新查询优先。只有配对后才能保留的否定记录先记下位置，
    /// 不占用容量；正地址入选时再确认它是否仍可用。
    func merge(_ saved: [CacheEntry], keeping current: [CacheEntry] = [], changes: SnapshotChanges? = nil,
               now: Date) -> (cache: ClockCache, changed: Bool) {
        var cache = ClockCache(capacity: capacity), changed = false
        for entry in current { cache.insert(entry, for: CacheKey(entry.message)) { _ in false } }
        var waiting: [CacheKey: Int] = [:]
        var unsettled: [CacheKey] = []
        for (index, old) in saved.enumerated() {
            guard cache.count < capacity else { changed = true; break }
            guard var entry = restore(old, now: now) else { changed = true; continue }
            let key = CacheKey(entry.message)
            guard changes?.excludes(key) != true, cache.peek(key) == nil else { continue }
            if !entry.isPositive, let adjusted = entry.adjusted(for: key.otherAddress.flatMap({ cache.peek($0) }), config: config, now: now) {
                if let other = key.otherAddress, cache.peek(other) == nil,
                   entry.message.rcode == RCode.noError {
                    if !adjusted.isFresh(now) {
                        waiting[other] = index
                        continue
                    }
                    // 单独也能保留。等配对确定后只调整一次，避免先延长再缩短丢失 AD 标志。
                    unsettled.append(key)
                } else {
                    guard adjusted.isFresh(now) else { changed = true; continue }
                    entry = adjusted
                }
            }
            if entry.expiresAt != old.expiresAt { changed = true }
            cache.insert(entry, for: key) { _ in false }
            guard entry.isPositive, let other = key.otherAddress else { continue }
            if let pending = waiting.removeValue(forKey: key) {
                let candidate = saved[pending]
                let paired = candidate.adjusted(for: entry, config: config, now: now) ?? candidate
                if cache.count < capacity, cache.peek(other) == nil, paired.isFresh(now) {
                    cache.insert(paired, for: other) { _ in false }
                    if paired.expiresAt != candidate.expiresAt { changed = true }
                } else { changed = true }
            }
            if cache.settle(other, config: config, now: now) { changed = true }
        }
        for key in unsettled where cache.settle(key, config: config, now: now) { changed = true }
        return (cache, changed || !waiting.isEmpty)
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
    private var historyWritten = 0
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
                let saved = try store.load(group: group, identity: snapshot.identity)
                entries = snapshot.policy.merge(saved, keeping: entries, changes: changes, now: now).cache.entries
            }
        }
        try store.save(group: group, identity: snapshot.identity, entries: entries)
        written[group] = order
    }
    func saveHistory(_ domains: FrequentDomains, order: Int) throws {
        guard order > historyWritten else { return }
        try store.save(domains)
        historyWritten = order
    }
    /// 删除所有网络的使用历史；在此之前排队的保存不会再把它写回来。
    func removeAllHistory(order: Int) throws {
        guard order > historyWritten else { return }
        historyWritten = order
        try store.removeAllHistory()
    }
    /// 删除这些配置的缓存和内部域名历史；在此之前排队的保存不会再把它们写回来。
    func removeProfiles(_ groups: Set<String>, order: Int) throws {
        for group in groups { written[group] = max(written[group] ?? 0, order) }
        historyWritten = max(historyWritten, order)
        try store.removeProfiles { groups.contains($0) }
    }
    /// 离开一个缓存组时写完，之后再读回这一组不会读到旧内容。
    func leave(group: String, snapshot: Snapshot, order: Int) {
        do { try save(group: group, snapshot: snapshot, order: order) } catch {
            log.error("切换前保存快照失败：\(error.localizedDescription)")
        }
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
    struct File: Codable { var version = 3; let identity: String; let items: [Item] }

    public let directory: URL
    /// 测试用：切换缓存组时，读取快照之前先等它完成。
    var beforeLoad: (@Sendable () async -> Void)?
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

    private static let temporaryPrefix = ".dnsbar-"
    /// 写到一半时断电或崩溃，会留下含有域名的临时文件。启动时还没有开始写入，剩下的都是上次的。
    func removeTemporaryFiles() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(Self.temporaryPrefix)
            && UUID(uuidString: String(file.lastPathComponent.dropFirst(Self.temporaryPrefix.count))) != nil && isRegular(file) {
            do { try removeFile(file) } catch { log.error("删除临时文件失败：\(error.localizedDescription)") }
        }
    }
    private func isRegular(_ file: URL) -> Bool { (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }

    /// 删除符合条件的配置留下的缓存和内部域名历史。条件的参数是 `WifiProfile.cacheGroup`。
    func removeProfiles(where matches: (String) -> Bool) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        var failure: Error?
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard let owner = profileGroup(file), matches(owner), isRegular(file) else { continue }
            do { try removeFile(file) } catch { failure = error }
        }
        if let failure { throw failure }
    }
    /// 文件属于哪个配置；名称不完全符合本程序规则的返回 nil。
    private func profileGroup(_ file: URL) -> String? {
        let name = file.lastPathComponent
        for (prefix, inner) in [("cache", ""), ("history", Self.internalPrefix)] where name.hasPrefix(prefix + "-") && name.hasSuffix(".plist") {
            guard let group = String(name.dropFirst(prefix.count + 1).dropLast(6)).removingPercentEncoding,
                  group.hasPrefix(inner + "id:"), url(group, prefix: prefix).lastPathComponent == name else { return nil }
            let rest = group.dropFirst(inner.count + 3), id = String(rest.prefix(36)), tail = rest.dropFirst(36)
            guard UUID(uuidString: id) != nil, tail.isEmpty || !inner.isEmpty && tail.hasPrefix(":") else { return nil }
            return "id:" + id
        }
        return nil
    }

    func write(_ value: some Encodable, to target: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 在同一目录创建仅本人可读写的临时文件，写完再原子替换。
        let data = try encoder.encode(value)
        let temp = directory.appendingPathComponent(Self.temporaryPrefix + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(temp.path) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temp.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// 只删除文件，路径即使在检查后变成目录也不能递归删除。
    func removeFile(_ file: URL) throws {
        if unlink(file.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func load(group: String, identity: String) throws -> [CacheEntry] {
        let source = url(group)
        guard FileManager.default.fileExists(atPath: source.path) else { return [] }
        let file = try PropertyListDecoder().decode(File.self, from: Data(contentsOf: source))
        guard (1...3).contains(file.version), file.identity == identity else { return [] }
        let now = Date()
        return file.items.compactMap { item in
            guard item.expires > now, item.stored <= now,
                  item.expires.timeIntervalSince(item.stored) <= Double(UInt32.max),
                  var message = try? Message(Array(item.message)), message.isResponse, message.opcode == 0,
                  !message.truncated, message.questions.count == 1, message.hasValidAddresses,
                  [RCode.noError, RCode.nxDomain, RCode.servFail].contains(message.rcode) else { return nil }
            // 旧快照可能延长过已验证的回答，不知道原来的期限，去掉标记后继续使用。
            if file.version < 3 { message.authenticData = false }
            let entry = CacheEntry(message: message, storedAt: item.stored, expiresAt: item.expires)
            return file.version == 1 && !entry.isPositive && !message.answers.isEmpty ? nil : entry
        }
    }

    /// 旧版本按配置名称保存缓存，改名后清空不到。直接删除，重新缓存。
    /// 只删除能确认是本程序写的快照；文件夹、链接和无法识别的文件都不动。
    func removeNamedCaches() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where isNamedCache(file) {
            do { try removeFile(file) } catch { log.error("删除旧的缓存文件失败：\(error.localizedDescription)") }
        }
    }

    private func isNamedCache(_ file: URL) -> Bool {
        let name = file.lastPathComponent
        guard name.hasPrefix("cache-"), name.hasSuffix(".plist"), let group = String(name.dropFirst(6).dropLast(6)).removingPercentEncoding,
              group.hasPrefix("profile:"), url(group).lastPathComponent == name,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = try? Data(contentsOf: file), let content = try? PropertyListDecoder().decode(File.self, from: data) else { return false }
        return (1...3).contains(content.version)
    }

    public func fileBytes(group: String) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url(group).path)[.size] as? Int) ?? 0
    }
}

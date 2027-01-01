import Foundation
import Localization
import os

let log = Logger(subsystem: "io.local.dnsbar", category: "core")

public actor Resolver {
    private var config: Config
    private var router: Router
    /// 正在进行、仍允许写入缓存的查询，按发出的先后编号。清除、刷新或切换网络会撤销对应的许可；
    /// 同一条记录有更晚发出的查询成功时，更早的也会撤销，旧结果因此不会写回。
    private enum Origin { case foreground, prefetch, background }
    private struct Permit {
        let name: DNSName
        let key: CacheKey?
        var origin: Origin
        /// 登记时的暂停状态编号，用来发现等待期间暂停过。
        let mode: Int
        /// 比它更早发出、在它等待期间才写入的同名记录。它若得知域名不存在，这些也要删除。
        var older: Set<CacheKey> = []
    }
    private var permits: [Int: Permit] = [:]
    private var lastPermit = 0
    /// 每次切换缓存组或清空后递增。
    private var epoch = 0
    /// 只有切组加载期间需要记录增量。再次切组时把它和旧组内容一起交给磁盘。
    private var loading: SnapshotChanges?
    /// 等加载结束才能继续的查看和手动刷新。
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    /// 缓存过的记录类型，用来找出同一域名的其他记录，不必遍历整个缓存。
    private var cachedTypes: Set<UInt16>
    /// 上游每变一次就递增；正在等待旧上游的查询随之取消。
    private var routing = 0
    private var sending: [Int: Task<Message, Error>] = [:]
    private var lastSend = 0
    /// 缓存内容的版本；与已保存的版本相同时不必写盘。
    private var revision = 0, savedRevision = 0
    private var saveOrder = 0
    private let cache: SharedCache
    private struct Flight { let permit: Int; let task: Task<Fetched, Error> }
    private var flights: [CacheKey: Flight] = [:]
    private var refreshing: [CacheKey: Int] = [:]
    private var backoff: [CacheKey: Date] = [:]
    private let stats = SharedStats()
    /// 所有网络的常用域名，启动时读取一次，切换网络时不变。
    private var history: FrequentDomains
    private var historyDirty = false
    /// 等待删除所有网络的历史文件。
    private var historyPurge = false
    private var prefetching = false
    /// 刷新失败或答案不适合提前刷新的，到这个时间再试。
    private var prefetchAfter: [CacheKey: Date] = [:]
    /// 查询登录检测域名时当场读取的 DHCP DNS；刚连上网络时，路由可能还没来得及更新。
    private let portalPool: @Sendable (Config) -> UpstreamPool?
    /// 暂停时每个查询都要用到，短时间内重复使用上次读取的结果。
    private var recentNetworkPool: (pool: UpstreamPool?, readAt: Date, mode: Int)?
    private let store: SnapshotStore
    private let disk: SnapshotDisk

    /// removesDeletedProfiles：删除已不在设置里的配置留下的文件。设置没有正常读出时不能打开，否则会误删。
    public init(config: Config, router: Router, store: SnapshotStore, removesDeletedProfiles: Bool = false, portalPool: @escaping @Sendable (Config) -> UpstreamPool? = { _ in nil }) {
        self.portalPool = portalPool
        self.config = config; self.router = router; self.store = store
        disk = SnapshotDisk(store)
        store.removeTemporaryFiles()
        store.removeNamedCaches()
        if removesDeletedProfiles {
            let kept = Set(config.profiles.map(\.cacheGroup))
            do { try store.removeProfiles { !kept.contains($0) } } catch { log.error("删除旧配置的文件失败：\(error.localizedDescription)") }
        }
        history = config.prefetch ? (try? store.loadFrequentDomains()) ?? FrequentDomains() : FrequentDomains()
        historyDirty = history.removeConfigured(router)
        historyPurge = !config.prefetch
        let (restored, changed) = Self.restore(store, router, config)
        if changed { revision = 1 }
        cachedTypes = Set(restored.keys.map(\.type))
        cache = SharedCache(restored, config)
    }

    // MARK: 回答

    /// 命中的查询在调用方的线程上直接完成；其余的交给 actor 依次协调。
    public nonisolated func answer(_ query: Message) async -> Message {
        if let reply = cachedAnswer(query) { return reply }
        stats.record { $0.requests += 1 }
        return await resolve(query)
    }

    /// 不需要等待就能给出的回答；返回 nil 时应改用 `answer`，此时尚未计入统计。
    public nonisolated func cachedAnswer(_ query: Message) -> Message? {
        if let code = Self.rejection(query) {
            stats.record { $0.requests += 1; $0.rejected += 1 }
            return query.errorResponse(code)
        }
        return Self.bypassesCache(query) ? nil : cachedReply(query, countsRequest: true)
    }

    private nonisolated func cachedReply(_ query: Message, countsRequest: Bool) -> Message? {
        let key = CacheKey(query), requests = countsRequest ? 1 : 0
        switch cache.lookup(key) {
        case .fresh(let entry)?:
            stats.record {
                $0.requests += requests
                if entry.message.rcode == RCode.servFail { $0.errorHits += 1 }
                else if entry.isPositive { $0.freshHits += 1 }
                else { $0.negativeHits += 1 }
            }
            return entry.response(to: query)
        case .stale(let entry, let ttl)?:
            stats.record { $0.requests += requests; $0.staleHits += 1 }
            Task { await refreshInBackground(key, query) }
            return entry.response(to: query, staleTTL: ttl)
        case nil: return nil
        }
    }

    /// 查询用的上游，以及选定它时的 routing。
    private struct Target { let pool: UpstreamPool; let routing: Int }
    /// 等待期间换了网络或上游，原来的查询已停止。
    private struct Rerouted: LocalizedError {
        var errorDescription: String? { tr("期间网络或上游已切换，请重试", "The network or upstreams changed meanwhile. Try again") }
    }

    /// 等待期间已被更新的结果取代或被清除，失败也不能说明现在的情况。
    private struct Superseded: LocalizedError {
        let cause: Error
        var errorDescription: String? { cause.localizedDescription }
    }

    /// 没有缓存的回答最多让客户端记这么久。
    private static let uncachedTTL: UInt32 = 60

    /// 等待期间换了网络，就改用新的上游重新查询；retry 是已经重来的次数。
    private func resolve(_ query: Message, retry: Int = 0, previousMode: Int? = nil, requiredGroup: String? = nil) async -> Message {
        // 整个查询只在这里判断一次是否暂停：用哪个上游和能不能写缓存必须一致，
        // 否则恢复的瞬间，热点 DNS 的回答可能被当成正常结果长期保存。
        let mode = cache.mode, name = query.questions[0].name
        // 自动重试不能把原本交给内部 DNS 的名称送往公共上游或新热点。
        let internalRoute = router.isInternal(name) && !Router.isCaptivePortal(name)
        let internalGroup = internalRoute ? router.historyGroup : nil
        if let previousMode, previousMode != mode.version { return query.errorResponse(RCode.servFail) }
        if let requiredGroup, mode.paused || !router.hasMatchedProfile || internalGroup != requiredGroup {
            return query.errorResponse(RCode.servFail)
        }
        let bypass = mode.paused || Self.bypassesCache(query) || router.isLocalNetwork(name)
        let pool: UpstreamPool
        do {
            let isPortal = Router.isCaptivePortal(name)
            if mode.paused {
                // 登录检测总是重新读取，之后打开的登录页也用同一个 DNS。
                pool = try networkPool(mode.version, rereading: isPortal)
            } else {
                pool = try (isPortal ? portalPool(config) : nil) ?? router.select(name)
            }
        } catch {
            stats.record { $0.routingFailures += 1 }
            log.error("\(error.localizedDescription, privacy: .private)")
            return query.errorResponse(RCode.servFail)
        }
        let target = Target(pool: pool, routing: routing)
        if bypass {
            if retry == 0 { stats.record { $0.bypassed += 1 } }
            do {
                var reply = try await send(query, to: target)
                reply.id = query.id
                reply.questions = query.questions
                // 这里不缓存的回答换个网络或登录后就可能不同，也不能让系统按设置里的上限记很久。
                // 在这里限制，暂停期间发出、恢复后才收到的回答也不会漏掉。
                reply.mapTTL { min($0, Self.uncachedTTL) }
                return reply
            } catch where error is Rerouted && retry < 3 {
                return await resolve(query, retry: retry + 1, previousMode: mode.version, requiredGroup: internalGroup)
            } catch { return query.errorResponse(RCode.servFail) }
        }
        // 排队期间，另一个相同的查询可能刚把结果写进来。
        if let reply = cachedReply(query, countsRequest: false) { return reply }

        let key = CacheKey(query)
        let task: Task<Fetched, Error>
        if let flight = flights[key] {
            if retry == 0 { stats.record { $0.coalesced += 1 } }
            // 有客户端在等之后，关闭预取也不能取消这次查询。
            permits[flight.permit]?.origin = .foreground
            task = flight.task
        } else {
            if retry == 0 { stats.record { $0.misses += 1 } }
            task = startFlight(query, key, target, .foreground).task
        }
        do { return reply(to: query, key, try await task.value) }
        catch where error is Rerouted && retry < 3 {
            return await resolve(query, retry: retry + 1, previousMode: mode.version, requiredGroup: internalGroup)
        } catch {
            // 等待期间手动刷新等已经得到新结果，连接断开就不影响这次回答。换过网络的不用。
            if target.routing == routing, !cache.paused, let entry = cache.update({ $0.peek(key) }), entry.isFresh(),
               entry.message.rcode != RCode.servFail { return entry.response(to: query) }
            log.error("上游失败：\(error.localizedDescription, privacy: .private)")
            return query.errorResponse(RCode.servFail)
        }
    }

    /// 等待期间可能已被清除、刷新或更新，以现在的缓存为准。没有留在缓存里的回答，不能让客户端记很久。
    private func reply(to query: Message, _ key: CacheKey, _ result: Fetched) -> Message {
        // 缓存里只是另一次查询短暂记下的失败时，仍用这次得到的回答。
        if !cache.paused, let entry = cache.update({ $0.peek(key) }), entry.isFresh(),
           entry.message.rcode != RCode.servFail || result.entry.message.rcode == RCode.servFail { return entry.response(to: query) }
        var reply = result.entry.response(to: query)
        // 已经作废的只供这一次使用。
        let limit = result.outcome == .discarded ? 0 : Self.uncachedTTL
        reply.mapTTL { min($0, limit) }
        return reply
    }

    // MARK: 暂停

    /// 暂停时所有查询原样交给当前网络的 DNS，不读写缓存，也不使用公共上游和分流规则。
    public nonisolated func setPaused(_ paused: Bool) { cache.paused = paused }

    /// 设置里的客户端 TTL 上限。
    nonisolated var clientTTL: UInt32 { cache.clientTTL }

    private func networkPool(_ mode: Int, rereading: Bool = false) throws -> UpstreamPool {
        let now = Date()
        // 刚连上网络时可能还读不到，隔更短的时间就再试。
        let usable = recentNetworkPool.map { $0.mode == mode && abs(now.timeIntervalSince($0.readAt)) < ($0.pool == nil ? 0.2 : 1) } ?? false
        if rereading || !usable { recentNetworkPool = (portalPool(config), now, mode) }
        guard let pool = recentNetworkPool?.pool ?? router.networkPool else { throw DNSError(tr("网络 DNS 暂不可用", "The network DNS is unavailable")) }
        return pool
    }

    static func rejection(_ query: Message) -> UInt16? {
        if query.opcode != 0 { return RCode.notImp }
        if query.questions.count != 1 || !query.answers.isEmpty || !query.authorities.isEmpty { return RCode.formErr }
        if query.edns.map({ $0.version != 0 }) ?? false { return 16 }
        // 不支持域传送和带签名的请求。
        if [251, 252].contains(query.questions[0].type) || !query.additionals.isEmpty { return RCode.notImp }
        return nil
    }

    /// 登录检测域名从不缓存。CD、非递归、ECS 及未知扩展只属于当前请求；Cookie(10) 和 Padding(12) 不影响答案。
    static func bypassesCache(_ query: Message) -> Bool {
        query.checkingDisabled || !query.recursionDesired
            || query.questions.first.map { Router.isCaptivePortal($0.name) } ?? false
            || query.edns?.options.contains { $0.code != 10 && $0.code != 12 } ?? false
    }

    static func upstreamQuery(_ query: Message) -> Message {
        var request = Message()
        request.recursionDesired = true
        request.authenticData = true
        request.questions = query.questions.map(\.lowercased)
        request.edns = EDNS(dnssecOK: query.dnssecOK)
        return request
    }

    /// 所有发往上游的查询都经过这里，换网络时才能全部停下。
    private func send(_ query: Message, to target: Target) async throws -> Message {
        // 选好上游之后、发出之前可能已经切换。
        guard target.routing == routing else { throw Rerouted() }
        try Task.checkCancellation()
        stats.update { $0.upstreamQueries += 1 }
        lastSend += 1
        let id = lastSend, task = Task { try await target.pool.query(query) }
        sending[id] = task
        defer { sending[id] = nil }
        do {
            let reply = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard target.routing == routing else { throw Rerouted() }
            return reply
        } catch {
            guard target.routing == routing else { throw Rerouted() }
            stats.update { $0.upstreamFailures += 1 }
            throw error
        }
    }
    /// 不再向旧上游重发，也不让提问者继续等它。
    private func reroute() {
        routing += 1
        for task in sending.values { task.cancel() }
    }

    private struct Fetched {
        /// stored：写入了新结果；kept：上游报错，沿用仍有效的旧结果；
        /// removed：新回答不能缓存，但说明旧记录已失效，已删除；
        /// notStored：上游报错；discarded：等待期间许可已撤销，结果只能交给本次的提问者。
        enum Outcome { case stored, kept, removed, notStored, discarded }
        let entry: CacheEntry
        let outcome: Outcome
    }

    /// 先登记许可再启动独立任务，避免单个调用者取消影响其他等待者。
    private func startFlight(_ query: Message, _ key: CacheKey, _ target: Target, _ origin: Origin) -> Flight {
        let permit = grant(key.name, key, origin: origin)
        let task = Task {
            defer { if flights[key]?.permit == permit { flights[key] = nil } }
            return try await fetch(query, target, permit)
        }
        let flight = Flight(permit: permit, task: task)
        flights[key] = flight
        return flight
    }

    private func cancelPrefetch(_ key: CacheKey, _ flight: Flight) {
        guard permits[flight.permit]?.origin == .prefetch else { return }
        permits[flight.permit] = nil
        flights[key] = nil
        flight.task.cancel()
    }

    private func fetch(_ query: Message, _ target: Target, _ permit: Int) async throws -> Fetched {
        var foreground: Bool { permits[permit]?.origin == .foreground }
        defer { permits[permit] = nil }
        let sent = Date()
        var reply: Message
        do { reply = try await send(Self.upstreamQuery(query), to: target) } catch {
            if permits[permit] == nil, !(error is Rerouted) { throw Superseded(cause: error) }
            // 没有网络时不记住失败，恢复后马上就能查到。
            guard foreground, config.servfailTTL > 0, !(error is Rerouted), !(error is NetworkUnavailable), !Task.isCancelled else { throw error }
            log.error("上游失败，短暂缓存 SERVFAIL：\(error.localizedDescription, privacy: .private)")
            reply = Self.upstreamQuery(query).errorResponse(RCode.servFail)
        }
        // 去掉属于上游会话的扩展选项，只保留 DO 和扩展响应码。
        let extended = reply.edns?.extendedRCode ?? 0
        reply.edns = EDNS(dnssecOK: query.dnssecOK)
        reply.edns?.extendedRCode = extended
        let entry = CacheEntry(reply, minimumTTL: UInt32(config.minimumTTL), errorTTL: UInt32(config.servfailTTL), isExact: isUpstreamHost(query.questions[0].name))
        let key = CacheKey(query), failed = entry.message.rcode == RCode.servFail
        guard let request = permits[permit] else { return Fetched(entry: entry, outcome: .discarded) }
        // 暂停后不再写入后台刷新的结果，即使已经恢复；有客户端在等的照常处理。
        let mode = cache.mode
        guard foreground || !mode.paused && mode.version == request.mode else { return Fetched(entry: entry, outcome: .discarded) }
        let gone = entry.deniesName
        if gone { removeSiblings(of: key, before: sent, older: request.older) }
        // 等待期间另一个查询已经成功，不能用失败盖掉它。
        if failed, let good = cache.update({ $0.peek(key) }), good.isFresh(), good.message.rcode != RCode.servFail { return Fetched(entry: good, outcome: .kept) }
        if !entry.isFresh(), entry.isConclusive {
            remove(key)
            revokeOlder(than: permit, key, allTypes: gone)
            return Fetched(entry: entry, outcome: .removed)
        }
        guard entry.isFresh(), foreground || !failed else { return Fetched(entry: entry, outcome: .notStored) }
        // 提前刷新只更新已有的记录或使用空位，不挤掉别的记录。
        if permits[permit]?.origin == .prefetch, !hasRoom(for: key) {
            // 没有位置保存“不存在”，更早发出的同名查询也不能再写入。
            if gone { revokeOlder(than: permit, key, allTypes: true) }
            return Fetched(entry: entry, outcome: .notStored)
        }
        // 只有真实查询才算使用；后台刷新不能让域名一直保持常用。
        insert(entry, for: key, permit: permit, touched: foreground)
        if !failed { revokeOlder(than: permit, key, allTypes: gone) }
        return Fetched(entry: entry, outcome: .stored)
    }
    /// DoH 上游自己的域名由当前网络的 DNS 解析。登录公共 Wi-Fi 之前可能得到假地址，
    /// 延长有效期会让这个上游在登录后很久都连不上，所以严格按原来的 TTL 使用。
    private func isUpstreamHost(_ name: DNSName) -> Bool { router.bootstrap[name.lowercased] != nil }
    /// 域名不存在时，同名的其他类型也不该再用旧结果，删除后下次重新询问。
    /// 不直接替它们回答“不存在”：有些服务器只对 AAAA 误报，而 A 记录是有的。
    @discardableResult private func removeSiblings(of key: CacheKey, before sent: Date, older: Set<CacheKey>) -> Int {
        var removed = 0
        loading?.gone.insert(.init(key))
        for type in cachedTypes {
            for dnssecOK in [false, true] {
                let sibling = CacheKey(name: key.name, type: type, klass: key.klass, dnssecOK: dnssecOK)
                if sibling == key { continue }
                // 以发出的先后为准：更晚发出的查询得到的结果保留。
                if let entry = cache.update({ $0.peek(sibling) }), entry.isPositive, entry.storedAt < sent || older.contains(sibling) { remove(sibling); removed += 1 }
            }
        }
        return removed
    }
    /// 新结果写入后，更早发出的同一查询不能再写入，之后的提问者也不再等它。
    private func revokeOlder(than permit: Int, _ key: CacheKey, allTypes: Bool = false, excluding: Set<Int> = []) {
        let older = permits.compactMap { id, request -> Int? in
            guard id < permit, !excluding.contains(id), let other = request.key else { return nil }
            if allTypes { return other.name == key.name && other.klass == key.klass ? id : nil }
            return other == key ? id : nil
        }
        for id in older {
            guard let other = permits.removeValue(forKey: id)?.key else { continue }
            if flights[other]?.permit == id { flights[other] = nil }
            if refreshing[other] == id { refreshing[other] = nil }
        }
    }

    private func refreshInBackground(_ key: CacheKey, _ query: Message) async {
        let now = Date()
        // 到这里时可能已经刷新过、被清除、暂停或切换了网络，都以当前状态为准。
        guard !cache.paused, config.optimistic, let entry = cache.update({ $0.peek(key) }),
              !entry.isFresh(now), entry.isStaleUsable(maxAge: Double(config.optimisticMaxAge), now),
              let pool = try? router.select(key.name) else { return }
        guard refreshing.count < 16, refreshing[key] == nil, flights[key] == nil,
              (backoff[key] ?? .distantPast) <= now else { return }
        let permit = grant(key.name, key, origin: .background), target = Target(pool: pool, routing: routing)
        refreshing[key] = permit
        let outcome = try? await fetch(query, target, permit).outcome
        guard refreshing[key] == permit else { return }
        refreshing[key] = nil
        guard target.routing == routing, outcome != .discarded else { return }
        // 上游报错时旧记录仍在，要等一会儿再试。
        if outcome == .stored || outcome == .kept || outcome == .removed { backoff[key] = nil } else {
            backoff = backoff.filter { $0.value > now }
            backoff[key] = Date().addingTimeInterval(5)
        }
    }

    // MARK: 提前刷新

    /// 把上次以来查询过的域名记入历史。
    func recordUses(now: Date = Date()) {
        let touched = cache.takeTouched()
        guard config.prefetch else { return }
        let keys = touched.compactMap { key, entry in !key.dnssecOK && !RRType.dnssec.contains(key.type) && entry.isPositive ? key : nil }
        if history.record(keys, router, now: now) { historyDirty = true }
    }

    /// 刷新缺少、快过期或已经过期的常用域名，由 App 每分钟以及切换网络后调用。
    /// 每批最多 4 条，批次之间停顿，不会一下子发出大量查询。
    public func prefetch(now: Date = Date(), pause: Duration = .seconds(1)) async {
        recordUses(now: now)
        // 读完快照之前不知道还有没有空位；切换完成后 App 会重新安排。
        guard !Task.isCancelled, config.prefetch, !prefetching, !cache.paused, loading == nil else { return }
        prefetching = true
        defer { prefetching = false }
        prefetchAfter = prefetchAfter.filter { $0.value > now }
        let started = epoch
        // 缓存已满时先腾出不能再用的，仍然满就不再加入新的。
        if cache.update({ $0.count >= $0.capacity }) {
            let current = Date()
            _ = cache.pruneAndCount(now: current) { isUsable($0, current) }
        }
        // 先按容量选出常用集合，再找缺失项。期间缩小了容量，也由每次查询前的空位检查停下。
        var due = Array(history.frequent(router, now: now).prefix(config.cacheCapacity).filter { key in
            prefetchAfter[key] == nil && needsPrefetch(key, now)
        }.prefix(100))
        // 断网时尽快停下，下一分钟再试。
        while !Task.isCancelled, !due.isEmpty, started == epoch, config.prefetch, !cache.paused {
            let batch = nextBatch(&due)
            if batch.isEmpty { return }
            let results = await withTaskGroup(of: Bool?.self) { group in
                for key in batch { group.addTask { await self.prefetch(key, now, started) } }
                var results: [Bool] = []
                for await answered in group { if let answered { results.append(answered) } }
                return results
            }
            if results.contains(false) && !results.contains(true) || due.isEmpty { return }
            do { try await Task.sleep(for: pause) } catch { return }
        }
    }

    /// 按常用程度取下一批。空位先留给更常用的域名，剩下的等有空位再补；更新已有的记录不占名额。
    private func nextBatch(_ due: inout [CacheKey]) -> [CacheKey] {
        cache.update { cache in
            var free = cache.capacity - cache.count, batch: [CacheKey] = []
            due.removeAll { key in
                guard batch.count < 4 else { return false }
                if cache.peek(key) == nil {
                    guard free > 0 else { return false }
                    free -= 1
                }
                batch.append(key)
                return true
            }
            return batch
        }
    }

    private func needsPrefetch(_ key: CacheKey, _ now: Date) -> Bool {
        guard history.canRefresh(key, router), !Router.isCaptivePortal(key.name), !router.isLocalNetwork(key.name),
              flights[key] == nil, refreshing[key] == nil else { return false }
        guard let entry = cache.update({ $0.peek(key) }) else { return hasRoom(for: key) }
        let lifetime = entry.expiresAt.timeIntervalSince(entry.storedAt)
        return entry.expiresAt.timeIntervalSince(now) < max(120, lifetime / 10)
    }

    private func hasRoom(for key: CacheKey) -> Bool { cache.update { $0.count < $0.capacity || $0.peek(key) != nil } }

    /// 返回 false 表示没有得到上游回答，nil 表示不必再查询。
    private func prefetch(_ key: CacheKey, _ now: Date, _ started: Int) async -> Bool? {
        // 排队期间可能已被清除、刷新过或换了网络，发送前以当前状态为准。
        guard !Task.isCancelled, started == epoch, config.prefetch, !cache.paused, needsPrefetch(key, now) else { return nil }
        var query = Message.query(key.name, type: key.type)
        query.questions[0].klass = key.klass
        do {
            let target = Target(pool: try router.select(key.name), routing: routing)
            let flight = startFlight(query, key, target, .prefetch)
            let result = try await withTaskCancellationHandler {
                try await flight.task.value
            } onCancel: {
                Task { await self.cancelPrefetch(key, flight) }
            }
            guard result.outcome != .discarded, !Task.isCancelled, started == epoch,
                  config.prefetch, history.canRefresh(key, router) else { return true }
            let entry = result.entry
            // 等待期间缓存满了，没有加入；上游是正常的。
            if result.outcome == .notStored, entry.isFresh(), entry.message.rcode != RCode.servFail { return true }
            if result.outcome == .kept || entry.message.rcode == RCode.servFail {
                // 上游报错，旧记录仍在，过几分钟再试。
                prefetchAfter[key] = Date().addingTimeInterval(300)
            } else if entry.isPositive, entry.expiresAt.timeIntervalSince(entry.storedAt) >= 600 {
                stats.update { $0.prefetched += 1 }
            } else {
                // 有效期太短或已经没有结果的域名，频繁刷新得不偿失。
                prefetchAfter[key] = Date().addingTimeInterval(1800)
            }
            return true
        } catch {
            // 被取消、已被取代或中途换了网络，不算这个域名失败。
            if !Task.isCancelled, !(error is Rerouted), !(error is Superseded), !(error is CancellationError), started == epoch, history.canRefresh(key, router) { prefetchAfter[key] = Date().addingTimeInterval(300) }
            return false
        }
    }

    // MARK: 缓存

    private func grant(_ name: DNSName, _ key: CacheKey? = nil, origin: Origin = .foreground) -> Int {
        lastPermit += 1
        permits[lastPermit] = Permit(name: name.lowercased, key: key, origin: origin, mode: cache.mode.version)
        return lastPermit
    }
    /// 撤销该域名在途查询的写入许可，并让之后的查询重新访问上游。
    private func revoke(_ name: DNSName) {
        permits = permits.filter { $0.value.name != name }
        flights = flights.filter { $0.key.name != name }
        refreshing = refreshing.filter { $0.key.name != name }
        backoff = backoff.filter { $0.key.name != name }
        prefetchAfter = prefetchAfter.filter { $0.key.name != name }
    }
    private func revokeAll() {
        epoch += 1
        finishLoading()
        permits = [:]; flights = [:]; refreshing = [:]; backoff = [:]; prefetchAfter = [:]
    }

    private func finishLoading() {
        loading = nil
        let waiters = loadWaiters
        loadWaiters = []
        for waiter in waiters { waiter.resume() }
    }
    /// 读完快照之前不知道有哪些记录。期间又切换网络或清空时也会返回，由调用者检查许可。
    private func waitForLoading() async {
        if loading != nil { await withCheckedContinuation { loadWaiters.append($0) } }
    }

    private func insert(_ entry: CacheEntry, for key: CacheKey, permit: Int, touched: Bool = false) {
        let now = Date()
        noteChange(key)
        backoff[key] = nil
        cachedTypes.insert(key.type)
        for id in permits.keys where permits[id]?.name == key.name {
            if id > permit { permits[id]?.older.insert(key) } else { permits[id]?.older.remove(key) }
        }
        cache.update { cache in
            let evicted = cache.insert(entry, for: key, touched: touched) { !isUsable($0, now) }
            // 与插入在同一把锁内完成，读者不会看到只更新了一半的地址对。
            cache.settle(key, config: config, now: now)
            settlePartner(of: key, in: &cache, now: now)
            if let evicted {
                noteChange(evicted)
                settlePartner(of: evicted, in: &cache, now: now)
            }
        }
        revision += 1
    }

    private func settlePartner(of key: CacheKey, in cache: inout ClockCache, now: Date) {
        if let other = key.otherAddress, cache.settle(other, config: config, now: now) { noteChange(other) }
    }

    private func settleAll(_ now: Date) {
        for entry in cache.entries() where !entry.isPositive {
            let key = CacheKey(entry.message)
            if cache.update({ $0.settle(key, config: config, now: now) }) {
                noteChange(key)
                revision += 1
            }
        }
    }

    private func noteChange(_ key: CacheKey) { loading?.changed.insert(key) }

    private func remove(_ key: CacheKey) {
        noteChange(key)
        cache.update { cache in
            cache.remove(key)
            settlePartner(of: key, in: &cache, now: Date())
        }
        revision += 1
    }

    private func isUsable(_ entry: CacheEntry, _ now: Date) -> Bool {
        entry.isFresh(now) || (config.optimistic && entry.isStaleUsable(maxAge: Double(config.optimisticMaxAge), now))
    }

    private func resize() {
        let now = Date()
        let removed = cache.update { cache in
            let before = cache.count
            cache.resize(to: config.cacheCapacity, onEvict: { cache, key in
                noteChange(key)
                settlePartner(of: key, in: &cache, now: now)
            }) { !isUsable($0, now) }
            return before - cache.count
        }
        // 磁盘上的也要跟着减少，否则重启后又会出现。
        if removed > 0 { revision += 1 }
    }

    /// changed 表示有记录按现在的设置被舍弃或缩短，磁盘内容需要更新。
    private static func restore(_ store: SnapshotStore, _ router: Router, _ config: Config) -> (cache: ClockCache, changed: Bool) {
        do {
            let saved = try store.load(group: router.group, identity: identity(router, config))
            return SnapshotPolicy(router, config).merge(saved, now: Date())
        } catch {
            log.error("读取缓存快照失败，从空缓存开始：\(error.localizedDescription)")
            return (ClockCache(capacity: config.cacheCapacity), false)
        }
    }

    private static func identity(_ router: Router, _ config: Config) -> String { "ttl=\(config.minimumTTL)\n\(router.identity)" }

    /// 编码和写盘在另一个 actor 中进行，不耽误回答查询。
    public func save() async throws {
        recordUses()
        let started = epoch
        // 历史文件不可写时仍要保存快照，避免已清除的记录在重启后恢复。
        var failures: [String] = []
        do { try await saveHistory() } catch {
            failures.append(tr("使用历史保存失败", "Couldn't save usage history") + " — " + error.localizedDescription)
        }
        // 切组已经把旧组交给 leave；不能把新组尚未加载完的内容当成旧组保存。
        if started == epoch, revision != savedRevision {
            let current = revision
            saveOrder += 1
            do {
                try await disk.save(group: router.group, snapshot: snapshot(), order: saveOrder)
                if started == epoch { savedRevision = max(savedRevision, current) }
            } catch {
                failures.append(tr("缓存快照保存失败", "Couldn't save the cache snapshot") + " — " + error.localizedDescription)
            }
        }
        if !failures.isEmpty { throw DNSError(failures.joined(separator: "\n")) }
    }

    private func saveHistory() async throws {
        if historyPurge {
            historyPurge = false
            saveOrder += 1
            do { try await disk.removeAllHistory(order: saveOrder) } catch {
                historyPurge = true
                throw error
            }
        }
        guard historyDirty else { return }
        historyDirty = false
        saveOrder += 1
        do { try await disk.saveHistory(history, order: saveOrder) } catch {
            historyDirty = true
            throw error
        }
    }

    private func snapshot() -> SnapshotDisk.Snapshot {
        .init(identity: Self.identity(router, config), entries: cache.entries(), changes: loading, policy: SnapshotPolicy(router, config))
    }

    /// 没删掉的，下次启动时再删。
    private func removeProfiles(_ groups: Set<String>) async {
        if groups.isEmpty { return }
        saveOrder += 1
        do { try await disk.removeProfiles(groups, order: saveOrder) } catch { log.error("删除旧配置的文件失败：\(error.localizedDescription)") }
    }

    /// 应用新配置或新网络；缓存归属变化时保存旧组并恢复新组。
    public func update(config newConfig: Config, router newRouter: Router) async {
        recentNetworkPool = nil
        recordUses()
        if config.prefetch, !newConfig.prefetch {
            // 关闭后不再保留使用历史，已经发出的提前刷新也不再写入。
            for (key, flight) in flights { cancelPrefetch(key, flight) }
            prefetchAfter = [:]
            history = FrequentDomains(); historyDirty = false; historyPurge = true
        }
        let deleted = Set(config.profiles.map(\.cacheGroup)).subtracting(newConfig.profiles.map(\.cacheGroup))
        if !deleted.isEmpty {
            deleted.forEach { history.forget($0) }
            // 排在删除之前的历史保存会被跳过，需要重新保存一次。
            if newConfig.prefetch { historyDirty = true }
        }
        if history.removeConfigured(newRouter) { historyDirty = true }
        let identity = Self.identity(newRouter, newConfig)
        let changed = Self.identity(router, config) != identity || router.group != newRouter.group
        // 只改了缓存时间等设置时，在途的查询可以照常等到回答。
        if router.identity != newRouter.identity || router.networkPool?.identity != newRouter.networkPool?.identity { reroute() }
        guard changed else {
            let negativeChanged = newConfig.negativeTTLs != config.negativeTTLs
            let shortenFailures = newConfig.servfailTTL < config.servfailTTL
            config = newConfig
            router = newRouter
            cache.apply(newConfig)
            if shortenFailures {
                cache.limitFailureTTL(newConfig.servfailTTL)
                revision += 1
            }
            if negativeChanged { settleAll(Date()) }
            resize()
            await removeProfiles(deleted)
            do { try await saveHistory() } catch { log.error("保存使用历史失败：\(error.localizedDescription)") }
            return
        }
        let oldGroup = router.group
        let oldSnapshot = revision != savedRevision ? snapshot() : nil
        // 先切换再等待磁盘，期间的查询已经属于新网络。
        revokeAll()
        let started = epoch
        saveOrder += 1
        let order = saveOrder
        config = newConfig
        router = newRouter
        cache.replace(ClockCache(capacity: newConfig.cacheCapacity), newConfig)
        loading = SnapshotChanges()
        revision = 0; savedRevision = 0
        // 先写完旧组：即使马上又切换网络，它的内容也不会漏存。
        if let oldSnapshot, !deleted.contains(oldGroup) { await disk.leave(group: oldGroup, snapshot: oldSnapshot, order: order) }
        await removeProfiles(deleted)
        do { try await saveHistory() } catch { log.error("保存使用历史失败：\(error.localizedDescription)") }
        guard started == epoch else { return }
        defer { if started == epoch { finishLoading() } }
        do {
            let loaded = try await disk.load(group: newRouter.group, identity: identity)
            guard started == epoch else { return }
            let now = Date()
            // 期间写入又已失效的不占位置；是否改动过另有记录，不会因此恢复旧结果。
            _ = cache.pruneAndCount(now: now) { isUsable($0, now) }
            let current = cache.entries()
            let merged = SnapshotPolicy(router, config).merge(loaded, keeping: current, changes: loading, now: now)
            cachedTypes.formUnion(merged.cache.keys.map(\.type))
            if current.isEmpty {
                cache.replace(merged.cache, config)
            } else {
                // 先释放因配对而失效的槽位。原位更新保留加载期间的命中标记。
                for entry in current where !entry.isPositive {
                    let key = CacheKey(entry.message)
                    if merged.cache.peek(key) == nil { cache.update { $0.remove(key) } }
                }
                for entry in merged.cache.entries {
                    let key = CacheKey(entry.message)
                    _ = cache.update { $0.insert(entry, for: key) { _ in false } }
                }
            }
            if merged.changed { revision += 1 }
        } catch { log.error("读取缓存快照失败，从空缓存开始：\(error.localizedDescription)") }
    }

    public nonisolated func recordLatency(_ seconds: Double) {
        stats.record { $0.responses += 1; $0.totalLatency += seconds }
    }

    public func usage() -> Usage {
        let now = Date()
        var usage = Usage()
        usage.group = router.group
        (usage.fresh, usage.stale) = cache.pruneAndCount(now: now) { isUsable($0, now) }
        usage.capacity = config.cacheCapacity
        let stats = stats.current
        usage.total = stats.total
        usage.recent = stats.recent(now: now)
        usage.upstreamQueries = stats.upstreamQueries
        usage.upstreamFailures = stats.upstreamFailures
        usage.prefetched = stats.prefetched
        usage.frequentDomains = Set(history.frequent(router, now: now).map(\.name)).count
        usage.learningDomains = history.learningCount(router, now: now)
        usage.fileBytes = store.fileBytes(group: router.group)
        return usage
    }

    public func show(_ domain: String) async throws -> String {
        let name = try DNSName(domain).lowercased
        // 还没读完时不能说“未缓存”。等待期间又切换了网络，就继续等新的读完。
        while loading != nil { await waitForLoading() }
        let now = Date()
        let found = cache.matching(name).filter { isUsable($0.value, now) }
        if found.isEmpty { return tr("\(name) 未缓存", "\(name) is not cached") }
        return found.sorted { ($0.key.type, $0.key.dnssecOK ? 1 : 0) < ($1.key.type, $1.key.dnssecOK ? 1 : 0) }.map { key, entry in
            let left = Int(entry.expiresAt.timeIntervalSince(now))
            let title = "\(RRType.text(key.type)) \(RCode.text(entry.message.rcode)) " + (left > 0 ? tr("剩余 \(left) 秒", "\(left) s left") : tr("已过期", "expired")) + (key.dnssecOK ? " DO" : "")
            return ([title] + entry.message.answers.map { "  \(RRType.text($0.type)) \($0.dataText)" }).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    public func flush(_ domain: String) async throws -> String {
        let name = try DNSName(domain).lowercased
        let keys = cache.matching(name).map(\.key)
        revoke(name)
        loading?.cleared.insert(name)
        cache.update { cache in keys.forEach { cache.remove($0) } }
        history.remove(name)
        historyDirty = true
        revision += 1
        try await save()
        return tr("已清除 \(name) 的 \(keys.count) 条缓存", "Cleared \(plural(keys.count, "cache entry", "cache entries")) for \(name)")
    }

    public func flushAll() async throws -> String {
        let count = cache.update { $0.count }
        revokeAll()
        cache.replace(ClockCache(capacity: config.cacheCapacity), config)
        // 清空时连使用历史一起忘掉；其他网络的内部域名不受影响。
        history.removeAll(in: router.group); historyDirty = true
        revision += 1
        try await save()
        return tr("已清空当前组的 \(count) 条缓存", "Cleared \(plural(count, "cache entry", "cache entries")) for the current profile")
    }

    /// 重新查询已有的类型；没有缓存时查询 A 和 AAAA。任何一项失败都保留原记录。
    public func refresh(_ domain: String) async throws -> String {
        let name = try DNSName(domain).lowercased, mode = cache.mode
        // batch 管整批是否还有效；每种记录另外登记，才能和其他查询比较先后。
        let batch = grant(name)
        var granted = [batch]
        defer { for id in granted { permits[id] = nil } }
        func checkPermit() throws {
            try Task.checkCancellation()
            guard cache.mode.version == mode.version else { throw DNSError(tr("期间 DNSBar 已暂停或恢复，未写入结果", "DNSBar was paused or resumed meanwhile; the result was not stored")) }
            guard permits[batch] != nil else { throw DNSError(tr("期间网络已切换或缓存被清除，未写入结果", "The network changed or the cache was cleared meanwhile; the result was not stored")) }
        }
        // 刚切换网络时先等缓存读完，否则会漏掉已有的类型。
        await waitForLoading()
        try checkPermit()
        if Router.isCaptivePortal(name) { throw DNSError(tr("\(name) 用于检测 Wi-Fi 登录，从不缓存", "\(name) is used to detect Wi-Fi login pages and is never cached")) }
        if router.isLocalNetwork(name) { throw DNSError(tr("\(name) 是局域网名称，每次都直接询问当前网络的 DNS，不缓存", "\(name) is a local network name. It always goes to the current network's DNS and is never cached")) }
        if mode.paused { throw DNSError(tr("暂停期间不能刷新，请先恢复", "Can't refresh while paused. Resume first")) }
        let target = Target(pool: try router.select(name), routing: routing)
        var queries = cache.matching(name).map { key, _ in
            var query = Message.query(name, type: key.type)
            query.questions[0].klass = key.klass
            query.edns = EDNS(dnssecOK: key.dnssecOK)
            return query
        }
        if queries.isEmpty { queries = [RRType.a, RRType.aaaa].map { Message.query(name, type: $0) } }
        var updates: [(permit: Int, sent: Date, key: CacheKey, entry: CacheEntry)] = []
        var referred = false
        for query in queries {
            // 换网络或暂停后，剩下的查询不能再发给原来的上游。
            try checkPermit()
            let key = CacheKey(query), permit = grant(name, key)
            granted.append(permit)
            let sent = Date()
            var reply = try await send(Self.upstreamQuery(query), to: target)
            try checkPermit()
            guard reply.rcode == RCode.noError || reply.rcode == RCode.nxDomain else {
                throw DNSError(tr("\(RRType.text(query.questions[0].type)) 上游返回 \(RCode.text(reply.rcode))，保留原缓存", "Upstream returned \(RCode.text(reply.rcode)) for \(RRType.text(query.questions[0].type)); the existing cache was kept"))
            }
            // 没有回答这一种，保留它原来的记录，不影响其他类型。
            if reply.isReferral { referred = true; continue }
            reply.edns = EDNS(dnssecOK: query.dnssecOK)
            let entry = CacheEntry(reply, minimumTTL: UInt32(config.minimumTTL), isExact: isUpstreamHost(name))
            if entry.isFresh() || entry.isConclusive { updates.append((permit, sent, key, entry)) }
        }
        if updates.isEmpty, referred {
            throw DNSError(tr("上游只返回了转介，保留原缓存", "The upstream returned only a referral. The existing cache was kept."))
        }
        guard !updates.isEmpty else { throw DNSError(tr("上游响应不可缓存，未修改缓存", "The upstream response can't be cached; the cache was not modified")) }
        // 许可已撤销的，说明期间有更晚发出的查询写入了更新的结果，保留那一份。
        // 等待其他类型时可能已经过期，写入前重新检查，只统计真正写入的。
        var inserted: [CacheKey] = []
        var removed = 0, superseded = 0
        // 按否定查询各自的发出时间和许可清理并发请求。先清理再整批写入，
        // 避免同批 AAAA 误报导致有效的 A 回答被撤销。
        let sameBatch = Set(granted)
        for update in updates where update.entry.deniesName && permits[update.permit] != nil {
            removed += removeSiblings(of: update.key, before: update.sent, older: permits[update.permit]?.older ?? [])
            revokeOlder(than: update.permit, update.key, allTypes: true, excluding: sameBatch)
        }
        for (permit, _, key, entry) in updates {
            guard permits[permit] != nil else { superseded += 1; continue }
            if entry.isFresh() {
                insert(entry, for: key, permit: permit)
                inserted.append(key)
            } else {
                if cache.update({ $0.peek(key) }) != nil { removed += 1 }
                remove(key)
            }
            revokeOlder(than: permit, key)
        }
        // 同批次后插入的记录可能挤掉先前的记录，只报告提交结束时仍保留的条数。
        let written = cache.update { cache in inserted.count { cache.peek($0) != nil } }
        if !inserted.isEmpty || removed > 0 { try await save() }
        if written > 0 { return tr("已刷新 \(name) 的 \(written) 条缓存", "Refreshed \(plural(written, "cache entry", "cache entries")) for \(name)") }
        if removed > 0 { return tr("上游的新回答不能缓存，已删除 \(name) 的 \(removed) 条旧缓存", "The new upstream response can't be cached; removed \(plural(removed, "old cache entry", "old cache entries")) for \(name)") }
        if superseded > 0 { return tr("\(name) 期间已有更新的查询结果，保留那一份", "A newer result for \(name) arrived meanwhile and was kept") }
        throw DNSError(tr("上游响应不可缓存，未修改缓存", "The upstream response can't be cached; the cache was not modified"))
    }
}

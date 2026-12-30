import Foundation

/// 固定容量的缓存，用 CLOCK 算法淘汰。
///
/// 记录排成一圈，命中时只打一个标记。需要空位时指针沿圈前进：带标记的清掉标记、放过一次，
/// 没有标记的淘汰。不需要排序，每次只腾出一个位置。
struct ClockCache {
    private struct Slot { let key: CacheKey; var entry: CacheEntry; var used: Bool; var touched: Bool }

    private var index: [CacheKey: Int] = [:]
    private var slots: [Slot?] = []
    private var free: [Int] = []
    private var hand = 0
    private(set) var capacity: Int

    init(capacity: Int) { self.capacity = max(1, capacity) }

    var count: Int { index.count }
    var keys: some Sequence<CacheKey> { index.keys }
    /// 圈的长度，包括空位。
    var slotCount: Int { slots.count }
    /// 按圈上的顺序返回。
    var entries: [CacheEntry] { entries(in: slots.indices) }
    func entries(in range: Range<Int>) -> [CacheEntry] { slots[range].compactMap { $0?.entry } }

    /// 读取并标记为最近用过。
    mutating func hit(_ key: CacheKey) -> CacheEntry? {
        guard let position = index[key], let slot = slots[position] else { return nil }
        if !slot.used { slots[position]!.used = true }
        if !slot.touched { slots[position]!.touched = true }
        return slot.entry
    }
    /// 只查看，不影响淘汰。
    func peek(_ key: CacheKey) -> CacheEntry? { index[key].flatMap { slots[$0]?.entry } }

    /// `isDead` 判断记录是否已经不能再用；指针遇到这样的记录会直接淘汰，不看标记。
    /// `touched` 表示这次写入来自真实的查询，而不是后台刷新或恢复。
    /// 返回被淘汰的键，供调用方更新它的另一种地址。
    @discardableResult mutating func insert(_ entry: CacheEntry, for key: CacheKey, touched: Bool = false, isDead: (CacheEntry) -> Bool) -> CacheKey? {
        if let position = index[key] {
            slots[position]!.entry = entry
            if touched { slots[position]!.touched = true }
            return nil
        }
        let evicted = count >= capacity ? evict(isDead) : nil
        // 新记录不带标记：只查过一次的域名不会挤掉常用的。
        let slot = Slot(key: key, entry: entry, used: false, touched: touched)
        if let position = free.popLast() {
            slots[position] = slot
            index[key] = position
        } else {
            index[key] = slots.count
            slots.append(slot)
        }
        return evicted
    }

    /// 修改已有的否定回答，不触碰 CLOCK 使用标记，也不分配新槽位。
    @discardableResult mutating func settle(_ key: CacheKey, config: Config, now: Date) -> Bool {
        guard let position = index[key], let entry = slots[position]?.entry, !entry.isPositive,
              let changed = entry.adjusted(for: key.otherAddress.flatMap({ peek($0) }), config: config, now: now) else { return false }
        if changed.isFresh(now) { slots[position]?.entry = changed } else { remove(key) }
        return true
    }

    /// 取出上次调用以来被查询过的记录。
    mutating func takeTouched(in range: Range<Int>) -> [(CacheKey, CacheEntry)] {
        range.compactMap { position in
            guard let slot = slots[position], slot.touched else { return nil }
            slots[position]!.touched = false
            return (slot.key, slot.entry)
        }
    }

    mutating func remove(_ key: CacheKey) {
        guard let position = index.removeValue(forKey: key) else { return }
        slots[position] = nil
        free.append(position)
    }

    mutating func limitFailureTTL(_ seconds: Int, now: Date, in range: Range<Int>) {
        for position in range {
            guard let slot = slots[position], slot.entry.message.rcode == RCode.servFail else { continue }
            if let entry = slot.entry.limitingFailureTTL(seconds, now: now) {
                slots[position]?.entry = entry
            } else {
                remove(slot.key)
            }
        }
    }

    func matching(_ name: DNSName, in range: Range<Int>) -> [(key: CacheKey, value: CacheEntry)] {
        slots[range].compactMap { slot in
            guard let slot, slot.key.name == name else { return nil }
            return (slot.key, slot.entry)
        }
    }

    mutating func pruneAndCount(in range: Range<Int>, now: Date, keepStale: (CacheEntry) -> Bool) -> Int {
        var fresh = 0
        for position in range {
            guard let slot = slots[position] else { continue }
            if slot.entry.isFresh(now) { fresh += 1 }
            else if !keepStale(slot.entry) { remove(slot.key) }
        }
        return fresh
    }

    /// 每次淘汰后立即调整关联记录。若它也失效，就少淘汰一条，不必暂存所有被淘汰的键。
    mutating func resize(to newCapacity: Int, onEvict: (inout ClockCache, CacheKey) -> Void = { _, _ in },
                         isDead: (CacheEntry) -> Bool) {
        capacity = max(1, newCapacity)
        while count > capacity {
            let key = evict(isDead)
            onEvict(&self, key)
        }
        guard slots.count > capacity else { return }
        // 去掉空位，保持从指针开始的先后顺序。
        slots = (slots[hand...] + slots[..<hand]).filter { $0 != nil }
        index = Dictionary(uniqueKeysWithValues: slots.enumerated().map { ($1!.key, $0) })
        free = []; hand = 0
    }

    /// 最多转两圈：第一圈清掉标记，第二圈必定能找到。
    private mutating func evict(_ isDead: (CacheEntry) -> Bool) -> CacheKey {
        precondition(count > 0)
        while true {
            let position = hand
            hand = (hand + 1) % slots.count
            guard let slot = slots[position] else { continue }
            if slot.used, !isDead(slot.entry) { slots[position]!.used = false; continue }
            remove(slot.key)
            return slot.key
        }
    }
}

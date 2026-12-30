import Foundation
import Testing
@testable import DNSCore
@testable import HelperShared
import Localization
import os

/// 可控的本机假上游，用真实 UDP/TCP 端口验证收发。
final class FakeUpstream: @unchecked Sendable {
    let port: UInt16
    private let udpSource: DispatchSourceRead, tcpSource: DispatchSourceRead
    private let seen = OSAllocatedUnfairLock(initialState: [Message]())
    var queries: [Message] { seen.withLock { $0 } }

    init(delay: Double = 0, _ handler: @escaping @Sendable (Message, Bool) -> Message?) throws {
        func bound(_ type: Int32, _ port: UInt16) -> (Int32, UInt16) {
            let descriptor = socket(AF_INET, type, 0)
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(descriptor, $0, size); getsockname(descriptor, $0, &size) }
            }
            return (descriptor, UInt16(bigEndian: address.sin_port))
        }
        var (stream, port) = bound(SOCK_STREAM, 0)
        var (datagram, udpPort) = bound(SOCK_DGRAM, port)
        // 同号的 UDP 端口可能正被别的程序使用，换一个再试。
        for _ in 0..<20 where udpPort != port {
            close(stream); close(datagram)
            (stream, port) = bound(SOCK_STREAM, 0)
            (datagram, udpPort) = bound(SOCK_DGRAM, port)
        }
        guard udpPort == port, port != 0, listen(stream, 8) == 0,
              fcntl(datagram, F_SETFL, O_NONBLOCK) == 0, fcntl(stream, F_SETFL, O_NONBLOCK) == 0 else {
            close(stream); close(datagram)
            throw DNSError("Failed to open test upstream")
        }
        let tcp = stream, udp = datagram
        self.port = port
        // 监听器不持有测试对象。取消与延迟回包在同一队列处理，避免向已复用的描述符写入。
        let queue = DispatchQueue(label: "dnsbar.test.upstream")
        let udpSource = DispatchSource.makeReadSource(fileDescriptor: udp, queue: queue)
        let tcpSource = DispatchSource.makeReadSource(fileDescriptor: tcp, queue: queue)
        self.udpSource = udpSource; self.tcpSource = tcpSource
        udpSource.setCancelHandler { close(udp) }
        tcpSource.setCancelHandler { close(tcp) }
        udpSource.setEventHandler { [weak self, seen] in
            var buffer = [UInt8](repeating: 0, count: 65_535)
            var peer = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &size) } }
            guard count > 0, let query = try? Message(Array(buffer[..<count])) else { return }
            seen.withLock { $0.append(query) }
            let target = peer, length = size
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let reply = handler(query, false)?.encoded() else { return }
                queue.async { [weak self] in
                    guard self != nil else { return }
                    var target = target
                    _ = withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, reply, reply.count, 0, $0, length) } }
                }
            }
        }
        tcpSource.setEventHandler { [seen] in
            let client = accept(tcp, nil, nil)
            guard client >= 0 else { return }
            DispatchQueue.global().async {
                defer { close(client) }
                var limit = timeval(tv_sec: 3, tv_usec: 0), yes: Int32 = 1
                _ = fcntl(client, F_SETFL, 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
                var head = [UInt8](repeating: 0, count: 2)
                guard recv(client, &head, 2, MSG_WAITALL) == 2 else { return }
                let length = Int(head[0]) << 8 | Int(head[1])
                var buffer = [UInt8](repeating: 0, count: length)
                guard length > 0, recv(client, &buffer, length, MSG_WAITALL) == length,
                      let query = try? Message(buffer), let reply = handler(query, true)?.encoded(), reply.count <= 65535 else { return }
                seen.withLock { $0.append(query) }
                let bytes = [UInt8(reply.count >> 8), UInt8(reply.count & 255)] + reply
                send(client, bytes, bytes.count, 0)
            }
        }
        udpSource.activate(); tcpSource.activate()
    }
    deinit { udpSource.cancel(); tcpSource.cancel() }
    var pool: UpstreamPool { get throws { try UpstreamPool([Upstream("udp://127.0.0.1:\(port)", timeout: 2)]) } }
}

/// TCP 随机得到的端口，同号的 UDP 端口可能正被别的程序使用，换一个再试。
func localServer(_ resolver: Resolver) throws -> DNSServer {
    for _ in 0..<20 { if let server = try? DNSServer(port: 0, resolver: resolver) { return server } }
    return try DNSServer(port: 0, resolver: resolver)
}

func reply(_ query: Message, rcode: UInt16 = 0, ttl: UInt32 = 60, count: Int = 1) -> Message {
    var message = query.errorResponse(rcode)
    if rcode == 0 { message.answers = (0..<count).map { Record(name: query.questions[0].name, type: RRType.a, ttl: ttl, data: [10, 0, UInt8($0 >> 8), UInt8($0 & 255)]) } }
    return message
}
func question(_ name: String, _ type: UInt16 = RRType.a) throws -> Message {
    var query = Message.query(try DNSName(name), type: type)
    query.id = 77
    return query
}
/// 依次发送查询，返回 ID、问题和内容都正确的回答数。
func askRepeatedly(_ port: UInt16, client: Int, count: Int) -> Int {
    let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in(), limit = timeval(tv_sec: 3, tv_usec: 0), buffer = [UInt8](repeating: 0, count: 2048)
    address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    return (0..<count).reduce(0) { good, step in
        var query = try! question("h\((client * 5 + step) % 40).example.com")
        query.id = UInt16(client * 1000 + step)
        let packet = query.encoded()
        send(descriptor, packet, packet.count, 0)
        let size = recv(descriptor, &buffer, buffer.count, 0)
        guard size > 0, let answer = try? Message(Array(buffer[..<size])) else { return good }
        return good + (answer.id == query.id && answer.questions == query.questions && answer.answers.count == 1 ? 1 : 0)
    }
}
func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("dnsbar-test-\(UUID().uuidString)") }
func resolver(_ upstream: FakeUpstream, _ change: (inout Config) -> Void = { _ in }, directory: URL = temporary()) throws -> Resolver {
    var config = Config()
    change(&config)
    return Resolver(config: config, router: Router(pool: try upstream.pool), store: SnapshotStore(directory: directory))
}

@Suite struct MessageTests {
    @Test func roundTripKeepsRecordsAndExpandsCompressedNames() throws {
        // www.example.com CNAME example.com，两处域名都用压缩指针。
        let bytes: [UInt8] = [0, 9, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]
            + [3] + Array("www".utf8) + [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 5, 0, 1]
            + [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 2, 0xC0, 16]
        let message = try Message(bytes)
        #expect(message.answers[0].name.description == "www.example.com")
        #expect(message.answers[0].dataText == "example.com")
        #expect(try Message(message.encoded()) == message)
    }
    @Test func malformedInputIsRejectedWithoutCrashing() throws {
        // 指向自身的压缩指针。
        #expect(throws: DNSError.self) { try Message([0, 1, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 12, 0, 1, 0, 1]) }
        var valid = reply(try question("a.example.com"), count: 3)
        valid.edns = EDNS()
        let bytes = valid.encoded()
        for length in 0..<bytes.count { _ = try? Message(Array(bytes[..<length])) }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var changed = bytes
            for _ in 0..<4 { changed[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            if let message = try? Message(changed) { _ = message.encoded(); _ = message.answers.map(\.dataText); _ = message.questions.map(\.name.description) }
        }
    }
    @Test func suffixMatchingRespectsLabelBoundaries() throws {
        let suffix = try DNSName("campus.example")
        #expect(try DNSName("campus.example").isWithin(suffix))
        #expect(try DNSName("www.campus.example").isWithin(suffix))
        #expect(try !DNSName("notcampus.example").isWithin(suffix))
        #expect(try !DNSName("ac.uk").isWithin(suffix))
        #expect(throws: DNSError.self) { try DNSName("*.example.com") }
    }
}

@Suite struct CacheTests {
    @Test func minimumTTLRaisesShortAnswersAndLeavesDNSSECAlone() throws {
        let query = try question("example.com"), now = Date()
        let entry = CacheEntry(reply(query, ttl: 60), minimumTTL: 3600, now: now)
        #expect(entry.expiresAt == now.addingTimeInterval(3600))
        #expect(entry.response(to: query, now: now.addingTimeInterval(100)).answers[0].ttl == 3500)
        #expect(CacheEntry(reply(query, ttl: 7200), minimumTTL: 3600, now: now).expiresAt == now.addingTimeInterval(7200))
        var secure = query
        secure.edns = EDNS(dnssecOK: true)
        #expect(CacheEntry(reply(secure, ttl: 60), minimumTTL: 3600, now: now).expiresAt == now.addingTimeInterval(60))
    }
    @Test func negativeAnswersFollowSOA() throws {
        let query = try question("missing.example.com"), now = Date()
        var message = reply(query, rcode: RCode.nxDomain)
        #expect(!CacheEntry(message, minimumTTL: 3600, now: now).isFresh(now))
        let soa = DNSName.root.wire + DNSName.root.wire + [UInt8](repeating: 0, count: 18) + [0, 30]
        message.authorities = [Record(name: .root, type: RRType.soa, ttl: 900, data: soa)]
        #expect(CacheEntry(message, minimumTTL: 3600, now: now).expiresAt == now.addingTimeInterval(30))
    }
    @Test func concurrentQueriesShareOneUpstreamRequestAndThenHitCache() async throws {
        let upstream = try FakeUpstream(delay: 0.2) { query, _ in reply(query) }
        let resolver = try resolver(upstream)
        await withTaskGroup(of: Message.self) { group in
            for index in 0..<50 {
                group.addTask {
                    var query = try! question(index % 2 == 0 ? "Example.com" : "example.COM")
                    query.id = UInt16(index)
                    return await resolver.answer(query)
                }
            }
            for await message in group { #expect(message.answers.count == 1) }
        }
        let query = try question("EXAMPLE.com"), answer = await resolver.answer(query)
        #expect(answer.id == 77 && answer.questions == query.questions)
        #expect(upstream.queries.count == 1)
        #expect(await resolver.usage().total.freshHits == 1)
    }
    @Test func snapshotRestoresOnlyForSameIdentity() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try resolver(upstream, directory: directory)
        _ = await first.answer(try question("example.com"))
        try await first.save()
        let second = try resolver(upstream, directory: directory)
        #expect(await second.answer(try question("example.com")).answers.count == 1)
        #expect(upstream.queries.count == 1)
        let other = try resolver(upstream, { $0.minimumTTL = 10 }, directory: directory)
        #expect(await other.usage().fresh == 0)
    }
    @Test func switchingNetworksIsolatesAndRestoresCache() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = Config()
        config.upstreams = ["udp://127.0.0.1:\(upstream.port)"]
        var home = NetworkContext(), cafe = NetworkContext()
        home.ssid = "Home"; cafe.ssid = "Cafe"
        config.profiles = [WifiProfile(name: "home", ssid: "Home"), WifiProfile(name: "cafe", ssid: "Cafe")]
        let resolver = Resolver(config: config, router: try Router(config: config, network: home), store: SnapshotStore(directory: directory))
        _ = await resolver.answer(try question("example.com"))
        await resolver.update(config: config, router: try Router(config: config, network: cafe))
        #expect(await resolver.usage().fresh == 0)
        await resolver.update(config: config, router: try Router(config: config, network: home))
        #expect(await resolver.usage().fresh == 1)
    }
    @Test func clockMatchesAPlainModelUnderRandomUse() throws {
        var cache = ClockCache(capacity: 50), model: [CacheKey: UInt32] = [:], random = SystemRandomNumberGenerator()
        let queries = try (0..<200).map { try question("h\($0).example.com") }
        for step in 0..<20_000 {
            let query = queries.randomElement(using: &random)!, key = CacheKey(query)
            switch Int.random(in: 0..<20, using: &random) {
            case 0: cache.remove(key); model[key] = nil
            case 1 where step % 50 == 0:
                cache.resize(to: Int.random(in: 1...80, using: &random)) { _ in false }
            case 2...9: _ = cache.hit(key)
            default:
                cache.insert(CacheEntry(reply(query, ttl: UInt32(step + 1)), minimumTTL: 1), for: key) { _ in false }
                model[key] = UInt32(step + 1)
                #expect(cache.peek(key) != nil)
            }
            #expect(cache.count <= cache.capacity && cache.entries.count == cache.count)
            // 可以被淘汰，但留下的必须是最后写入的内容。
            for key in cache.keys where step % 100 == 0 { #expect(cache.peek(key)?.message.answers[0].ttl == model[key]) }
        }
    }
    @Test func clockKeepsUsedEntriesAndDropsDeadOnesFirst() throws {
        var cache = ClockCache(capacity: 4)
        let queries = try (0..<6).map { try question("h\($0).example.com") }, keys = queries.map { CacheKey($0) }
        for index in 0..<4 { cache.insert(CacheEntry(reply(queries[index], ttl: UInt32(index + 1)), minimumTTL: 1), for: keys[index]) { _ in false } }
        for index in [0, 1, 3] { _ = cache.hit(keys[index]) }
        cache.insert(CacheEntry(reply(queries[4]), minimumTTL: 1), for: keys[4]) { _ in false }
        #expect(cache.peek(keys[2]) == nil && cache.count == 4)
        // 已经不能用的记录即使有标记也先淘汰。
        cache.insert(CacheEntry(reply(queries[5]), minimumTTL: 1), for: keys[5]) { $0.message.answers[0].ttl == 4 }
        #expect(cache.peek(keys[3]) == nil && cache.peek(keys[0]) != nil && cache.peek(keys[1]) != nil)
    }
    @Test func parallelHitsStayCorrectWhileCacheChanges() async throws {
        let upstream = try FakeUpstream { query, _ in
            // 回答里带上域名编号，便于发现串答案。
            var answer = reply(query)
            let number = Int(query.questions[0].name.description.dropFirst().prefix { $0.isNumber })!
            answer.answers[0] = Record(name: query.questions[0].name, type: RRType.a, ttl: 60, data: [10, 0, 0, UInt8(number)])
            return answer
        }
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = try resolver(upstream, { $0.cacheCapacity = 30 }, directory: directory)
        let wrong = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for step in 0..<1500 {
                        let number = (step * 7 + worker) % 40
                        var query = try! question("h\(number).example.com")
                        query.id = UInt16(step)
                        let answer = await resolver.answer(query)
                        if answer.id != query.id || answer.answers.first?.data != [10, 0, 0, UInt8(number)] { wrong.withLock { $0 += 1 } }
                    }
                }
            }
            group.addTask {
                for step in 0..<40 {
                    _ = try? await resolver.flush("h\(step).example.com")
                    if step % 10 == 0 { _ = try? await resolver.flushAll() }
                    let usage = await resolver.usage()
                    if usage.fresh > 30 { wrong.withLock { $0 += 1 } }
                }
            }
        }
        #expect(wrong.withLock { $0 } == 0)
        let total = await resolver.usage().total
        #expect(total.requests == 12_000)
        #expect(total.freshHits + total.coalesced + total.misses == 12_000)
    }
    @Test func capacityIsBoundedAndRecentEntriesSurvive() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }
        let resolver = try resolver(upstream) { $0.cacheCapacity = 20 }
        for index in 0..<60 {
            _ = await resolver.answer(try question("h\(index).example.com"))
            _ = await resolver.answer(try question("h0.example.com"))
        }
        let usage = await resolver.usage()
        #expect(usage.fresh <= 20)
        #expect(upstream.queries.filter { $0.questions[0].name.description == "h0.example.com" }.count == 1)
    }
    @Test func failuresAreCachedBrieflyAndManagementWorks() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query, rcode: RCode.servFail) }
        let failing = try resolver(upstream)
        #expect(await failing.answer(try question("bad.example.com")).rcode == RCode.servFail)
        #expect(await failing.answer(try question("bad.example.com")).rcode == RCode.servFail)
        #expect(upstream.queries.count == 1)

        let good = try FakeUpstream { query, _ in query.questions[0].type == RRType.a ? reply(query) : reply(query, rcode: RCode.nxDomain) }
        let directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let managed = try resolver(good, directory: directory)
        #expect(try await managed.refresh("Example.com.").contains(tr("1 条", "1 cache entry")))
        #expect(try await managed.show("example.com").contains("10.0.0.0"))
        #expect(try await managed.flush("example.com").contains(tr("1 条", "1 cache entry")))
        #expect(try await managed.show("example.com").contains(tr("未缓存", "not cached")))
    }
    @Test func staleAnswerIsServedThenRefreshed() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query, ttl: 1) }
        let resolver = try resolver(upstream) { $0.optimistic = true; $0.minimumTTL = 1 }
        _ = await resolver.answer(try question("example.com"))
        try await Task.sleep(for: .seconds(1.2))
        #expect(await resolver.answer(try question("example.com")).answers[0].ttl == 10)
        try await Task.sleep(for: .seconds(0.3))
        #expect(upstream.queries.count == 2)
        #expect(await resolver.usage().total.staleHits == 1)
    }
    @Test func staleTTLNeverOutlivesRetention() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query, ttl: 1) }
        let resolver = try resolver(upstream) { $0.optimistic = true; $0.minimumTTL = 1; $0.optimisticMaxAge = 2; $0.optimisticAnswerTTL = 60 }
        _ = await resolver.answer(try question("example.com"))
        try await Task.sleep(for: .seconds(1.2))
        #expect((1...2).contains(await resolver.answer(try question("example.com")).answers[0].ttl))
    }
    @Test func clearingDiscardsQueriesAlreadyInFlight() async throws {
        for clearsAll in [false, true] {
            // 由测试决定何时回答，不依赖时间。
            let gates = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)], asked = OSAllocatedUnfairLock(initialState: 0)
            defer { gates.forEach { $0.signal() } }
            let upstream = try FakeUpstream { query, _ in
                let index = asked.withLock { count in defer { count += 1 }; return count }
                if index < 2 { gates[index].wait() }
                return reply(query)
            }
            let resolver = try resolver(upstream), query = try question("Example.org")
            async let old = resolver.answer(query)
            for _ in 0..<400 where asked.withLock({ $0 }) < 1 { try await Task.sleep(for: .milliseconds(2)) }
            _ = clearsAll ? try await resolver.flushAll() : try await resolver.flush("example.org")
            // 清除后的查询不能并入旧请求。
            async let new = resolver.answer(query)
            for _ in 0..<400 where asked.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(2)) }
            gates[0].signal()
            #expect(await old.answers.count == 1)
            #expect(await resolver.usage().fresh == 0)
            gates[1].signal()
            #expect(await new.answers.count == 1)
            #expect(await resolver.usage().fresh == 1)
            #expect(upstream.queries.count == 2)
        }
    }
    @Test func clearedEntriesStayClearedOnDisk() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try resolver(upstream, directory: directory)
        for name in ["a.example.com", "b.example.com"] { _ = await first.answer(try question(name)) }
        async let saving: Void = first.save()
        _ = try await first.flush("a.example.com")
        try await saving
        #expect(try await resolver(upstream, directory: directory).usage().fresh == 1)
    }
    @Test func specialRequestsBypassCacheAndKeepOptions() async throws {
        let upstream = try FakeUpstream { query, _ in var answer = reply(query); answer.edns = query.edns; return answer }
        let resolver = try resolver(upstream)
        var query = try question("example.com")
        query.edns = EDNS()
        query.edns?.options = [.init(code: 8, data: [0, 1, 24, 0, 1, 2, 3])]
        for _ in 0..<2 { #expect(await resolver.answer(query).edns?.options == query.edns?.options) }
        #expect(upstream.queries.count == 2)
    }
}

@Suite struct RoutingTests {
    @Test func fastestSuccessWinsOverFastErrorAndSlowServer() async throws {
        let broken = try FakeUpstream { query, _ in reply(query, rcode: RCode.servFail) }
        let quick = try FakeUpstream(delay: 0.05) { query, _ in reply(query, ttl: 111) }
        let silent = try FakeUpstream { _, _ in nil }
        let pool = try UpstreamPool([broken, silent, quick].map { try Upstream("udp://127.0.0.1:\($0.port)", timeout: 3) })
        let started = Date()
        #expect(try await pool.query(question("example.com")).answers[0].ttl == 111)
        #expect(Date().timeIntervalSince(started) < 1)
    }
    @Test func truncatedUDPFallsBackToTCP() async throws {
        let upstream = try FakeUpstream { query, tcp in tcp ? reply(query, count: 200) : { var short = reply(query, count: 0); short.truncated = true; return short }() }
        #expect(try await upstream.pool.query(question("big.example.com")).answers.count == 200)
    }
    @Test func campusDomainsNeverReachPublicUpstreams() throws {
        var config = Config()
        config.profiles = [WifiProfile(name: "campus", ssid: "eduroam", searchDomain: "campus.example", domains: ["campus.example"])]
        var network = NetworkContext()
        network.searchDomains = ["Campus.example."]
        network.dnsServers = [IPAddress("192.0.2.75")!, IPAddress("127.0.0.1")!]
        var router = try Router(config: config, network: network)
        #expect(router.group == config.profiles[0].cacheGroup)
        #expect(try router.select(DNSName("WWW.campus.example")).upstreams.map(\.endpoint) == ["udp://192.0.2.75"])
        #expect(try router.select(DNSName("example.com")).upstreams.count == 2)
        network.dnsServers = []
        router = try Router(config: config, network: network)
        #expect(throws: DNSError.self) { try router.select(DNSName("campus.example")) }
        // 其他学校的 eduroam 不匹配。
        network.ssid = "eduroam"; network.searchDomains = ["other.edu"]
        #expect(try Router(config: config, network: network).group == "default")
    }
    @Test func upstreamHostnameIsResolvedByNetworkDNS() throws {
        var config = Config(), network = NetworkContext()
        config.upstreams = ["https://cloudflare-dns.com/dns-query"]
        network.dnsServers = [IPAddress("192.168.1.1")!]
        #expect(try Router(config: config, network: network).select(DNSName("cloudflare-dns.com")).upstreams[0].endpoint == "udp://192.168.1.1")
    }
    @Test func internalRulesBeatPublicBootstrap() throws {
        var config = Config(), network = NetworkContext()
        config.upstreams = ["https://dns.campus.example/dns-query"]
        config.profiles = [WifiProfile(name: "campus", ssid: "Campus", domains: ["campus.example"])]
        network.ssid = "Campus"
        #expect(throws: DNSError.self) { try Router(config: config, network: network).select(DNSName("dns.campus.example")) }
        network.dnsServers = [IPAddress("10.0.0.53")!]
        #expect(try Router(config: config, network: network).select(DNSName("dns.campus.example")).upstreams[0].endpoint == "udp://10.0.0.53")
    }
    @Test func originalDNSIsUsedWhileTakenOver() {
        let dhcp = [IPAddress("10.0.0.1")!]
        #expect(NetworkReader.servers(manual: ["127.0.0.1"], original: ["9.9.9.9"], active: ["127.0.0.1"], dhcp: dhcp).map(\.description) == ["9.9.9.9"])
        #expect(NetworkReader.servers(manual: ["127.0.0.1"], original: [], active: ["127.0.0.1"], dhcp: dhcp) == dhcp)
        #expect(NetworkReader.servers(manual: [], original: nil, active: ["10.0.0.2"], dhcp: dhcp).map(\.description) == ["10.0.0.2"])
    }
}

@Suite struct LanguageTests {
    @Test func followsSystemUnlessChosen() {
        #expect(Language.system.resolved(preferred: ["zh-Hans-CN", "en-GB"]) == .chinese)
        #expect(Language.system.resolved(preferred: ["en-GB", "zh-Hans-CN"]) == .english)
        #expect(Language.system.resolved(preferred: ["fr-FR"]) == .english)
        #expect(Language.english.resolved(preferred: ["zh-Hans-CN"]) == .english)
        #expect(Language.chinese.resolved(preferred: ["en-GB"]) == .chinese)
        #expect(plural(1, "entry", "entries") == "1 entry" && plural(0, "entry", "entries") == "0 entries")
    }
}

@Suite struct ConfigTests {
    @Test func olderSettingsFilesKeepValuesAndGainDefaults() throws {
        let config = try Config.decode(Data(#"{"minimumTTL": 21600, "localPort": 1053, "manageDNS": true}"#.utf8))
        #expect(config.minimumTTL == 21600 && config.manageDNS && !config.localPortEnabled)
        #expect(config.upstreams == Config().upstreams)
        var next = config
        next.localPortEnabled = true
        next.fixedProfile = nil
        #expect(try Config.decode(JSONEncoder().encode(next)) == next)
    }
}

@Suite struct PrefetchTests {
    let hour = 3600.0
    @Test func historyCountsHoursNotQueriesAndForgets() throws {
        var history = UsageHistory(), now = Date()
        let busy = CacheKey(try question("busy.example.com")), daily = CacheKey(try question("daily.example.com"))
        for _ in 0..<100 { _ = history.record(busy, now: now) }
        #expect(history.frequent(now: now).isEmpty)
        for _ in 0..<2 { now += hour; _ = history.record(busy, now: now) }
        #expect(history.frequent(now: now).map(\.key) == [busy])
        for day in 1...5 { _ = history.record(daily, now: now + Double(day) * 24 * hour) }
        #expect(history.frequent(now: now + 5 * 24 * hour).map(\.key) == [daily])
        #expect(history.remembered(now: now + 60 * 24 * hour).isEmpty)
        for index in 0..<3000 { _ = history.record(CacheKey(try question("h\(index).example.com")), now: now) }
        #expect(history.items.count <= UsageHistory.capacity)
    }
    /// 在三个不同的小时各查询一次 frequent.example.com，其他域名只查一次。
    func used(_ resolver: Resolver) async throws {
        _ = await resolver.answer(try question("rare.example.com"))
        for step in 0..<3 {
            _ = await resolver.answer(try question("frequent.example.com"))
            await resolver.recordUses(now: Date().addingTimeInterval(Double(step - 3) * hour))
        }
    }
    @Test func onlyFrequentDomainsAreRefreshedNearExpiry() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }
        let resolver = try resolver(upstream)
        try await used(resolver)
        #expect(await resolver.usage().frequentDomains == 1)
        await resolver.prefetch()
        #expect(upstream.queries.count == 2)
        await resolver.prefetch(now: Date().addingTimeInterval(hour - 60))
        #expect(upstream.queries.map { $0.questions[0].name.description }.filter { $0 == "frequent.example.com" }.count == 2)
        #expect(upstream.queries.count == 3)
        #expect(await resolver.usage().prefetched == 1)
        // 后台刷新本身不算使用。
        for step in 1...3 { await resolver.recordUses(now: Date().addingTimeInterval(Double(step) * hour)) }
        await resolver.prefetch(now: Date().addingTimeInterval(20 * 24 * hour))
        #expect(upstream.queries.count == 3)
    }
    @Test func shortLivedAnswersAndFailuresBackOff() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query, ttl: 30) }
        let short = try resolver(upstream) { $0.minimumTTL = 1 }
        try await used(short)
        let before = upstream.queries.count
        for _ in 0..<5 { await short.prefetch(now: Date().addingTimeInterval(20)) }
        #expect(upstream.queries.count == before + 1)
    }
    @Test func historySurvivesRestartAndIsDeletedOnRequest() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try resolver(upstream, directory: directory), file = SnapshotStore(directory: directory).historyURL("shared")
        try await used(first)
        try await first.save()
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)
        let second = try resolver(upstream, directory: directory)
        #expect(await second.usage().frequentDomains == 1)
        _ = try await second.flush("frequent.example.com")
        #expect(await second.usage().frequentDomains == 0)
        _ = try await second.flushAll()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // 关闭功能同样删除。
        try await used(second)
        try await second.save()
        #expect(FileManager.default.fileExists(atPath: file.path))
        var off = Config()
        off.prefetch = false
        await second.update(config: off, router: Router(pool: try upstream.pool))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try await used(second)
        #expect(await second.usage().frequentDomains == 0)
    }
    @Test func switchingNetworksRefreshesSlowlyAndStopsWhenSwitchedAgain() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        // 两个没有单独配置的网络共用历史，但缓存不通用。
        var config = Config(), first = NetworkContext(), second = NetworkContext()
        config.upstreams = ["udp://127.0.0.1:\(upstream.port)"]
        first.ssid = "First"; second.ssid = "Second"
        let resolver = Resolver(config: config, router: try Router(config: config, network: first), store: SnapshotStore(directory: directory))
        for step in 0..<3 {
            for index in 0..<12 { _ = await resolver.answer(try question("h\(index).example.com")) }
            await resolver.recordUses(now: Date().addingTimeInterval(Double(step - 3) * hour))
        }
        #expect(upstream.queries.count == 12)
        await resolver.update(config: config, router: try Router(config: config, network: second))
        #expect(await resolver.usage().fresh == 0)
        let running = Task { await resolver.prefetch(pause: .seconds(0.3)) }
        try await Task.sleep(for: .seconds(0.15))
        #expect(upstream.queries.count == 16)
        // 刷新途中又换网络：剩下的不再发送，也不会写入新网络的缓存。
        first.ssid = "Third"
        await resolver.update(config: config, router: try Router(config: config, network: first))
        await running.value
        #expect(upstream.queries.count == 16)
        #expect(await resolver.usage().fresh == 0)
        await resolver.prefetch(pause: .zero)
        #expect(upstream.queries.count == 28)
        #expect(await resolver.usage().fresh == 12)
    }
    @Test func publicHistoryIsSharedByAllNetworks() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, directory = temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = Config(), home = NetworkContext(), cafe = NetworkContext()
        config.upstreams = ["udp://127.0.0.1:\(upstream.port)"]
        home.ssid = "Home"; cafe.ssid = "Cafe"
        config.profiles = [WifiProfile(name: "home", ssid: "Home"), WifiProfile(name: "cafe", ssid: "Cafe")]
        let resolver = Resolver(config: config, router: try Router(config: config, network: home), store: SnapshotStore(directory: directory))
        try await used(resolver)
        await resolver.update(config: config, router: try Router(config: config, network: cafe))
        #expect(await resolver.usage().frequentDomains == 1)
        await resolver.update(config: config, router: try Router(config: config, network: home))
        #expect(await resolver.usage().frequentDomains == 1)
    }
}

@Suite struct RetrierTests {
    @Test func keepsTryingUntilRestoredAndCanRestart() async throws {
        let queue = DispatchQueue(label: "test"), count = OSAllocatedUnfairLock(initialState: 0)
        let retrier = Retrier(queue: queue, first: 0.01, longest: 0.02) { count.withLock { $0 += 1; return $0 % 3 == 0 } }
        queue.sync { retrier.start(); retrier.start() }
        try await Task.sleep(for: .seconds(0.4))
        #expect(count.withLock { $0 } == 3)
        queue.sync { retrier.start() }
        try await Task.sleep(for: .seconds(0.4))
        #expect(count.withLock { $0 } == 6)
    }
}

@Suite struct ServerTests {
    @Test func upstreamReleasesListeners() async throws {
        weak var reference: FakeUpstream?
        do {
            let upstream = try FakeUpstream { q, _ in reply(q) }
            reference = upstream
            _ = try await upstream.pool.query(question("lifetime.example"))
        }
        for _ in 0..<50 where reference != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reference == nil)
    }

    @Test func manyUDPClientsGetTheirOwnAnswersAndStopIsSafe() async throws {
        let upstream = try FakeUpstream(delay: 0.01) { query, _ in reply(query) }
        let server = try localServer(try resolver(upstream))
        server.start()
        // 命中和未命中混在一起；用普通套接字，避免大量系统网络连接拖慢同时运行的计时测试。
        let port = server.port
        let good = await withTaskGroup(of: Int.self) { group in
            for client in 0..<8 {
                group.addTask {
                    await withCheckedContinuation { done in
                        Thread.detachNewThread { done.resume(returning: askRepeatedly(port, client: client, count: 25)) }
                    }
                }
            }
            return await group.reduce(0, +)
        }
        #expect(good == 200)
        // 还有查询在等上游时停止，不能崩溃或再使用已关闭的端口。
        let late = Task { try? await Upstream("udp://127.0.0.1:\(server.port)", timeout: 1).query(question("late.example.com")) }
        try await Task.sleep(for: .seconds(0.005))
        server.stop()
        _ = await late.value
        #expect(!DNSServer.isListening(port: server.port))
    }
    @Test func stoppingTwiceDoesNotCloseReusedDescriptors() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }
        for starts in [true, false] {
            let server = try localServer(try resolver(upstream))
            if starts { server.start() }
            server.stop()
            try await Task.sleep(for: .seconds(0.1))
            // 占满空闲编号，其中必然包括刚释放的两个。
            let reused = (0..<64).map { _ in open("/dev/null", O_RDONLY) }
            server.stop()
            try await Task.sleep(for: .seconds(0.1))
            #expect(reused.allSatisfy { fcntl($0, F_GETFD) != -1 })
            reused.forEach { close($0) }
        }
    }

    @Test func udpTruncatesAndTCPReturnsEverything() async throws {
        let upstream = try FakeUpstream { query, tcp in tcp ? reply(query, count: 200) : { var short = reply(query, count: 0); short.truncated = true; return short }() }
        let server = try localServer(try resolver(upstream))
        server.start()
        defer { server.stop() }
        let query = try question("big.example.com")
        let short = try await Upstream("tcp://127.0.0.1:\(server.port)", timeout: 3).query(query)
        #expect(short.answers.count == 200)
        // UDP 客户端收到 TC 后自动改用 TCP。
        #expect(try await Upstream("udp://127.0.0.1:\(server.port)", timeout: 3).query(query).answers.count == 200)
        let packet = query.encoded()
        let direct = await DNSServer.reply(try resolver(upstream), packet, udp: true)
        #expect(try Message(direct ?? []).truncated && (direct?.count ?? 0) <= 512)
    }
    @Test func stoppedServerReleasesPort() async throws {
        let upstream = try FakeUpstream { query, _ in reply(query) }, resolver = try resolver(upstream)
        // 释放后的端口可能马上被别的程序随机用到，换端口再试；真的没有释放时每次都会失败。
        for attempt in 1...5 {
            let first = try localServer(resolver)
            first.start()
            #expect(DNSServer.isListening(port: first.port))
            #expect(throws: DNSError.self) { try DNSServer(port: first.port, resolver: resolver) }
            first.stop()
            try await Task.sleep(for: .milliseconds(100))
            do {
                try DNSServer(port: first.port, resolver: resolver).stop()
                return
            } catch { if attempt == 5 { throw error } }
        }
    }
}

final class FakeDNS: DNSBackend {
    func serviceID(of name: String) -> String { name }
    var servers: [String], ignoresNextWrite = false
    init(_ servers: [String]) { self.servers = servers }
    func read(_ service: String) throws -> [String]? { servers }
    func write(_ service: String, _ value: [String], expecting: [String]) throws -> Bool {
        guard servers == expecting else { return false }
        if ignoresNextWrite { ignoresNextWrite = false } else { servers = value }
        return true
    }
}

@Suite struct TakeoverTests {
    @Test(arguments: [[], ["192.0.2.75", "192.0.2.76"]]) func restoresOriginalSettingsEvenAfterCrash(original: [String]) throws {
        let directory = temporary(), backup = directory.appendingPathComponent("backup.json"), dns = FakeDNS(original)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Takeover(backup: backup, backend: dns).activate("Wi-Fi")
        #expect(dns.servers == ["127.0.0.1"])
        // 新实例代表辅助程序崩溃后重启。
        try Takeover(backup: backup, backend: dns).restore()
        #expect(dns.servers == original && !FileManager.default.fileExists(atPath: backup.path))
    }
    @Test func keepsExternalChangesAndRollsBackFailures() throws {
        let directory = temporary(), backup = directory.appendingPathComponent("backup.json"), dns = FakeDNS(["9.9.9.9"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let takeover = Takeover(backup: backup, backend: dns)
        try takeover.activate("Wi-Fi")
        dns.servers = ["10.0.0.53"]
        try takeover.restore()
        #expect(dns.servers == ["10.0.0.53"])
        dns.ignoresNextWrite = true
        #expect(throws: TakeoverError.self) { try takeover.activate("Wi-Fi") }
        #expect(dns.servers == ["10.0.0.53"] && !FileManager.default.fileExists(atPath: backup.path))
        dns.servers = ["127.0.0.1"]
        #expect(throws: TakeoverError.self) { try takeover.activate("Wi-Fi") }
    }
}

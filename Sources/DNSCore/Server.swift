import Foundation
import Localization

private func systemError(_ what: String) -> DNSError { DNSError("\(what)：\(String(cString: strerror(errno)))") }

/// 只监听 127.0.0.1 的 UDP/TCP 入口；端口可以自己打开，也可以由管理员辅助程序传入。
public final class DNSServer: @unchecked Sendable {
    private let resolver: Resolver
    private let udp: Int32, tcp: Int32
    private let queue = DispatchQueue(label: "dnsbar.server", qos: .userInitiated)
    private let lock = NSLock()
    private var udpSource: DispatchSourceRead?, tcpSource: DispatchSourceRead?
    /// 等待上游的 UDP 查询数，只在 queue 上访问。
    private var waiting = 0
    private var clients: Set<Int32> = []
    private var buffer = [UInt8](repeating: 0, count: 65_535)
    private var stopped = false
    public let port: UInt16

    /// 接管两个描述符的所有权。
    public init(udp: Int32, tcp: Int32, resolver: Resolver) throws {
        func checkedPort(_ descriptor: Int32, _ type: Int32) throws -> UInt16 {
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) }
            }
            func option(_ key: Int32) -> Int32? {
                var value: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                return getsockopt(descriptor, SOL_SOCKET, key, &value, &length) == 0 ? value : nil
            }
            let flags = fcntl(descriptor, F_GETFL)
            guard result == 0, address.sin_family == AF_INET, address.sin_port != 0,
                  address.sin_addr.s_addr == inet_addr("127.0.0.1"), option(SO_TYPE) == type,
                  type != SOCK_STREAM || listen(descriptor, 64) == 0,
                  flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw DNSError(tr("监听端口无效", "Invalid listening port"))
            }
            return UInt16(bigEndian: address.sin_port)
        }
        do {
            let port = try checkedPort(udp, SOCK_DGRAM)
            guard try checkedPort(tcp, SOCK_STREAM) == port else {
                throw DNSError(tr("UDP 与 TCP 端口不一致", "UDP and TCP ports don't match"))
            }
            self.port = port
        } catch {
            close(udp)
            if tcp != udp { close(tcp) }
            throw error
        }
        self.udp = udp; self.tcp = tcp; self.resolver = resolver
    }

    // 最后一个引用可能由监听队列释放，不能在这里同步派发回同一队列。
    deinit {
        if !stopped { closeListeners() }
    }

    private func closeListeners() {
        if let udpSource, let tcpSource { udpSource.cancel(); tcpSource.cancel() }
        else { close(udp); close(tcp) }
        udpSource = nil; tcpSource = nil
    }

    /// port 为 0 时由系统分配，供测试使用。
    public convenience init(port: UInt16, resolver: Resolver) throws {
        let tcp = try Self.open(SOCK_STREAM, port)
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(tcp, $0, &size) }
        }
        let udp: Int32
        do { udp = try Self.open(SOCK_DGRAM, UInt16(bigEndian: address.sin_port)) } catch { close(tcp); throw error }
        try self.init(udp: udp, tcp: tcp, resolver: resolver)
    }

    private static func open(_ type: Int32, _ port: UInt16) throws -> Int32 {
        let descriptor = socket(AF_INET, type, 0)
        guard descriptor >= 0 else { throw systemError(tr("无法创建端口", "Can't create the socket")) }
        var address = sockaddr_in(), yes: Int32 = 1
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        if type == SOCK_STREAM { setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, 4) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, type == SOCK_DGRAM || listen(descriptor, 64) == 0 else {
            let error = systemError(tr("无法监听 127.0.0.1:\(port)", "Can't listen on 127.0.0.1:\(port)"))
            close(descriptor)
            throw error
        }
        return descriptor
    }

    /// App 默认最多同时打开 256 个描述符，网络不通时等待中的查询可能更多。启动时调用一次。
    public static func raiseDescriptorLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4096 else { return }
        limit.rlim_cur = min(4096, limit.rlim_max)
        _ = setrlimit(RLIMIT_NOFILE, &limit)
    }

    /// 本机该端口是否已有 TCP 服务。
    public static func isListening(port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    public func start() {
        queue.sync {
            guard !stopped, udpSource == nil else { return }
            startListeners()
        }
    }

    private func startListeners() {
        let udpSource = DispatchSource.makeReadSource(fileDescriptor: udp, queue: queue)
        let tcpSource = DispatchSource.makeReadSource(fileDescriptor: tcp, queue: queue)
        udpSource.setEventHandler { [weak self] in self?.receiveDatagrams() }
        tcpSource.setEventHandler { [weak self] in self?.acceptClients() }
        let udp = udp, tcp = tcp
        udpSource.setCancelHandler { close(udp) }
        tcpSource.setCancelHandler { close(tcp) }
        self.udpSource = udpSource; self.tcpSource = tcpSource
        udpSource.resume(); tcpSource.resume()
    }

    public func stop() {
        queue.sync {
            // 只关闭一次；描述符编号可能已被系统分配给别的连接。
            let first = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                stopped = true
                // 唤醒阻塞在读取上的连接线程，由线程自己关闭描述符。
                for client in clients { shutdown(client, SHUT_RDWR) }
                return true
            }
            guard first else { return }
            closeListeners()
        }
    }

    /// 命中缓存的查询就在这里查完并发回。查询只要几微秒，交给别的线程反而更慢。
    private func receiveDatagrams() {
        // 每次只处理一批，让 TCP 连接和等到上游回答的查询也有机会执行；还有剩余时系统会再次通知。
        for _ in 0..<64 {
            var peer = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &size) }
            }
            guard count >= 0 else { return }
            let started = DispatchTime.now(), query: Message
            switch Self.parse(Array(buffer[..<count])) {
            case .ignored: continue
            case .invalid(let reply):
                respond(reply, to: peer, since: started)
                continue
            case .query(let value): query = value
            }
            if let answer = resolver.cachedAnswer(query) {
                respond(Self.encode(answer, for: query, limit: resolver.clientTTL, udp: true), to: peer, since: started)
                continue
            }
            // 过载时丢弃，客户端会自行重试。
            guard waiting < 1024 else { continue }
            waiting += 1
            Task { [peer] in
                let reply = Self.encode(await resolver.answer(query), for: query, limit: resolver.clientTTL, udp: true)
                queue.async { [self] in
                    waiting -= 1
                    respond(reply, to: peer, since: started)
                }
            }
        }
    }

    /// 只在 queue 上调用；停止后不再使用描述符。
    private func respond(_ reply: [UInt8], to peer: sockaddr_in, since started: DispatchTime) {
        guard udpSource != nil else { return }
        var peer = peer
        let sent = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, reply, reply.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if sent == reply.count { resolver.recordLatency(Self.seconds(since: started)) }
    }

    private static func seconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    private func acceptClients() {
        for _ in 0..<64 {
            let client = accept(tcp, nil, nil)
            guard client >= 0 else { return }
            guard lock.withLock({ !stopped && clients.count < 64 && clients.insert(client).inserted }) else { close(client); continue }
            var yes: Int32 = 1, limit = timeval(tv_sec: 30, tv_usec: 0)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            // 对方已经断开时会设置失败。不能继续使用：向它写入会收到 SIGPIPE，整个程序随之结束。
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0 else {
                lock.withLock { _ = clients.remove(client); close(client) }
                continue
            }
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            let thread = Thread { [self] in
                serve(client)
                lock.withLock { _ = clients.remove(client); close(client) }
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }

    private func serve(_ client: Int32) {
        func read(_ count: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count), done = 0
            while done < count {
                let size = bytes.withUnsafeMutableBytes { recv(client, $0.baseAddress! + done, count - done, 0) }
                if size <= 0 { return nil }
                done += size
            }
            return bytes
        }
        while let head = read(2), let packet = read(Int(head[0]) << 8 | Int(head[1])) {
            let started = DispatchTime.now(), done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var reply: [UInt8]?
            // 这是专用线程，等待不会占用 Swift 并发线程池。
            Task { reply = await Self.reply(resolver, packet, udp: false); done.signal() }
            done.wait()
            guard let reply, reply.count <= 65_535 else { return }
            let bytes = [UInt8(reply.count >> 8), UInt8(reply.count & 0xFF)] + reply
            var sent = 0
            while sent < bytes.count {
                let size = bytes.withUnsafeBytes { send(client, $0.baseAddress! + sent, bytes.count - sent, 0) }
                if size <= 0 { return }
                sent += size
            }
            resolver.recordLatency(Self.seconds(since: started))
        }
    }

    private enum Parsed { case query(Message), invalid(reply: [UInt8]), ignored }
    private static func parse(_ packet: [UInt8]) -> Parsed {
        guard packet.count >= 12, packet[2] & 0x80 == 0 else { return .ignored }
        if let query = try? Message(packet) { return .query(query) }
        var error = Message()
        error.id = UInt16(packet[0]) << 8 | UInt16(packet[1])
        error.flags = 0x8080 | RCode.formErr
        return .invalid(reply: error.encoded())
    }
    private static func encode(_ response: Message, for query: Message, limit clientTTL: UInt32, udp: Bool) -> [UInt8] {
        var response = response
        response.mapTTL { min($0, clientTTL) }
        let bytes = response.encoded()
        let limit = udp ? query.edns.map { min(max(Int($0.udpSize), 512), 1232) } ?? 512 : 65_535
        return bytes.count > limit ? response.truncated(to: limit) : bytes
    }

    static func reply(_ resolver: Resolver, _ packet: [UInt8], udp: Bool) async -> [UInt8]? {
        switch parse(packet) {
        case .ignored: nil
        case .invalid(let reply): reply
        case .query(let query): encode(await resolver.answer(query), for: query, limit: resolver.clientTTL, udp: udp)
        }
    }
}

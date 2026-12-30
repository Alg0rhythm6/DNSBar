import Foundation
import Localization
import Network

/// 在时限内完成，否则取消子任务并抛出超时。
func withTimeout<T: Sendable>(_ seconds: Double, _ message: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            throw DNSError(message)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// 这台 Mac 现在没有可用的网络，查询没有发出去。
struct NetworkUnavailable: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func matches(_ error: Error) -> Bool {
        if error is NetworkUnavailable { return true }
        return [.notConnectedToInternet, .dataNotAllowed].contains((error as? URLError)?.code)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class Upstream: Sendable {
    enum Transport: Sendable {
        case https(URL)
        case udp(NWEndpoint.Host, NWEndpoint.Port)
        case tcp(NWEndpoint.Host, NWEndpoint.Port)
    }

    public let endpoint: String
    /// 使用主机名的 DoH 上游；这个名称必须交给网络原有 DNS 解析，避免查询回到自己。
    let bootstrapName: DNSName?
    /// 指向本机 127.0.0.1 时的端口，用来发现上游指回自己的设置。
    let loopbackPort: Int?
    private let transport: Transport
    private let timeout: Double

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.httpAdditionalHeaders = ["User-Agent": "DNSBar"]
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    public init(_ endpoint: String, timeout: Double) throws {
        guard timeout.isFinite, timeout > 0, timeout < Double(UInt64.max) / 1e9 else {
            throw DNSError(tr("上游超时无效", "Invalid upstream timeout"))
        }
        self.endpoint = endpoint
        self.timeout = timeout
        if endpoint.hasPrefix("https://") {
            guard var parts = URLComponents(string: endpoint), let host = parts.host, !host.isEmpty,
                  (1...65535).contains(parts.port ?? 443), parts.user == nil, parts.password == nil, parts.fragment == nil else { throw DNSError(tr("DoH 地址无效：\(endpoint)", "Invalid DoH address: \(endpoint)")) }
            // Google 的证书包含 8.8.8.8，直接连接 IP 可省去解析这个域名。
            if host == "dns.google" { parts.host = "8.8.8.8" }
            guard let url = parts.url else { throw DNSError(tr("DoH 地址无效：\(endpoint)", "Invalid DoH address: \(endpoint)")) }
            let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            bootstrapName = IPAddress(address) == nil && host != "dns.google" ? try DNSName(host).lowercased : nil
            transport = .https(url)
            loopbackPort = nil
        } else if endpoint.hasPrefix("udp://") || endpoint.hasPrefix("tcp://") {
            let (host, port) = try Self.address(String(endpoint.dropFirst(6)))
            bootstrapName = nil
            loopbackPort = Self.reachesLoopback(host) ? Int(port.rawValue) : nil
            transport = endpoint.hasPrefix("udp") ? .udp(host, port) : .tcp(host, port)
        } else {
            throw DNSError(tr("上游必须以 https://、udp:// 或 tcp:// 开头", "Upstreams must start with https://, udp:// or tcp://"))
        }
    }

    /// 本程序只监听 127.0.0.1；0.0.0.0 和映射到 IPv6 的写法也会连到那里。
    private static func reachesLoopback(_ host: NWEndpoint.Host) -> Bool {
        let bytes: [UInt8]
        switch host {
        case .ipv4(let address): bytes = Array(address.rawValue)
        case .ipv6(let address):
            guard let mapped = address.asIPv4 else { return false }
            bytes = Array(mapped.rawValue)
        default: return false
        }
        return bytes == [127, 0, 0, 1] || bytes == [0, 0, 0, 0]
    }

    private static func address(_ text: String) throws -> (NWEndpoint.Host, NWEndpoint.Port) {
        var host = text, port = "53"
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if rest.hasPrefix(":") { port = String(rest.dropFirst()) } else if !rest.isEmpty { port = "" }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = String(text[..<colon]); port = String(text[text.index(after: colon)...])
        }
        guard IPAddress(host) != nil, port.allSatisfy({ $0.isASCII && $0.isNumber }), let number = UInt16(port), number > 0, let value = NWEndpoint.Port(rawValue: number) else {
            throw DNSError(tr("UDP/TCP 上游需要 IP 地址及可选端口：\(text)", "UDP/TCP upstreams need an IP address and an optional port: \(text)"))
        }
        return (NWEndpoint.Host(host), value)
    }

    public func query(_ request: Message) async throws -> Message {
        try await withTimeout(timeout, tr("上游查询超时：\(endpoint)", "Upstream query timed out: \(endpoint)")) { try await self.exchange(request) }
    }

    private func exchange(_ request: Message) async throws -> Message {
        var query = request
        let response: Message
        switch transport {
        case .https(let url):
            query.id = 0
            response = try await Self.https(url, query)
        case .udp(let host, let port):
            query.id = .random(in: 1...UInt16.max)
            let sent = query
            let reply = try await Datagram.exchange(host, port, sent.encoded()) { bytes in
                // 忽略伪造或迟到的数据报，继续等待匹配的响应。
                (try? Message(bytes)).flatMap { Self.matches(sent, $0) ? $0 : nil }
            }
            response = reply.truncated ? try await Self.stream(host, port, query) : reply
        case .tcp(let host, let port):
            query.id = .random(in: 1...UInt16.max)
            response = try await Self.stream(host, port, query)
        }
        guard Self.matches(query, response) else { throw DNSError(tr("上游响应与查询不匹配", "The upstream response doesn't match the query")) }
        guard !response.truncated else { throw DNSError(tr("上游返回了截断响应", "The upstream returned a truncated response")) }
        return response
    }

    private static func matches(_ query: Message, _ response: Message) -> Bool {
        response.isResponse && response.id == query.id && response.opcode == query.opcode
            && (response.truncated || response.hasValidAddresses)
            && response.questions.map(\.lowercased) == query.questions.map(\.lowercased)
    }

    private static func https(_ url: URL, _ query: Message) async throws -> Message {
        let type = "application/dns-message"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(query.encoded())
        request.setValue(type, forHTTPHeaderField: "Accept")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        let (bytes, reply) = try await session.bytes(for: request)
        // 状态、类型或长度检查提前退出时，立即停止下载。
        defer { bytes.task.cancel() }
        guard let reply = reply as? HTTPURLResponse, (200..<300).contains(reply.statusCode) else {
            throw DNSError(tr("DoH HTTP 状态 \((reply as? HTTPURLResponse)?.statusCode ?? 0)", "DoH HTTP status \((reply as? HTTPURLResponse)?.statusCode ?? 0)"))
        }
        guard reply.mimeType?.lowercased() == type else { throw DNSError(tr("DoH 响应类型不是 \(type)", "The DoH response type is not \(type)")) }
        let data = try await readBody(bytes, expectedLength: reply.expectedContentLength)
        var message = try Message(data)
        if let age = reply.value(forHTTPHeaderField: "Age").flatMap(UInt32.init) {
            message.mapTTL { $0 > age ? $0 - age : 0 }
        }
        return message
    }

    /// 分块传输可能没有 Content-Length，解压后的大小也可能与声明值不同。
    static func readBody<S: AsyncSequence>(_ bytes: S, expectedLength: Int64) async throws -> [UInt8] where S.Element == UInt8 {
        let limit = Int(UInt16.max)
        let tooLarge = DNSError(tr("DoH 响应过大", "The DoH response is too large"))
        guard expectedLength <= limit else { throw tooLarge }
        var data: [UInt8] = []
        data.reserveCapacity(expectedLength > 0 ? Int(expectedLength) : 512)
        for try await byte in bytes {
            guard data.count < limit else { throw tooLarge }
            data.append(byte)
        }
        return data
    }

    private static func stream(_ host: NWEndpoint.Host, _ port: NWEndpoint.Port, _ query: Message) async throws -> Message {
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let connection = NWConnection(host: host, port: port, using: parameters)
        return try await withTaskCancellationHandler {
            defer { connection.cancel() }
            connection.start(queue: .global(qos: .userInitiated))
            var bytes = query.encoded()
            guard bytes.count <= Int(UInt16.max) else { throw DNSError(tr("TCP 查询过大", "TCP query is too large")) }
            bytes = [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                connection.send(content: Data(bytes), completion: .contentProcessed { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                })
            }
            let head = try await receive(connection, exactly: 2)
            return try Message(try await receive(connection, exactly: Int(head[0]) << 8 | Int(head[1])))
        } onCancel: {
            connection.cancel()
        }
    }

    private static func receive(_ connection: NWConnection, exactly count: Int) async throws -> [UInt8] {
        guard count > 0 else { throw DNSError(tr("上游 TCP 响应为空", "The upstream TCP response is empty")) }
        return try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { done.resume(returning: Array(data)) }
                else { done.resume(throwing: error ?? DNSError(tr("上游 TCP 连接提前关闭", "The upstream TCP connection closed early"))) }
            }
        }
    }
}

public final class UpstreamPool: Sendable {
    public let upstreams: [Upstream]
    public let identity: String

    /// 由网络提供的 DNS 组成；去掉本机地址后没有可用的则返回 nil。
    public static func system(_ servers: [IPAddress], timeout: Double) throws -> UpstreamPool? {
        let usable = servers.filter { !$0.isLocal }
        if usable.isEmpty { return nil }
        return try UpstreamPool(usable.map { try Upstream($0.isV4 ? "udp://\($0)" : "udp://[\($0)]", timeout: timeout) })
    }

    public init(_ upstreams: [Upstream]) throws {
        var unique: [Upstream] = []
        for upstream in upstreams where !unique.contains(where: { $0.endpoint == upstream.endpoint }) { unique.append(upstream) }
        guard !unique.isEmpty else { throw DNSError(tr("至少需要配置一个上游", "At least one upstream is required")) }
        self.upstreams = unique
        // 顺序变化不影响缓存。
        identity = unique.map(\.endpoint).sorted().joined(separator: "\n")
    }

    /// 递归查询优先采用明确的回答。只有其他上游都失败才返回转介；非递归请求仍原样转发。
    public func query(_ request: Message) async throws -> Message {
        try await withThrowingTaskGroup(of: Result<Message, Error>.self) { group in
            for upstream in upstreams {
                group.addTask {
                    do { return .success(try await upstream.query(request)) } catch { return .failure(error) }
                }
            }
            defer { group.cancelAll() }
            var referral: Message?, dnsError: Message?, failures: [String] = [], offline = true
            while let result = try await group.next() {
                switch result {
                case .success(let reply) where request.recursionDesired && reply.isReferral:
                    referral = referral ?? reply
                case .success(let reply) where reply.rcode == RCode.noError || reply.rcode == RCode.nxDomain: return reply
                case .success(let reply):
                    offline = false
                    dnsError = dnsError ?? reply
                case .failure(let error):
                    if !NetworkUnavailable.matches(error) { offline = false }
                    failures.append(error.localizedDescription)
                }
            }
            if let referral { return referral }
            if let dnsError { return dnsError }
            let text = tr("所有上游查询失败：\(failures.joined(separator: "；"))", "All upstream queries failed: \(failures.joined(separator: "; "))")
            if offline { throw NetworkUnavailable(message: text) }
            throw DNSError(text)
        }
    }
}

import Foundation
import Localization
import Network
import os

/// 用一个已连接的 UDP 套接字完成一次查询。每次使用系统随机分配的端口，只收得到目标服务器的回答。
///
/// 不用 NWConnection：它在同时存在几百个时建立得非常慢，而暂停期间所有查询都走 UDP，网络不通时会大量堆积。
final class Datagram: @unchecked Sendable {
    private struct State {
        var waiter: CheckedContinuation<Message, Error>?
        var source: DispatchSourceRead?
        var finished = false
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// accept 返回 nil 表示不是要等的回答（伪造、损坏或迟到），继续等待。
    static func exchange(_ host: NWEndpoint.Host, _ port: NWEndpoint.Port, _ packet: [UInt8], accept: @escaping @Sendable ([UInt8]) -> Message?) async throws -> Message {
        try Task.checkCancellation()
        let exchange = Datagram()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { exchange.start($0, host, port, packet, accept) }
        } onCancel: { exchange.finish(.failure(CancellationError())) }
    }

    private func start(_ waiter: CheckedContinuation<Message, Error>, _ host: NWEndpoint.Host, _ port: NWEndpoint.Port, _ packet: [UInt8], _ accept: @escaping @Sendable ([UInt8]) -> Message?) {
        let descriptor: Int32
        do { descriptor = try Self.open(host, port) } catch { return waiter.resume(throwing: error) }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global(qos: .userInitiated))
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_535)
            while true {
                let count = recv(descriptor, &buffer, buffer.count, 0)
                if count < 0 {
                    // 例如目标端口没有服务时系统会返回“连接被拒绝”。
                    if errno != EAGAIN, errno != EINTR { finish(.failure(Self.failure())) }
                    return
                }
                if let reply = accept(Array(buffer[..<count])) { finish(.success(reply)); return }
            }
        }
        // 检查取消、发送和登记在同一把锁内完成：已取消就不发送；
        // 登记之前没有人能关闭套接字，所以编号一定还属于这次查询。
        let error = state.withLockUnchecked { state -> Error? in
            if state.finished { return CancellationError() }
            guard send(descriptor, packet, packet.count, 0) == packet.count else { return Self.failure() }
            state.waiter = waiter; state.source = source
            return nil
        }
        source.activate()
        if let error {
            source.cancel()
            return waiter.resume(throwing: error)
        }
        resend(descriptor, packet, after: 1)
    }

    /// UDP 可能丢包。没有回答就隔 1、2、4… 秒重发同一个查询，直到收到回答或上游超时。
    private func resend(_ descriptor: Int32, _ packet: [UInt8], after delay: Double) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // 在锁内发送：source 还在就说明套接字没有关闭，编号仍属于这次查询。
            let waiting = state.withLockUnchecked { state -> Bool in
                guard state.source != nil else { return false }
                _ = send(descriptor, packet, packet.count, 0)
                return true
            }
            if waiting { resend(descriptor, packet, after: delay * 2) }
        }
    }

    /// 只有第一次有效，之后不再持有 source，也就解除了两者的互相引用。
    /// 关闭套接字由 source 的取消处理完成，不会关掉已被重新分配的编号。
    private func finish(_ result: Result<Message, Error>) {
        let (waiter, source) = state.withLockUnchecked { state in
            defer { state.finished = true; state.waiter = nil; state.source = nil }
            return (state.waiter, state.source)
        }
        source?.cancel()
        waiter?.resume(with: result)
    }

    private static func failure() -> Error {
        let code = errno, reason = String(cString: strerror(code))
        let text = tr("UDP 查询失败：\(reason)", "The UDP query failed: \(reason)")
        return [ENETDOWN, ENETUNREACH, EHOSTUNREACH].contains(code) ? NetworkUnavailable(message: text) : DNSError(text)
    }

    private static func open(_ host: NWEndpoint.Host, _ port: NWEndpoint.Port) throws -> Int32 {
        var storage = sockaddr_storage()
        let size: Int
        switch host {
        case .ipv4(let address):
            var target = sockaddr_in()
            size = MemoryLayout<sockaddr_in>.size
            target.sin_len = UInt8(size); target.sin_family = sa_family_t(AF_INET); target.sin_port = port.rawValue.bigEndian
            withUnsafeMutableBytes(of: &target.sin_addr) { $0.copyBytes(from: address.rawValue) }
            withUnsafeMutableBytes(of: &storage) { storage in withUnsafeBytes(of: target) { storage.copyMemory(from: $0) } }
        case .ipv6(let address):
            var target = sockaddr_in6()
            size = MemoryLayout<sockaddr_in6>.size
            target.sin6_len = UInt8(size); target.sin6_family = sa_family_t(AF_INET6); target.sin6_port = port.rawValue.bigEndian
            // fe80:: 开头的地址要指明网卡，否则系统不知道从哪里发出。
            target.sin6_scope_id = UInt32(address.interface?.index ?? 0)
            withUnsafeMutableBytes(of: &target.sin6_addr) { $0.copyBytes(from: address.rawValue) }
            withUnsafeMutableBytes(of: &storage) { storage in withUnsafeBytes(of: target) { storage.copyMemory(from: $0) } }
        default: throw DNSError(tr("上游地址无效", "Invalid upstream address"))
        }
        let descriptor = socket(Int32(storage.ss_family), SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw failure() }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let connected = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(size)) } }
        guard connected == 0 else {
            let error = failure()
            close(descriptor)
            throw error
        }
        return descriptor
    }
}

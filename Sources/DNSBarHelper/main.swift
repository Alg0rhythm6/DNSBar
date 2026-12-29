import Darwin
import Foundation
import HelperShared
import Localization
import os

let log = Logger(subsystem: "io.local.dnsbar", category: "helper")

func openPort(_ type: Int32) throws -> FileHandle {
    let descriptor = socket(AF_INET, type, 0)
    guard descriptor >= 0 else { throw TakeoverError(tr("无法创建 53 端口", "Can't create a socket for port 53")) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var address = sockaddr_in(), yes: Int32 = 1
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(53).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    if type == SOCK_STREAM { setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, 4) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, type == SOCK_DGRAM || listen(descriptor, 64) == 0 else {
        throw TakeoverError(errno == EADDRINUSE ? tr("127.0.0.1:53 已被其他程序占用", "127.0.0.1:53 is in use by another program") : tr("无法监听 53 端口：\(String(cString: strerror(errno)))", "Can't listen on port 53: \(String(cString: strerror(errno)))"))
    }
    return handle
}

/// 接管状态。actor 直接以 queue 为执行器，请求因此严格按到达顺序处理；
/// 同一时间只有最近发起接管的连接持有租约。
actor Lease {
    nonisolated let queue = DispatchSerialQueue(label: "dnsbar.helper")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let takeover = Takeover(backup: HelperInfo.backupURL, backend: SystemDNS())
    private var owner: ObjectIdentifier?
    private var connections = 0
    /// App 已经离开但恢复失败时继续重试；App 重新连接后由它接手。
    private lazy var retrier = Retrier(queue: queue) { [unowned self] in assumeIsolated { $0.retry() } }

    /// 按调用顺序在 queue 上执行。
    nonisolated func perform(after seconds: Double = 0, _ body: @escaping @Sendable (isolated Lease) -> Void) {
        let work: @Sendable () -> Void = { self.assumeIsolated { body($0) } }
        if seconds > 0 { queue.asyncAfter(deadline: .now() + seconds, execute: work) } else { queue.async(execute: work) }
    }

    /// 没有连接时退出，不让 root 进程常驻；App 更新后也能自然换成新版本。launchd 会按需再启动。
    nonisolated func exitWhenIdle(after seconds: Double) {
        // 不能带着未恢复的 DNS 退出。
        perform(after: seconds) { if $0.connections == 0, !$0.takeover.isPending { exit(0) } }
    }

    private func retry() -> Bool {
        if connections > 0 { return true }
        guard restoreDNS() == nil else { return false }
        exitWhenIdle(after: 1)
        return true
    }
    @discardableResult func restoreDNS() -> String? {
        do { try takeover.restore(); return nil } catch {
            log.error("恢复 DNS 失败：\(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }
    }
    /// 处理断电或辅助程序崩溃后遗留的接管。
    func recoverLeftover() { if restoreDNS() != nil { retrier.start() } }

    func connected() { connections += 1 }
    func disconnected(_ session: ObjectIdentifier) {
        _ = release(session)
        if owner == session { owner = nil }
        connections -= 1
        if connections == 0, takeover.isPending { retrier.start() }
        exitWhenIdle(after: 1)
    }
    func takeOver(_ service: String, for session: ObjectIdentifier) throws {
        try takeover.activate(service)
        owner = session
    }
    func release(_ session: ObjectIdentifier) -> String? {
        // 没有持有者时也处理上次遗留的接管。
        guard owner == nil || owner == session else { return nil }
        let error = restoreDNS()
        if error == nil { owner = nil }
        return error
    }
}
let lease = Lease()

final class Session: NSObject, HelperProtocol, Sendable {
    func openPorts(language: String, reply: @escaping @Sendable (FileHandle?, FileHandle?, String?) -> Void) {
        lease.perform { _ in
            Language.current = Language(rawValue: language) ?? .english
            do { reply(try openPort(SOCK_DGRAM), try openPort(SOCK_STREAM), nil) } catch { reply(nil, nil, error.localizedDescription) }
        }
    }
    func takeOver(service: String, reply: @escaping @Sendable (String?) -> Void) {
        let id = ObjectIdentifier(self)
        lease.perform { lease in
            do { try lease.takeOver(service, for: id); reply(nil) } catch { reply(error.localizedDescription) }
        }
    }
    func restore(reply: @escaping @Sendable (String?) -> Void) {
        let id = ObjectIdentifier(self)
        lease.perform { reply($0.release(id)) }
    }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let session = Session()
        connection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        connection.exportedObject = session
        // App 正常退出、崩溃或被强制结束都会走到这里。
        lease.perform { $0.connected() }
        // 持有 session，保证连接结束前它的标识不会被别的对象重用。
        connection.invalidationHandler = { lease.perform { $0.disconnected(ObjectIdentifier(session)) } }
        connection.interruptionHandler = { lease.perform { _ = $0.release(ObjectIdentifier(session)) } }
        connection.resume()
        return true
    }
}

guard getuid() == 0, let requirement = HelperInfo.requirement(for: HelperInfo.appIdentifier) else {
    FileHandle.standardError.write(Data("此程序只能由已签名的 DNSBar 通过系统后台服务启动\n".utf8))
    exit(1)
}
lease.queue.sync { lease.assumeIsolated { $0.recoverLeftover() } }
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: lease.queue)
termination.setEventHandler { lease.assumeIsolated { _ = $0.restoreDNS() }; exit(0) }
termination.resume()

let delegate = Listener()
let listener = NSXPCListener(machServiceName: HelperInfo.machService)
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = delegate
listener.resume()
lease.exitWhenIdle(after: 15)
dispatchMain()

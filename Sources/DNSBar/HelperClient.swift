import Foundation
import HelperShared
import Localization
import os
import ServiceManagement

/// 管理员辅助程序的注册和调用。连接存在期间，系统 DNS 由本 App 接管。
@MainActor
final class HelperClient {
    /// 连接还在，接管关系有效。
    var isConnected: Bool { connection != nil }
    private let service = SMAppService.daemon(plistName: HelperInfo.plistName)
    private var connection: NSXPCConnection?
    /// 区分新旧连接，旧连接迟到的通知不影响新连接。
    private var generation = 0
    /// 连接意外中断，辅助程序会自行恢复系统 DNS。
    var onLost: (() -> Void)?

    var status: SMAppService.Status { service.status }

    func register() throws {
        if service.status == .enabled { return }
        do { try service.register() } catch {
            // 需要用户批准时 register 也会报错，由调用方根据状态处理。
            if service.status != .requiresApproval { throw error }
        }
    }
    /// App 更新后，仍在运行的旧辅助程序通不过签名校验；重新注册可以换成新版本。
    func reinstall() async throws {
        connection?.invalidationHandler = nil
        connection?.invalidate()
        connection = nil
        try await service.unregister()
        try await Task.sleep(for: .seconds(1))
        try register()
    }
    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    private func connect() throws -> NSXPCConnection {
        if let connection { return connection }
        guard let requirement = HelperInfo.requirement(for: HelperInfo.machService) else {
            throw TakeoverError(tr("App 没有有效的开发者签名，不能使用管理员辅助程序", "The app has no valid developer signature, so it can't use the privileged helper"))
        }
        let connection = NSXPCConnection(machServiceName: HelperInfo.machService, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        connection.setCodeSigningRequirement(requirement)
        generation += 1
        let lost: @Sendable () -> Void = { [weak self, generation] in
            Task { @MainActor in
                guard let self, self.generation == generation, let connection = self.connection else { return }
                self.connection = nil
                connection.invalidate()
                self.onLost?()
            }
        }
        connection.interruptionHandler = lost
        connection.invalidationHandler = lost
        connection.resume()
        self.connection = connection
        return connection
    }

    private func call<T: Sendable>(_ body: @Sendable (HelperProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let connection = try connect()
        return try await withCheckedThrowingContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: continuation)
            @Sendable func finish(_ result: Result<T, Error>) {
                pending.withLock { value in defer { value = nil }; return value }?.resume(with: result)
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { finish(.failure($0)) } as? HelperProtocol
            guard let proxy else { return finish(.failure(TakeoverError(tr("无法连接管理员辅助程序", "Can't connect to the privileged helper")))) }
            body(proxy, finish)
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { finish(.failure(TakeoverError(tr("管理员辅助程序没有响应", "The privileged helper isn't responding")))) }
        }
    }

    private struct Ports: @unchecked Sendable { let udp: FileHandle, tcp: FileHandle }

    /// 返回属于调用方的 UDP、TCP 描述符。
    func openPorts() async throws -> (udp: Int32, tcp: Int32) {
        // 句柄释放时会关闭自己的描述符：超时后才到的答复没有接收者，也不会泄漏。
        let ports: Ports = try await call { proxy, done in
            proxy.openPorts(language: Language.current.resolved().rawValue) { udp, tcp, error in
                guard let udp, let tcp else { return done(.failure(TakeoverError(error ?? tr("无法打开 53 端口", "Can't open port 53")))) }
                done(.success(Ports(udp: udp, tcp: tcp)))
            }
        }
        let udp = dup(ports.udp.fileDescriptor), tcp = dup(ports.tcp.fileDescriptor)
        guard udp >= 0, tcp >= 0 else {
            if udp >= 0 { close(udp) }
            if tcp >= 0 { close(tcp) }
            throw TakeoverError(tr("无法使用 53 端口", "Can't use port 53"))
        }
        return (udp, tcp)
    }
    func takeOver(service: String) async throws {
        try await call { proxy, done in proxy.takeOver(service: service) { done($0.map { .failure(TakeoverError($0)) } ?? .success(())) } }
    }
    func restore() async throws {
        // 辅助程序中途退出时连接已经没了，但系统 DNS 可能还没恢复；重新连接会启动它来处理。
        guard connection != nil || Self.isPending else { return }
        do { try await call { proxy, done in proxy.restore { done($0.map { .failure(TakeoverError($0)) } ?? .success(())) } } as Void } catch {
            // 连接出错不等于没有恢复，以备份文件是否还在为准。
            if Self.isPending { throw error }
        }
        if Self.isPending { throw TakeoverError(tr("系统 DNS 仍指向本机", "The system DNS still points to this Mac")) }
        let current = connection
        connection = nil
        current?.invalidate()
    }
    /// 备份文件还在，说明系统 DNS 可能仍指向本机。
    static var isPending: Bool { FileManager.default.fileExists(atPath: HelperInfo.backupURL.path) }
}

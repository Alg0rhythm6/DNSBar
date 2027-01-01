import Foundation
import Localization
import Network
import Security
import SystemConfiguration

public enum HelperInfo {
    public static let machService = "io.local.dnsbar.helper"
    public static let plistName = "io.local.dnsbar.helper.plist"
    public static let appIdentifier = "io.local.dnsbar"
    public static let backupURL = URL(fileURLWithPath: "/Library/Application Support/DNSBar/dns-backup.json")

    /// 只信任由同一开发者团队签名、且标识匹配的另一方。
    public static func requirement(for identifier: String) -> String? {
        var code: SecCode?, copy: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &copy) == errSecSuccess, let copy,
              SecCodeCopySigningInformation(copy, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

/// 辅助程序只提供这三个操作；连接断开等同于恢复。
@objc public protocol HelperProtocol {
    /// language 决定此后返回的错误说明使用哪种语言。
    func openPorts(language: String, reply: @escaping @Sendable (FileHandle?, FileHandle?, String?) -> Void)
    func takeOver(service: String, reply: @escaping @Sendable (String?) -> Void)
    func restore(reply: @escaping @Sendable (String?) -> Void)
}

public struct DNSBackup: Codable, Equatable {
    public let service: String
    /// 接管前的原设置，之后不再改动。为空表示原来由 DHCP 自动配置。
    public let servers: [String]
    /// 正在恢复成的地址，与原设置不同时才有。提交后中断，靠它认出需要重新应用的设置。
    public let target: [String]?
    /// 系统给服务的固定编号，改名后不变；旧版本的备份里没有。
    public let serviceID: String?
    /// 仅向接管的服务提供原地址。同名服务和无编号的旧备份都不能代用。
    public func servers(for id: String) -> [String]? { serviceID == id ? servers : nil }

    public init(service: String, servers: [String], serviceID: String? = nil, target: [String]? = nil) { self.service = service; self.servers = servers; self.serviceID = serviceID; self.target = target }
}

/// 一律用编号指明网络服务：不同网络位置里可能有同名的服务，名称也可能被改掉。
public protocol DNSBackend {
    /// 在当前的网络位置里按名称查找，找不到时抛出错误。
    func serviceID(of name: String) throws -> String
    /// 返回手动设置的 DNS。服务已被删除时返回 nil；读不到系统设置时抛出错误，不能当成已删除。
    func read(_ id: String) throws -> [String]?
    /// 在同一把锁内比较和写入。值已变化时返回 false，不覆盖其他程序的修改。
    /// 即使目标值已经提交，也要重新应用，以便从上次应用失败中恢复。
    /// 只有能确定尚未提交时才标记 notCommitted，其他错误按可能已写入处理。
    func write(_ id: String, _ servers: [String], expecting: [String]) throws -> Bool
    /// 旧备份没有编号，只能按名称查找。名称在所有网络位置中不唯一时返回 nil，因为无法确定是哪一个。
    func legacyServiceID(of name: String) throws -> String?
}

public extension DNSBackend {
    func legacyServiceID(of name: String) throws -> String? { nil }
}

/// 直接读写系统的网络设置，也能修改不在当前网络位置里的服务。写入需要管理员权限。
public struct SystemDNS: DNSBackend {
    /// 测试用：只在内存里修改这一份，不写入系统。
    private let draft: SCPreferences?
    public init() { draft = nil }
    init(draft: SCPreferences) { self.draft = draft }

    private static func failure(_ action: String) -> TakeoverError { TakeoverError("\(action)：\(String(cString: SCErrorString(SCError())))", commitState: .notCommitted) }
    private static var unreadable: TakeoverError { failure(tr("无法读取系统网络设置", "Can't read the system network settings")) }
    private static var unwritable: TakeoverError { failure(tr("无法修改系统网络设置", "Can't change the system network settings")) }

    private func open() throws -> SCPreferences {
        guard let preferences = draft ?? SCPreferencesCreate(nil, "DNSBar" as CFString, nil) else { throw Self.unreadable }
        return preferences
    }
    private func service(_ id: String, in preferences: SCPreferences) throws -> SCNetworkService? {
        // 一个服务都读不到，说明是读取失败，不能当成已删除。
        guard let all = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService], !all.isEmpty else { throw Self.unreadable }
        return all.first { SCNetworkServiceGetServiceID($0) as String? == id }
    }

    public func serviceID(of name: String) throws -> String {
        guard let current = SCNetworkSetCopyCurrent(try open()), let services = SCNetworkSetCopyServices(current) as? [SCNetworkService] else { throw Self.unreadable }
        guard let service = services.first(where: { SCNetworkServiceGetName($0) as String? == name }), let id = SCNetworkServiceGetServiceID(service) as String? else {
            throw TakeoverError(tr("找不到网络服务“\(name)”", "Can't find the network service “\(name)”"))
        }
        return id
    }

    public func legacyServiceID(of name: String) throws -> String? {
        guard let all = SCNetworkServiceCopyAll(try open()) as? [SCNetworkService] else { throw Self.unreadable }
        let matches = all.filter { SCNetworkServiceGetName($0) as String? == name }
        guard matches.count == 1 else { return nil }
        return SCNetworkServiceGetServiceID(matches[0]) as String?
    }

    public func read(_ id: String) throws -> [String]? {
        try service(id, in: open()).map(addresses)
    }

    private func addresses(_ service: SCNetworkService) -> [String] {
        guard let dns = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS) else { return [] }
        return (SCNetworkProtocolGetConfiguration(dns) as? [String: Any])?["ServerAddresses"] as? [String] ?? []
    }

    public func write(_ id: String, _ servers: [String], expecting: [String]) throws -> Bool {
        if let draft { return try change(id, servers, expecting: expecting, in: draft) }
        // 系统设置可能正被其他程序修改，稍等再试；每次重新打开，保证改的是最新内容。
        var preferences = try open(), attempts = 0
        while !SCPreferencesLock(preferences, false) {
            attempts += 1
            guard attempts < 50, [kSCStatusPrefsBusy, kSCStatusStale].contains(Int(SCError())) else { throw Self.unwritable }
            Thread.sleep(forTimeInterval: 0.1)
            preferences = try open()
        }
        defer { SCPreferencesUnlock(preferences) }
        guard try change(id, servers, expecting: expecting, in: preferences) else { return false }
        if expecting != servers {
            guard SCPreferencesCommitChanges(preferences) else {
                // 提交返回失败不能证明磁盘仍是旧值，交给接管方回读并恢复。
                throw TakeoverError(Self.unwritable.message, commitState: .unknown)
            }
        }
        guard SCPreferencesApplyChanges(preferences) else {
            throw TakeoverError(Self.unwritable.message, commitState: .committed)
        }
        return true
    }
    private func change(_ id: String, _ servers: [String], expecting: [String], in preferences: SCPreferences) throws -> Bool {
        guard let service = try service(id, in: preferences) else { throw Self.unwritable }
        guard addresses(service) == expecting else { return false }
        if servers == expecting { return true }
        if SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS) == nil { SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeDNS) }
        guard let dns = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS) else { throw Self.unwritable }
        // 只改服务器地址，保留搜索域等其他设置。
        var values = SCNetworkProtocolGetConfiguration(dns) as? [String: Any] ?? [:]
        values["ServerAddresses"] = servers.isEmpty ? nil : servers
        guard SCNetworkProtocolSetConfiguration(dns, values as CFDictionary) else { throw Self.unwritable }
        return true
    }
}

public struct TakeoverError: LocalizedError {
    let message: String
    public enum CommitState: Sendable { case notCommitted, unknown, committed }
    let commitState: CommitState
    public init(_ message: String, commitState: CommitState = .unknown) {
        self.message = message
        self.commitState = commitState
    }
    public var errorDescription: String? { message }
}

/// 接管前先落盘原设置；恢复时尊重其他程序后来做的修改。
public struct Takeover {
    static let local = ["127.0.0.1"]
    let backup: URL
    let backend: DNSBackend
    public init(backup: URL, backend: DNSBackend) { self.backup = backup; self.backend = backend }

    private static func isLoopback(_ server: String) -> Bool {
        if let v4 = IPv4Address(server) { return v4.rawValue.first == 127 }
        guard let v6 = IPv6Address(server) else { return false }
        return v6.rawValue == IPv6Address.loopback.rawValue || v6.asIPv4?.rawValue.first == 127
    }

    public func activate(_ service: String) throws {
        if isPending { try restore() }
        let id = try backend.serviceID(of: service)
        guard let current = try backend.read(id) else { throw TakeoverError(tr("找不到网络服务“\(service)”", "Can't find the network service “\(service)”")) }
        guard !current.contains(where: Self.isLoopback) else {
            throw TakeoverError(tr("系统 DNS 已指向本机，但没有原设置的备份。请先在系统设置里恢复 Wi-Fi 的 DNS", "The system DNS already points to this Mac, but there is no backup of the original settings. Restore the Wi-Fi DNS in System Settings first"))
        }
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try JSONEncoder().encode(DNSBackup(service: service, servers: current, serviceID: id)).write(to: backup, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: backup.path)
        let written: Bool
        do {
            written = try backend.write(id, Self.local, expecting: current)
        } catch {
            // 尚未提交时，即使当前地址恰好是本机，也可能属于其他程序。
            if (error as? TakeoverError)?.commitState == .notCommitted {
                try FileManager.default.removeItem(at: backup)
            } else {
                try rollback()
            }
            throw error
        }
        guard written else {
            // 未接管成功，即使对方也设置了本机地址，也不能回滚它的设置。
            try FileManager.default.removeItem(at: backup)
            throw TakeoverError(tr("DNS 设置已变化，请重新接管", "DNS settings changed. Try taking over again"))
        }
        do {
            guard try backend.read(id) == Self.local else { throw TakeoverError(tr("系统没有接受本地 DNS 设置", "The system didn't accept the local DNS setting")) }
        } catch {
            // 与正常恢复相同：只有仍指向本机时才改回去，不覆盖其他程序刚写入的设置。
            try rollback()
            throw error
        }
    }

    private func rollback() throws {
        do { try restore() } catch {
            throw TakeoverError(tr("切换 DNS 失败，且未能恢复，备份保留在 \(backup.path)", "Switching DNS failed and couldn't be undone. The backup is kept at \(backup.path)"))
        }
    }

    /// 备份文件还在，说明系统 DNS 尚未恢复。
    public var isPending: Bool { FileManager.default.fileExists(atPath: backup.path) }

    /// 期间改过服务名称或切换了网络位置，也会恢复到原来的服务上。
    public func restore() throws {
        guard isPending else { return }
        let saved = try JSONDecoder().decode(DNSBackup.self, from: Data(contentsOf: backup))
        let id: String
        if let known = saved.serviceID {
            id = known
        } else {
            guard let unique = try backend.legacyServiceID(of: saved.service) else {
                throw TakeoverError(tr("无法确认旧备份对应的网络服务，请核对网络位置和备份 \(backup.path)", "Cannot identify the service in the old backup. Check your network locations and \(backup.path)"))
            }
            id = unique
            // 在提交之前补齐编号，应用失败后仍可安全重试。
            try JSONEncoder().encode(DNSBackup(service: saved.service, servers: saved.servers, serviceID: id)).write(to: backup, options: .atomic)
        }
        // 备份仍在且恢复的地址已提交时，上次可能在应用之前中断。此时只重新应用。
        // 接管期间加了别的地址时，保留它们，只去掉接管写入的本机地址。
        if let current = try backend.read(id), current.contains(Self.local[0]) || current == saved.servers || current == saved.target {
            let added = current.filter { $0 != Self.local[0] }
            let target = added.isEmpty ? saved.servers : added
            let pending = target == saved.servers ? nil : target
            if pending != saved.target {
                // 先记下目标，提交后中断也能重新应用。原设置仍保留：没有提交成功而用户又撤销了新增的地址时，还要用它恢复。
                try JSONEncoder().encode(DNSBackup(service: saved.service, servers: saved.servers, serviceID: id, target: pending)).write(to: backup, options: .atomic)
            }
            let applied = try backend.write(id, target, expecting: current)
            let actual = try backend.read(id)
            // 冲突后不改第三方地址。若地址又变成本机或待应用的值，保留备份重试。
            if applied ? actual != target : (actual?.contains(Self.local[0]) == true || actual == target) {
                throw TakeoverError(tr("系统没有接受恢复的 DNS 设置，备份已保留", "The system didn't accept the restored DNS settings. The backup was kept"))
            }
        }
        try FileManager.default.removeItem(at: backup)
    }
}

/// 反复执行直到成功，间隔逐次加倍。所有调用都在 queue 上进行。
public final class Retrier: @unchecked Sendable {
    private let queue: DispatchQueue
    private let first: Double, longest: Double
    private let attempt: () -> Bool
    private var running = false
    /// attempt 返回 true 表示不必再试。
    public init(queue: DispatchQueue, first: Double = 1, longest: Double = 60, attempt: @escaping () -> Bool) {
        self.queue = queue; self.first = first; self.longest = longest; self.attempt = attempt
    }
    public func start() {
        if running { return }
        running = true
        schedule(first)
    }
    private func schedule(_ delay: Double) {
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            if attempt() { running = false } else { schedule(min(delay * 2, longest)) }
        }
    }
}

/// 辅助程序意外中断后重新取得接管。结束之前调用方必须继续提供解析，因为系统 DNS 可能仍指向本机。
@MainActor
public final class LeaseRecovery {
    public enum Outcome: Sendable { case regained, released }

    private let first: Double, longest: Double, patience: Int
    private let takeOver: @MainActor () async throws -> Void
    private let isPending: @MainActor () -> Bool
    private let finished: @MainActor (Outcome) -> Void
    private var task: Task<Void, Never>?

    /// isPending 表示系统 DNS 尚未恢复。连续失败 patience 次且已恢复时才放弃；尚未恢复就一直重试。
    public init(first: Double = 1, longest: Double = 30, patience: Int = 4, takeOver: @escaping @MainActor () async throws -> Void, isPending: @escaping @MainActor () -> Bool, finished: @escaping @MainActor (Outcome) -> Void) {
        self.first = first; self.longest = longest; self.patience = patience
        self.takeOver = takeOver; self.isPending = isPending; self.finished = finished
    }
    public var isRunning: Bool { task != nil }

    public func start() {
        guard task == nil else { return }
        task = Task {
            var delay = first, failures = 0
            while true {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                var regained = false
                do { try await takeOver(); regained = true } catch { failures += 1 }
                // 等待期间用户可能已经关闭接管或退出。
                if Task.isCancelled { return }
                if regained { return end(.regained) }
                if failures >= patience, !isPending() { return end(.released) }
                delay = min(delay * 2, longest)
            }
        }
    }
    public func cancel() { task?.cancel(); task = nil }
    private func end(_ outcome: Outcome) { task = nil; finished(outcome) }
}

/// 到时间执行一次。睡眠期间也计时，唤醒后若已到时间会马上执行。
@MainActor
public final class PauseTimer {
    private var task: Task<Void, Never>?
    public init() {}

    /// 重新开始会取代上一次。
    public func start(seconds: Double, _ action: @escaping @MainActor () async -> Void) {
        cancel()
        task = Task {
            do { try await Task.sleep(for: .seconds(seconds), clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            // 先放手，action 里再调用 cancel 不会中断它自己。
            task = nil
            await action()
        }
    }
    public func cancel() { task?.cancel(); task = nil }
}

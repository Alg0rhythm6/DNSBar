import AppKit
import CoreLocation
import DNSCore
import Foundation
import HelperShared
import Localization
import ServiceManagement

@MainActor
final class AppModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    enum Takeover: Equatable { case off, working, needsApproval, on }

    @Published private(set) var config = Config()
    @Published private(set) var usage = Usage()
    @Published private(set) var network = NetworkContext()
    @Published private(set) var takeover = Takeover.off
    /// 暂停期间系统仍使用本机，由 DNSBar 直接转给网络 DNS；这是自动恢复的时间。
    @Published private(set) var pausedUntil: Date?
    @Published private(set) var localRunning = false
    @Published var problem: String? { didSet { if let problem { NSLog("%@", "问题：\(problem)") } } }
    @Published var notice: String?
    @Published var language: Language {
        didSet {
            Language.current = language
            UserDefaults.standard.set(language.rawValue, forKey: "language")
        }
    }
    @Published private(set) var launchesAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var locationStatus = CLAuthorizationStatus.notDetermined

    static let directory = URL.applicationSupportDirectory.appendingPathComponent("DNSBar")
    private static let configURL = directory.appendingPathComponent("config.json")

    // 主线程上的异步操作也会在 await 处交错。退出须等当前切换完成后再恢复 DNS。
    @Published private(set) var transitioning = false
    private var shuttingDown = false
    private var waitForTransition: [CheckedContinuation<Void, Never>] = []

    private func beginTransition() -> Bool {
        guard !transitioning, !shuttingDown else { return false }
        transitioning = true
        return true
    }

    private func endTransition() {
        transitioning = false
        let waiting = waitForTransition
        waitForTransition.removeAll()
        for continuation in waiting { continuation.resume() }
    }

    private var resolver: Resolver?
    private var localServer: DNSServer?, systemServer: DNSServer?
    private var watcher: NetworkWatcher?
    private let helper = HelperClient()
    /// 辅助程序中断后重新接管；期间 53 端口的监听一直保留。
    private lazy var recovery = LeaseRecovery(
        takeOver: { [weak self] in
            guard let self else { return }
            try await helper.takeOver(service: config.networkService)
            // 刚接管成功又断开，等同于失败。
            guard helper.isConnected else { throw TakeoverError(Self.lostMessage) }
        },
        isPending: { HelperClient.isPending },
        finished: { [weak self] in self?.recovered($0) })
    private let pauseTimer = PauseTimer()
    private let location = CLLocationManager()
    private var saveTask: Task<Void, Never>?, prefetchTask: Task<Void, Never>?

    var profileName: String? { config.selectedProfile(ssid: network.ssid, searchDomains: network.searchDomains)?.name }

    // MARK: 生命周期

    override init() {
        let saved = UserDefaults.standard.string(forKey: "language").flatMap(Language.init) ?? .system
        Language.current = saved
        language = saved
        super.init()
    }

    func start() {
        DNSServer.raiseDescriptorLimit()
        location.delegate = self
        locationStatus = location.authorizationStatus
        loadConfig()
        network = readNetwork()
        do {
            let resolver = Resolver(config: config, router: try Router(config: config, network: network), store: SnapshotStore(directory: Self.directory), removesDeletedProfiles: configLoaded) {
                try? UpstreamPool.system(NetworkReader.dhcpServers(service: $0.networkService), timeout: Double($0.timeout))
            }
            self.resolver = resolver
            startLocalServer()
        } catch { problem = error.localizedDescription }
        watcher = NetworkWatcher { [weak self] in
            Task { @MainActor in
                await self?.refreshNetwork()
                await self?.checkSystemDNS()
            }
        }
        helper.onLost = { [weak self] in self?.helperLost() }
        restartSaving()
        startPrefetching()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshNetwork()
                await self?.checkSystemDNS()
                self?.startPrefetching()
            }
        }
        Task { await refreshUsage() }
        if config.manageDNS { Task { await enableTakeover() } }
    }

    /// 先恢复系统 DNS，再停止监听并保存缓存。恢复失败时返回 false 并继续提供解析，避免断网。
    func shutdown(force: Bool = false) async -> Bool {
        shuttingDown = true
        if transitioning { await withCheckedContinuation { waitForTransition.append($0) } }
        recovery.cancel()
        do { try await helper.restore() } catch {
            problem = tr("未能恢复系统 DNS：\(error.localizedDescription)", "Couldn't restore the system DNS: \(error.localizedDescription)")
            if !force {
                shuttingDown = false
                recoverIfLost()
                return false
            }
        }
        saveTask?.cancel(); prefetchTask?.cancel()
        systemServer?.stop(); localServer?.stop()
        do { try await resolver?.save() } catch { NSLog("%@", error.localizedDescription) }
        return true
    }

    /// 设置是从文件正常读出的，可以据此判断哪些配置已经删除。
    private var configLoaded = false
    private func loadConfig() {
        let files = FileManager.default
        do {
            if files.fileExists(atPath: Self.configURL.path) {
                config = try Config.load(Self.configURL)
                configLoaded = true
            } else {
                try config.save(Self.configURL)
            }
        } catch {
            problem = tr("设置无法读取，暂用默认值：\(error.localizedDescription)", "Can't read the settings, using defaults for now: \(error.localizedDescription)")
            // 之后任何一次保存都会替换这个文件，先留一份。
            if let copy = Config.keepUnreadable(Self.configURL) { notice = tr("原设置已另存为 \(copy.lastPathComponent)", "The original settings were kept as \(copy.lastPathComponent)") }
        }
    }

    /// 返回未能启动的原因。
    @discardableResult private func startLocalServer() -> String? {
        guard let resolver else { return nil }
        localServer?.stop()
        localServer = nil
        localRunning = false
        guard config.localPortEnabled else { return nil }
        do {
            let server = try DNSServer(port: UInt16(config.localPort), resolver: resolver)
            server.start()
            localServer = server
            localRunning = true
            return nil
        } catch {
            let text = tr("本地测试端口未启动：\(error.localizedDescription)", "The local test port didn't start: \(error.localizedDescription)")
            problem = text
            return text
        }
    }

    private func restartSaving() {
        saveTask?.cancel()
        let interval = config.syncInterval
        saveTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                do { try await self?.resolver?.save() } catch { self?.problem = error.localizedDescription }
            }
        }
    }

    /// 等网络稳定后先检查一次，之后每分钟一次；切换网络、唤醒和接管后重新开始。
    /// 低电量模式下，或没有在提供解析时不刷新。
    private func startPrefetching() {
        guard !shuttingDown else { return }
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            var delay = 5
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                delay = 60
                guard let self, takeover == .on || localRunning, !ProcessInfo.processInfo.isLowPowerModeEnabled else { continue }
                await resolver?.prefetch()
            }
        }
    }

    // MARK: 设置

    /// 设置无效或无法离开原来的网络服务时抛出错误，一切保持原样；返回值是已保存但没能生效的部分。
    func apply(_ next: Config) async throws -> String? {
        guard beginTransition() else {
            throw DNSError(tr("正在更改设置，请稍后再保存", "Settings are changing. Try saving again in a moment."))
        }
        defer { endTransition() }
        var next = next
        next.manageDNS = config.manageDNS
        try next.validate()
        let previous = config, changesService = previous.networkService != next.networkService
        let movesTakeover = changesService && takeover == .on
        // 先恢复旧服务的 DNS，失败就不更换。
        if movesTakeover { try await stopTakeover() }
        let router: Router, target: NetworkContext
        do {
            // 等待期间网络可能变了，按最新的网络生成；从这里到 update 之间不再等待。
            target = changesService ? readNetwork(service: next.networkService) : network
            router = try Router(config: next, network: target)
            try next.save(Self.configURL)
        } catch {
            if movesTakeover { await startTakeover() }
            throw error
        }
        var failure: String?
        config = next
        network = target
        await resolver?.update(config: next, router: router)
        if previous.localPort != next.localPort || localRunning != next.localPortEnabled { failure = startLocalServer() }
        if previous.syncInterval != next.syncInterval { restartSaving() }
        if changesService {
            startPrefetching()
            if movesTakeover {
                await startTakeover()
                if takeover != .on { failure = problem }
            }
        }
        await refreshUsage()
        return failure
    }

    private func setManageDNS(_ on: Bool) {
        config.manageDNS = on
        do { try config.save(Self.configURL) } catch { problem = error.localizedDescription }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { problem = tr("登录时启动设置失败：\(error.localizedDescription)", "Couldn't change Open at Login: \(error.localizedDescription)") }
        launchesAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: 网络

    private func readNetwork(service: String? = nil) -> NetworkContext {
        let service = service ?? config.networkService
        let backup = (try? Data(contentsOf: HelperInfo.backupURL)).flatMap { try? JSONDecoder().decode(DNSBackup.self, from: $0) }
        return NetworkReader.read(service: service) { backup?.servers(for: $0) }
    }

    private func refreshNetwork() async {
        let next = readNetwork()
        guard !shuttingDown, next != network else { return }
        do {
            let router = try Router(config: config, network: next)
            network = next
            await resolver?.update(config: config, router: router)
        } catch { problem = error.localizedDescription; return }
        startPrefetching()
        await refreshUsage()
    }

    /// 用户或其他程序改掉系统 DNS 后，查询不再经过本机，不能继续显示“已接管”。
    private func checkSystemDNS() async {
        func changed() -> Bool { takeover == .on && !recovery.isRunning && NetworkReader.pointsHere(service: config.networkService) == false }
        guard changed() else { return }
        // 辅助程序重新接管时会短暂改回原设置，过一会儿再确认。
        try? await Task.sleep(for: .seconds(2))
        guard changed(), beginTransition() else { return }
        defer { endTransition() }
        do {
            try await stopTakeover()
            // 下次启动也不再自动接管，否则会盖掉刚才的修改。
            setManageDNS(false)
            problem = tr("系统 DNS 已被你或其他程序修改，接管已停止。需要时可重新打开", "The system DNS was changed by you or another program, so DNSBar stopped managing it. Turn it on again when needed")
        } catch { problem = error.localizedDescription }
    }

    func requestLocation() {
        if location.authorizationStatus == .notDetermined {
            NSApp.activate()
            location.requestWhenInUseAuthorization()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            locationStatus = location.authorizationStatus
            await refreshNetwork()
        }
    }

    // MARK: 接管系统 DNS

    func enableTakeover() async {
        guard beginTransition() else { return }
        defer { endTransition() }
        await startTakeover()
    }

    private func startTakeover() async {
        guard !shuttingDown else { return }
        guard takeover == .off || takeover == .needsApproval, let resolver else { return }
        takeover = .working
        problem = nil
        do {
            try config.checkUpstreams(listening: [53])
            // 先查端口，避免用户批准之后才发现无法接管。
            guard !DNSServer.isListening(port: 53) else { throw DNSError(tr("尚未接管：127.0.0.1:53 已被其他程序占用。请先停止占用端口的服务，再重试。", "Another program is using 127.0.0.1:53. Stop that service and try again.")) }
            try helper.register()
            guard helper.status == .enabled else {
                takeover = .needsApproval
                return
            }
            let ports: (udp: Int32, tcp: Int32)
            do { ports = try await helper.openPorts() } catch let error as TakeoverError { throw error } catch {
                // 系统返回的连接错误，而不是辅助程序自己的答复。
                NSLog("%@", "连接辅助程序失败，重新注册：\(error)")
                try await helper.reinstall()
                guard helper.status == .enabled else {
                    takeover = .needsApproval
                    return
                }
                ports = try await helper.openPorts()
            }
            let server = try DNSServer(udp: ports.udp, tcp: ports.tcp, resolver: resolver)
            server.start()
            systemServer = server
            try await helper.takeOver(service: config.networkService)
            takeover = .on
            recoverIfLost()
            if !config.manageDNS { setManageDNS(true) }
            startPrefetching()
            await refreshNetwork()
        } catch {
            problem = error.localizedDescription
            do {
                try await helper.restore()
                systemServer?.stop(); systemServer = nil
            } catch { problem = tr("未能恢复系统 DNS：\(error.localizedDescription)", "Couldn't restore the system DNS: \(error.localizedDescription)") }
            // 没能恢复时系统仍在使用本机，继续提供解析。
            takeover = systemServer == nil ? .off : .on
            recoverIfLost()
        }
    }

    func disableTakeover() async {
        guard beginTransition() else { return }
        defer { endTransition() }
        do {
            try await stopTakeover()
            setManageDNS(false)
            await refreshNetwork()
        } catch { problem = error.localizedDescription }
    }

    static let pauseMinutes = 5
    /// 暂停缓存和分流，所有查询直接交给当前网络的 DNS，用于登录公共 Wi-Fi；到时间自动恢复。
    /// 系统 DNS 设置不变，所以切换立即生效，也不需要辅助程序。
    func pause() {
        guard takeover == .on, let resolver else { return }
        let seconds = Double(Self.pauseMinutes * 60)
        resolver.setPaused(true)
        pausedUntil = Date().addingTimeInterval(seconds)
        pauseTimer.start(seconds: seconds) { [weak self] in self?.endPause() }
    }
    func endPause() {
        pauseTimer.cancel()
        pausedUntil = nil
        resolver?.setPaused(false)
    }

    /// 恢复系统 DNS 后停止监听；恢复失败时继续提供解析，避免断网。
    private func stopTakeover() async throws {
        let wasOn = takeover == .on
        recovery.cancel()
        if problem == Self.lostMessage { problem = nil }
        takeover = .working
        do { try await helper.restore() } catch {
            takeover = wasOn ? .on : .off
            recoverIfLost()
            throw TakeoverError(tr("未能恢复系统 DNS：\(error.localizedDescription)", "Couldn't restore the system DNS: \(error.localizedDescription)"))
        }
        endPause()
        systemServer?.stop(); systemServer = nil
        takeover = .off
    }

    private static var lostMessage: String { tr("管理员辅助程序已中断，正在重新连接；域名解析不受影响", "The privileged helper was interrupted and is reconnecting. DNS keeps working") }

    /// 系统 DNS 可能仍指向本机，所以保留监听，由 recovery 重新取得接管。
    private func helperLost() {
        guard !shuttingDown, takeover == .on, !recovery.isRunning else { return }
        problem = Self.lostMessage
        recovery.start()
    }
    /// 状态为“处理中”时收到的断开通知会被忽略，处理完再补查一次。
    private func recoverIfLost() { if !helper.isConnected { helperLost() } }

    private func recovered(_ outcome: LeaseRecovery.Outcome) {
        guard !shuttingDown, takeover == .on else { return }
        switch outcome {
        case .regained:
            if problem == Self.lostMessage { problem = nil }
        case .released:
            // 系统已经改回原来的 DNS，不再需要本机监听。
            endPause()
            systemServer?.stop(); systemServer = nil
            takeover = .off
            problem = tr("无法重新连接管理员辅助程序，已改用系统原来的 DNS", "Couldn't reconnect to the privileged helper. Using the original system DNS")
        }
        Task { await refreshNetwork() }
    }

    // MARK: 缓存

    func refreshUsage() async {
        guard let resolver else { return }
        usage = await resolver.usage()
        launchesAtLogin = SMAppService.mainApp.status == .enabled
        // 用户在系统设置里批准后自动继续。
        if takeover == .needsApproval, helper.status == .enabled { await enableTakeover() }
    }

    enum CacheAction { case show, refresh, flush, flushAll }
    func cache(_ action: CacheAction, _ domain: String = "") async -> String {
        guard let resolver else { return tr("服务尚未启动", "The service hasn't started yet") }
        do {
            let text: String
            switch action {
            case .show: text = try await resolver.show(domain)
            case .refresh: text = try await resolver.refresh(domain)
            case .flush: text = try await resolver.flush(domain)
            case .flushAll: text = try await resolver.flushAll()
            }
            await refreshUsage()
            return text
        } catch { return error.localizedDescription }
    }
}

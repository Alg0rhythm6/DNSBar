import CoreWLAN
import Foundation
import SystemConfiguration
import SystemConfiguration.SCDynamicStoreCopyDHCPInfo

/// 从系统动态存储读取 Wi-Fi 服务的状态，不启动外部命令。
public enum NetworkReader {
    /// 只在当前的网络位置里找，其他位置可能有同名的服务。
    private static func service(_ name: String, in preferences: SCPreferences) -> SCNetworkService? {
        guard let current = SCNetworkSetCopyCurrent(preferences), let services = SCNetworkSetCopyServices(current) as? [SCNetworkService] else { return nil }
        return services.first { SCNetworkServiceGetName($0) as String? == name }
    }

    /// `originalServers` 按服务编号提供接管前的手动 DNS；接管期间系统里只能看到 127.0.0.1。
    public static func read(service name: String, originalServers: (String) -> [String]?) -> NetworkContext {
        var context = NetworkContext()
        guard let store = SCDynamicStoreCreate(nil, "DNSBar" as CFString, nil, nil),
              let preferences = SCPreferencesCreate(nil, "DNSBar" as CFString, nil),
              let service = service(name, in: preferences),
              let id = SCNetworkServiceGetServiceID(service) as String? else { return context }
        let device = SCNetworkServiceGetInterface(service).flatMap { SCNetworkInterfaceGetBSDName($0) as String? }
        // 未获得定位权限时返回 nil，此时改用搜索域识别。
        if let device { context.ssid = CWWiFiClient.shared().interface(withName: device)?.ssid() }

        func value(_ key: String) -> [String: Any] { SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any] ?? [:] }
        let manual = value("Setup:/Network/Service/\(id)/DNS")
        let active = value("State:/Network/Service/\(id)/DNS")
        let dhcp = SCDynamicStoreCopyDHCPInfo(store, id as CFString)
        func option(_ code: UInt8) -> [UInt8] {
            dhcp.flatMap { DHCPInfoGetOptionData($0, code) }.map { Array($0 as Data) } ?? []
        }
        let dhcpServers = addresses(option(6))
        context.dnsServers = servers(
            manual: manual["ServerAddresses"] as? [String] ?? [], original: originalServers(id),
            active: active["ServerAddresses"] as? [String] ?? [], dhcp: dhcpServers)

        var domains = (manual["SearchDomains"] as? [String] ?? []) + (active["SearchDomains"] as? [String] ?? [])
        domains += [active["DomainName"] as? String].compactMap { $0 }
        domains += [String(decoding: option(15).filter { $0 != 0 }, as: UTF8.self)]
        for domain in domains where !domain.isEmpty && !context.searchDomains.contains(domain) { context.searchDomains.append(domain) }

        // 路由器和 DHCP 服务器地址在续租时不变，换网络时通常会变。
        let router = value("State:/Network/Service/\(id)/IPv4")["Router"] as? String ?? ""
        let hardware = value("State:/Network/Service/\(id)/IPv4")["ARPResolvedHardwareAddress"] as? String ?? ""
        context.fingerprint = ([router, hardware, option(54).map(String.init).joined(separator: ".")] + context.searchDomains).joined(separator: "|")
        return context
    }

    /// 当前 Wi-Fi 通过 DHCP 下发的 DNS，不受手动设置影响。
    public static func dhcpServers(service name: String) -> [IPAddress] {
        guard let store = SCDynamicStoreCreate(nil, "DNSBar" as CFString, nil, nil),
              let preferences = SCPreferencesCreate(nil, "DNSBar" as CFString, nil),
              let service = service(name, in: preferences),
              let id = SCNetworkServiceGetServiceID(service),
              let info = SCDynamicStoreCopyDHCPInfo(store, id) else { return [] }
        return addresses(DHCPInfoGetOptionData(info, 6).map { Array($0 as Data) } ?? [])
    }
    static func addresses(_ bytes: [UInt8]) -> [IPAddress] {
        stride(from: 0, to: bytes.count / 4 * 4, by: 4).compactMap { IPAddress(bytes: Array(bytes[$0..<($0 + 4)])) }.filter { !$0.isLocal }
    }

    /// 该服务的手动 DNS 是否只有本机。直接读系统设置，写入后立即可见；读不到时返回 nil。
    public static func pointsHere(service name: String) -> Bool? {
        guard let preferences = SCPreferencesCreate(nil, "DNSBar" as CFString, nil),
              let service = service(name, in: preferences),
              let dns = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS) else { return nil }
        let values = SCNetworkProtocolGetConfiguration(dns) as? [String: Any]
        return values?["ServerAddresses"] as? [String] == ["127.0.0.1"]
    }

    static func servers(manual: [String], original: [String]?, active: [String], dhcp: [IPAddress]) -> [IPAddress] {
        func usable(_ list: [String]) -> [IPAddress] { list.compactMap(IPAddress.init).filter { !$0.isLocal } }
        // 接管后又手动加了别的地址时，用新加的；只剩本机地址时才用接管前的。
        let takenOver = manual.compactMap(IPAddress.init).contains(where: \.isLocal), added = usable(manual)
        let configured = added.isEmpty && takenOver ? usable(original ?? []) : added
        if !configured.isEmpty { return configured }
        let current = usable(active)
        return current.isEmpty ? dhcp.filter { !$0.isLocal } : current
    }
}

/// 网络变化通知，短时间内的多次变化合并为一次。
public final class NetworkWatcher {
    // 动态存储可能仍有回调在排队。由它持有弱引用容器，避免回调访问已释放的监听器。
    private final class Callback {
        weak var watcher: NetworkWatcher?
    }

    private var store: SCDynamicStore?
    private let queue = DispatchQueue(label: "dnsbar.network")
    private var pending: DispatchWorkItem?
    private let handler: @Sendable () -> Void

    public init(handler: @escaping @Sendable () -> Void) {
        self.handler = handler
        let callback = Callback()
        callback.watcher = self
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                _ = Unmanaged<Callback>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                Unmanaged<Callback>.fromOpaque(info).release()
            }, copyDescription: nil)
        store = withExtendedLifetime(callback) {
            SCDynamicStoreCreate(nil, "DNSBar" as CFString, { _, _, info in
                guard let info else { return }
                Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().watcher?.changed()
            }, &context)
        }
        guard let store else { return }
        let patterns = ["State:/Network/Service/.*/(IPv4|DNS|DHCP)", "Setup:/Network/Service/.*/DNS", "State:/Network/Interface/.*/AirPort", "State:/Network/Global/IPv4"]
        SCDynamicStoreSetNotificationKeys(store, nil, patterns as CFArray)
        SCDynamicStoreSetDispatchQueue(store, queue)
    }

    private func changed() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.handler() }
        pending = item
        queue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    deinit { if let store { SCDynamicStoreSetDispatchQueue(store, nil) } }
}

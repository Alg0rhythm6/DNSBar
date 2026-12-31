import DNSCore
import Localization
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    /// 开始编辑时的设置；与它比较才能判断用户是否真的改过。
    @State private var baseline = Config()
    @State private var draft = Config()
    @State private var upstreams = Config().upstreams.joined(separator: "\n")
    @State private var selection: WifiProfile.ID?
    @State private var outcome = ""
    @State private var confirmsFlush = false

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                general.tabItem { Label(tr("通用", "General"), systemImage: "gearshape") }
                cache.tabItem { Label(tr("缓存", "Cache"), systemImage: "internaldrive") }
                profiles.tabItem { Label(tr("DNS 分流", "DNS Routing"), systemImage: "wifi") }
            }
            Divider()
            HStack {
                Text(outcome).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button(tr("还原", "Revert")) { reset() }.disabled(!changed)
                Button(tr("保存", "Save")) { save() }.keyboardShortcut("s").buttonStyle(.borderedProminent).disabled(!changed)
            }.padding(12)
        }
        .disabled(model.transitioning)
        .frame(width: 560, height: 500)
        .onAppear { if !changed { reset() } }
        // 窗口可能早于设置加载出现，也可能一直保留在后台。
        .onChange(of: model.config) { if !changed { reset() } }
        .environment(\.locale, model.language.locale)
        .onChange(of: model.language) { outcome = "" }
        .confirmationDialog(tr("清空当前网络配置的全部缓存？", "Clear the entire cache for the current network profile?"), isPresented: $confirmsFlush) {
            Button(tr("清空", "Clear"), role: .destructive) { Task { outcome = await model.cache(.flushAll) } }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        }
    }

    private var edited: Config {
        var value = draft
        value.manageDNS = baseline.manageDNS
        value.upstreams = upstreams.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        value.bootstrapServers.removeAll(where: \.isEmpty)
        for index in value.profiles.indices {
            value.profiles[index].domains.removeAll(where: \.isEmpty)
            value.profiles[index].dnsServers.removeAll(where: \.isEmpty)
        }
        return value
    }
    private var changed: Bool { edited != baseline }

    private func reset() {
        baseline = model.config
        draft = baseline
        upstreams = draft.upstreams.joined(separator: "\n")
        outcome = ""
    }
    private func save() {
        Task {
            do { let failure = try await model.apply(edited); reset(); outcome = failure.map { tr("已保存，但\($0)", "Saved, but: \($0)") } ?? tr("已保存并生效", "Saved and applied") } catch { outcome = error.localizedDescription }
        }
    }

    private var general: some View {
        Form {
            Section {
                Toggle(tr("登录时启动", "Open at login"), isOn: Binding(get: { model.launchesAtLogin }, set: { model.setLaunchAtLogin($0) }))
                LanguagePicker(model: model)
                TextField(tr("接管的网络服务", "Network service to manage"), text: $draft.networkService)
            }
            Section {
                Toggle(tr("本地测试端口", "Local test port"), isOn: $draft.localPortEnabled)
                if draft.localPortEnabled { number(tr("端口号", "Port"), $draft.localPort, in: 1024...65_535) }
            } footer: { note(tr("供 dig 等工具测试用，只能从本机访问。关闭不影响接管系统 DNS。", "For testing with tools such as dig. Only reachable from this Mac. Turning it off doesn't affect system DNS.")) }
            Section {
                TextEditor(text: $upstreams).font(.body.monospaced()).frame(height: 80)
                TextField(tr("解析 DoH 域名的 DNS", "DNS for DoH host names"), text: servers($draft.bootstrapServers), prompt: Text(tr("可填多个，用逗号分隔；留空用网络 DNS", "Comma-separated; network DNS if empty")))
                number(tr("上游超时（秒）", "Upstream timeout (s)"), $draft.timeout, in: 1...30)
            } header: { Text(tr("公共上游", "Public Upstreams")) } footer: {
                note(tr("每行一个，支持 https://、udp:// 和 tcp://。同时查询，采用最快的有效回答。", "One per line: https://, udp:// or tcp://. All are queried at once and the fastest valid answer is used.") + "\n" + tr("上游写成 https://域名 时，先用这里的普通 DNS 查出它的地址，例如 1.1.1.1，多个用逗号分隔。这一步不加密；1.1.1.1 和 dns.google 不需要。", "For https:// upstreams with a host name, this plain DNS (e.g. 1.1.1.1, comma-separated) looks up its address first. That lookup isn't encrypted; 1.1.1.1 and dns.google don't need it."))
            }
            Section {
                LabeledContent(tr("Wi-Fi 名称", "Wi-Fi name")) {
                    if model.locationStatus == .authorizedAlways || model.locationStatus == .authorized {
                        Text(tr("已允许读取", "Access allowed"))
                    } else {
                        Button(tr("允许读取…", "Allow Access…")) { model.requestLocation() }
                    }
                }
            } footer: {
                note(tr("macOS 要求定位权限才能读取 Wi-Fi 名称。不允许时按搜索域识别网络。", "macOS requires location access to read the Wi-Fi name. Without it, networks are recognized by search domain."))
            }
            Section {
                LabeledContent(tr("版本", "Version"), value: Self.version).textSelection(.enabled)
            }
        }.formStyle(.grouped)
    }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    private var cache: some View {
        Form {
            Section {
                number(tr("最小 TTL（秒）", "Minimum TTL (s)"), $draft.minimumTTL, step: 600, in: 1...604_800, seconds: true)
                number(tr("容量（条，至少 1000）", "Capacity (entries, at least 1,000)"), $draft.cacheCapacity, step: 10_000, in: Config.capacityRange)
                number(tr("保存到磁盘的间隔（秒）", "Save to disk every (s)"), $draft.syncInterval, step: 300, in: 10...86_400, seconds: true)
                number(tr("失败结果缓存（秒，0 关闭）", "Cache failures for (s, 0 = off)"), $draft.servfailTTL, in: 0...30)
            }
            Section {
                number(tr("没有地址（秒）", "No address (s)"), $draft.noAddressTTL, step: 60, in: 0...86_400, seconds: true)
                number(tr("没有 HTTPS、TXT 等记录（秒）", "No HTTPS, TXT or other record (s)"), $draft.noRecordTTL, step: 600, in: 0...86_400, seconds: true)
                number(tr("域名不存在（秒）", "Domain doesn't exist (s)"), $draft.nxDomainTTL, step: 60, in: 0...86_400, seconds: true)
            } header: { Text(tr("没有结果时至少保存", "Keep Negative Answers for at Least")) } footer: {
                note(tr("0 表示按上游给的时间。对方临时出错时，“没有”也会记这么久，所以“没有地址”和“域名不存在”不宜太长，建议不超过 10 分钟；可以在菜单里刷新或清除域名。只缺 IPv4 或只缺 IPv6 时，按最小 TTL 保存，不受这里影响。", "0 follows the upstream. A temporary error on the other side is remembered just as long, so keep “No address” and “Domain doesn't exist” short, ideally up to 10 minutes. You can refresh or clear a domain from the menu. If only IPv4 or only IPv6 is missing, the minimum TTL applies instead."))
            }
            Section {
                number(tr("返回给电脑的 TTL 上限（秒）", "Maximum TTL sent to this Mac (s)"), $draft.clientTTL, step: 60, in: Config.clientTTLRange, seconds: true)
            } footer: {
                note(tr("macOS 和其他程序收到回答后，最多自己记这么久，默认 60 秒。DNSBar 里剩余的时间更短时，按剩余时间返回。设得越长，来问 DNSBar 的次数越少，但清除、刷新、暂停后生效越慢，常用域名的统计也会变少，建议不超过 5 分钟。暂停期间和局域网名称最长 60 秒。不影响 DNSBar 自己保存多久。", "How long macOS and other programs may keep an answer themselves. The default is 60 seconds. If less time is left in DNSBar, the remaining time is sent. A longer time means fewer queries to DNSBar, but clearing, refreshing and pausing take effect later and fewer uses count toward frequent domains. Up to 5 minutes is recommended. While paused, and for local network names, the maximum is 60 seconds. This doesn't change how long DNSBar keeps entries."))
            }
            Section {
                Toggle(tr("先返回过期答案，再后台刷新", "Serve expired answers, then refresh in background"), isOn: $draft.optimistic)
                if draft.optimistic {
                    number(tr("过期后最长保留（秒）", "Keep expired answers for up to (s)"), $draft.optimisticMaxAge, step: 600, in: 1...604_800, seconds: true)
                    number(tr("过期答案的 TTL（秒）", "TTL of expired answers (s)"), $draft.optimisticAnswerTTL, step: 5, in: 1...3600)
                }
            }
            Section {
                Toggle(tr("提前刷新常用域名", "Refresh frequently used domains early"), isOn: $draft.prefetch)
                if model.config.prefetch {
                    LabeledContent {
                        Text(tr("\(model.usage.frequentDomains) 个", "\(model.usage.frequentDomains)"))
                    } label: {
                        Text(tr("常用域名", "Frequent domains"))
                        if model.usage.learningDomains > 0 {
                            Text(tr("另有 \(model.usage.learningDomains) 个正在积累，在 3 个不同的小时里用过就算常用", "\(model.usage.learningDomains) more being learned. A domain counts after use in 3 different hours"))
                        }
                    }
                    LabeledContent(tr("本次启动后已提前刷新", "Refreshed early since launch"), value: tr("\(model.usage.prefetched) 次", plural(model.usage.prefetched, "time", "times")))
                }
            } footer: {
                note(tr("根据你的使用历史，在快过期时或切换网络后，在后台慢慢更新。公共域名的使用历史所有网络共用；“DNS 分流”里的内部域名按网络另外保存，只在对应的网络里更新。历史只保存在本机，退出 App 不会丢失；关掉这个开关会全部删除，清空缓存会删除公共的和当前网络的。缓存已满时不再加入新的，只更新已有的。低电量模式下暂停。", "Based on your usage history, entries are updated slowly in the background shortly before they expire or after you change networks. All networks share the history of public domains. Internal domains from DNS Routing are kept separately for each network and updated only there. The history stays on this Mac and survives quitting the app. Turning this off deletes all of it; clearing the cache deletes the shared history and that of the current network. When the cache is full, only existing entries are updated. Paused in Low Power Mode."))
            }
            Section {
                LabeledContent(tr("快照文件", "Snapshot file"), value: Int64(model.usage.fileBytes).formatted(.byteCount(style: .file).locale(model.language.locale)))
                LabeledContent(tr("上游查询 / 失败", "Upstream queries / failures"), value: "\(model.usage.upstreamQueries) / \(model.usage.upstreamFailures)")
                Button(tr("清空当前缓存…", "Clear Current Cache…"), role: .destructive) { confirmsFlush = true }
            }
        }.formStyle(.grouped)
    }

    private var profiles: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(draft.profiles) { Text($0.name.isEmpty ? tr("未命名", "Untitled") : $0.name).tag($0.id) }
                }
                Divider()
                HStack {
                    Button(tr("添加", "Add"), systemImage: "plus") {
                        let profile = WifiProfile(name: tr("新配置 \(draft.profiles.count + 1)", "New Profile \(draft.profiles.count + 1)"), ssid: model.network.ssid ?? "")
                        draft.profiles.append(profile)
                        selection = profile.id
                    }
                    Button(tr("删除", "Remove"), systemImage: "minus") {
                        if let index = draft.profiles.firstIndex(where: { $0.id == selection }) {
                            if draft.fixedProfile == draft.profiles[index].name { draft.fixedProfile = nil }
                            draft.profiles.remove(at: index)
                        }
                    }.disabled(selection == nil)
                    Spacer()
                }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(8)
            }.frame(width: 160)
            Divider()
            Form {
                Picker(tr("使用配置", "Active profile"), selection: $draft.fixedProfile) {
                    Text(tr("自动识别", "Automatic")).tag(String?.none)
                    ForEach(draft.profiles) { Text($0.name).tag(String?.some($0.name)) }
                }
                if let index = draft.profiles.firstIndex(where: { $0.id == selection }) {
                    Section {
                        TextField(tr("名称", "Name"), text: Binding(get: { draft.profiles[safe: index]?.name ?? "" }, set: { name in
                            guard draft.profiles.indices.contains(index) else { return }
                            if draft.fixedProfile == draft.profiles[index].name { draft.fixedProfile = name }
                            draft.profiles[index].name = name
                        }))
                        TextField(tr("Wi-Fi 名称", "Wi-Fi name"), text: field(index, \.ssid))
                        TextField(tr("同时匹配搜索域", "Also match search domain"), text: field(index, \.searchDomain), prompt: Text(tr("可留空", "Optional")))
                        TextField(tr("走网络 DNS 的域名", "Domains using network DNS"), text: list(index, \.domains), prompt: Text(tr("用逗号分隔", "Comma-separated")))
                        TextField(tr("固定 DNS 地址", "Fixed DNS addresses"), text: list(index, \.dnsServers), prompt: Text(tr("留空自动读取", "Automatic if empty")))
                    } footer: {
                        note(tr("域名包含其子域名，且不会发送到公共上游。", "Domains include their subdomains and are never sent to public upstreams."))
                    }
                } else {
                    Text(tr("选择左侧的配置进行编辑", "Select a profile on the left to edit it")).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func number(_ title: String, _ value: Binding<Int>, step: Int = 1, in range: ClosedRange<Int>, seconds: Bool = false) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                numberField(title, value)
                Stepper(title, value: value, in: range, step: step).labelsHidden()
            }
        } label: {
            Text(title)
            if seconds, value.wrappedValue >= 60 {
                Text(Duration.seconds(value.wrappedValue).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide).locale(model.language.locale)))
            }
        }
    }
    private func numberField(_ title: String, _ value: Binding<Int>) -> some View {
        // 逐字更新，避免未按回车时“保存”按钮不可用；范围由保存时校验。
        TextField(title, text: Binding(get: { String(value.wrappedValue) }, set: { value.wrappedValue = Int($0.filter(\.isASCII).filter(\.isNumber)) ?? 0 }))
            .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
            .multilineTextAlignment(.trailing).frame(width: 90)
    }
    private func field(_ index: Int, _ path: WritableKeyPath<WifiProfile, String>) -> Binding<String> {
        Binding(get: { draft.profiles[safe: index]?[keyPath: path] ?? "" }, set: { if draft.profiles.indices.contains(index) { draft.profiles[index][keyPath: path] = $0 } })
    }
    private func servers(_ value: Binding<[String]>) -> Binding<String> {
        Binding(get: { value.wrappedValue.joined(separator: ",") }, set: { value.wrappedValue = Self.items($0) })
    }
    /// 中文逗号同样有效。保留末尾的空项，否则无法输入逗号；保存时再去掉。
    private static func items(_ text: String) -> [String] {
        text.isEmpty ? [] : text.replacingOccurrences(of: "，", with: ",").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    private func list(_ index: Int, _ path: WritableKeyPath<WifiProfile, [String]>) -> Binding<String> {
        Binding(
            get: { draft.profiles[safe: index]?[keyPath: path].joined(separator: ",") ?? "" },
            set: { text in
                guard draft.profiles.indices.contains(index) else { return }
                draft.profiles[index][keyPath: path] = Self.items(text)
            })
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

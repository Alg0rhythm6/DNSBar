import DNSCore
import Localization
import SwiftUI

struct MenuView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @State private var domain = ""
    @State private var result = ""
    @State private var busy = false
    @AppStorage("refreshInterval") private var interval = 2.0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let problem = model.problem { message(problem, icon: "exclamationmark.triangle.fill", tint: .orange) { model.problem = nil } }
            if let notice = model.notice { message(notice, icon: "info.circle.fill", tint: .blue) { model.notice = nil } }
            if model.problem != nil, model.portBusy { oldServiceHint }
            networkSection
            statistics
            lookup
            Divider()
            options
            footer
        }
        .padding(16)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .background(WindowFitter())
        .environment(\.locale, model.language.locale)
        .onChange(of: model.language) { result = "" }
        .task(id: interval) {
            while !Task.isCancelled {
                await model.refreshUsage()
                try? await Task.sleep(for: .seconds(max(1, interval)))
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("接管系统 DNS", "Manage System DNS")).font(.headline)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.takeover == .working { ProgressView().controlSize(.small) }
                Toggle(tr("接管系统 DNS", "Manage System DNS"), isOn: Binding(
                    get: { model.takeover == .on },
                    set: { on in Task { if on { await model.enableTakeover() } else { await model.disableTakeover() } } }
                ))
                .toggleStyle(.switch).labelsHidden().disabled(model.takeover == .working)
            }
            if model.pausedUntil != nil {
                Button(tr("立即恢复", "Resume Now")) { model.endPause() }.controlSize(.small)
            } else if model.takeover == .on {
                Button(tr("暂停 \(AppModel.pauseMinutes) 分钟", "Pause for \(AppModel.pauseMinutes) Minutes")) { model.pause() }
                    .controlSize(.small)
                    .help(tr("公共 Wi-Fi 的登录页打不开时使用。暂停期间所有查询直接交给当前网络的 DNS，到时间自动恢复", "Use this when a public Wi-Fi login page won't open. All queries go straight to the current network's DNS until it resumes automatically"))
            }
            if model.takeover == .needsApproval {
                HStack {
                    Button(tr("打开系统设置…", "Open System Settings…")) { HelperClient.openSystemSettings() }
                    Button(tr("取消", "Cancel")) { Task { await model.disableTakeover() } }
                }
            }
        }
    }

    private var status: String {
        if let until = model.pausedUntil {
            let time = until.formatted(.dateTime.hour().minute().locale(model.language.locale))
            return tr("已暂停，直接使用网络 DNS，\(time) 自动恢复", "Paused, using the network DNS directly. Resumes at \(time)")
        }
        return activeStatus
    }
    private var activeStatus: String {
        switch model.takeover {
        case .on: tr("\(model.config.networkService) 的查询都经过本机", "\(model.config.networkService) queries go through this Mac")
        case .working: tr("正在切换…", "Switching…")
        case .needsApproval: tr("尚未接管。请在“登录项与扩展”中允许 DNSBar 后台运行", "Not enabled yet. Allow DNSBar to run in the background in Login Items & Extensions")
        case .off: model.localRunning ? tr("未接管，仅监听 127.0.0.1:\(String(model.config.localPort))", "Off, only listening on 127.0.0.1:\(String(model.config.localPort))") : tr("未接管，使用系统原来的 DNS", "Off, using the original system DNS")
        }
    }

    private func message(_ text: String, icon: String, tint: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(tr("关闭提示", "Dismiss"), systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private var oldServiceHint: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("如果是旧的 Rust 服务，请在终端卸载它（会保留配置）：", "If it's the old Rust service, uninstall it in Terminal (settings are kept):")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("sudo rust-dns uninstall").font(.caption.monospaced()).textSelection(.enabled)
                Spacer()
                Button(tr("复制", "Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("sudo rust-dns uninstall", forType: .string)
                }.controlSize(.small)
            }
        }
    }

    private var networkSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            row("Wi-Fi", model.network.ssid ?? tr("名称未知", "Unknown name"))
            row(tr("分流配置", "Profile"), model.profileName ?? tr("默认", "Default"))
            row(tr("网络 DNS", "Network DNS"), model.network.dnsServers.isEmpty ? tr("未读取到", "Not found") : model.network.dnsServers.map(\.description).joined(separator: "\n"))
        }
    }

    private var statistics: some View {
        let usage = model.usage
        return VStack(alignment: .leading, spacing: 11) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("").frame(maxWidth: .infinity, alignment: .leading)
                    Text(tr("近 5 分钟", "Last 5 min")).gridColumnAlignment(.trailing)
                    Text(tr("本次启动", "Since launch")).gridColumnAlignment(.trailing)
                }.font(.caption).foregroundStyle(.secondary)
                GridRow { title(tr("查询", "Queries"), "arrow.left.arrow.right", .blue); Text(usage.recent.requests, format: .number); Text(usage.total.requests, format: .number) }
                GridRow { title(tr("命中率", "Hit rate"), "bolt.fill", .orange); Text(percent(usage.recent.hitRate)); Text(percent(usage.total.hitRate)) }
                GridRow { title(tr("平均延迟", "Avg. latency"), "clock", .green); Text(latency(usage.recent)); Text(latency(usage.total)) }
            }
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                title(tr("缓存", "Cache"), "internaldrive", .purple)
                Spacer()
                Text(tr("\((usage.fresh + usage.stale).formatted()) / \(usage.capacity.formatted()) 条", "\((usage.fresh + usage.stale).formatted()) / \(usage.capacity.formatted()) entries")).monospacedDigit()
            }
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var lookup: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(tr("查询域名缓存，例如 example.com", "Look up a cached domain, e.g. example.com"), text: $domain)
                .textFieldStyle(.roundedBorder)
                .onSubmit { run(.show) }
            HStack {
                Button(tr("查看", "Look Up")) { run(.show) }
                Button(tr("刷新", "Refresh")) { run(.refresh) }.disabled(model.pausedUntil != nil)
                Button(tr("清除", "Clear")) { run(.flush) }
                if busy { ProgressView().controlSize(.small) }
            }
            .disabled(busy || domain.trimmingCharacters(in: .whitespaces).isEmpty)
            if !result.isEmpty {
                ScrollView {
                    Text(result).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(120, CGFloat(result.split(separator: "\n").count) * 15 + 18))
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("登录时启动", "Open at login")).foregroundStyle(.secondary)
                Toggle(tr("登录时启动", "Open at login"), isOn: Binding(get: { model.launchesAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            languagePicker
            HStack {
                Text(tr("刷新", "Refresh")).foregroundStyle(.secondary)
                Picker(tr("刷新", "Refresh"), selection: $interval) {
                    ForEach([1.0, 2, 5, 10, 30], id: \.self) { Text(tr("\(Int($0))秒", "\(Int($0))s")).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .help(tr("面板打开时统计数据的刷新间隔", "How often statistics refresh while the panel is open"))
            }
        }
    }

    private var languagePicker: some View {
        HStack {
            Text(tr("语言", "Language")).foregroundStyle(.secondary)
            LanguagePicker(model: model).pickerStyle(.segmented).labelsHidden()
        }
    }

    private func title(_ text: String, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 22)
            Text(text)
        }
    }

    private var footer: some View {
        HStack {
            Button(tr("设置…", "Settings…")) {
                openSettings()
                NSApp.activate()
            }
            Spacer()
            Button(tr("退出", "Quit")) { NSApp.terminate(nil) }
        }
    }

    private func run(_ action: AppModel.CacheAction) {
        guard !busy, !domain.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        busy = true
        Task { result = await model.cache(action, domain); busy = false }
    }
    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
    private func percent(_ value: Double?) -> String { value.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "—" }
    private func latency(_ value: Counters) -> String { value.averageMilliseconds.map { String(format: "%.1f ms", $0) } ?? "—" }
}

struct LanguagePicker: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Picker(tr("语言", "Language"), selection: $model.language) {
            Text(tr("跟随系统", "System")).tag(Language.system)
            Text(verbatim: "中文").tag(Language.chinese)
            Text(verbatim: "English").tag(Language.english)
        }
    }
}

/// 兜底：正常情况由系统带动画地调整面板大小；动画结束后高度仍不符时才修正，避免留下空白。
private struct WindowFitter: NSViewRepresentable {
    final class FittingView: NSView {
        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            fit()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            fit()
        }
        private var pending: DispatchWorkItem?
        private func fit() {
            pending?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, let window, bounds.height > 100 else { return }
                let height = window.frameRect(forContentRect: NSRect(origin: .zero, size: bounds.size)).height
                guard abs(window.frame.height - height) > 1 else { return }
                var frame = window.frame
                frame.origin.y = frame.maxY - height
                frame.size.height = height
                window.setFrame(frame, display: true, animate: window.isVisible)
            }
            pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
        }
    }
    func makeNSView(context: Context) -> FittingView { FittingView() }
    func updateNSView(_ view: FittingView, context: Context) {}
}

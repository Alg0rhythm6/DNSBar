import AppKit
import Localization
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = MainActor.assumeIsolated { AppModel() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 两个实例会争用端口、缓存文件和接管状态，只保留先启动的那个。
        let me = NSRunningApplication.current
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: me.bundleIdentifier ?? "")
            .first(where: { $0 != me && !$0.isTerminated }) {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = tr("DNSBar 已在运行", "DNSBar Is Already Running")
            alert.informativeText = tr("请先从菜单栏退出正在运行的 DNSBar，再打开这一份。\n\n正在运行：\(other.bundleURL?.path ?? "未知位置")", "Quit the running DNSBar from the menu bar before opening this copy.\n\nRunning: \(other.bundleURL?.path ?? "unknown location")")
            alert.runModal()
            exit(0)
        }
        MainActor.assumeIsolated { model.start() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            while await !model.shutdown() {
                NSApp.activate()
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = tr("未能恢复系统 DNS", "Couldn't Restore the System DNS")
                alert.informativeText = tr("现在退出可能会导致这台 Mac 无法上网。\n\n\(model.problem ?? "")", "Quitting now may leave this Mac unable to reach the internet.\n\n\(model.problem ?? "")")
                alert.addButton(withTitle: tr("重试", "Try Again"))
                alert.addButton(withTitle: tr("取消退出", "Don't Quit"))
                alert.addButton(withTitle: tr("仍然退出", "Quit Anyway"))
                switch alert.runModal() {
                case .alertFirstButtonReturn: continue
                case .alertThirdButtonReturn: _ = await model.shutdown(force: true)
                default: return sender.reply(toApplicationShouldTerminate: false)
                }
                break
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct DNSBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: delegate.model)
        } label: {
            MenuIcon(model: delegate.model)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(model: delegate.model) }
    }
}

struct MenuIcon: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Group {
            if model.problem != nil { Image(systemName: "exclamationmark.shield") }
            else { Image(nsImage: model.takeover == .on && model.pausedUntil == nil ? Brand.activeMenuIcon : Brand.idleMenuIcon) }
        }
        .accessibilityLabel(model.problem != nil ? tr("DNSBar，有问题需要处理", "DNSBar, needs attention") : model.pausedUntil != nil ? tr("DNSBar，已暂停", "DNSBar, paused") : model.takeover == .on ? tr("DNSBar，已接管", "DNSBar, managing system DNS") : tr("DNSBar，未接管", "DNSBar, not managing system DNS"))
    }
}

import Foundation
import os

public enum Language: String, CaseIterable, Sendable {
    case system, chinese = "zh-Hans", english = "en"

    private static let selected = OSAllocatedUnfairLock(initialState: Language.system)
    /// 当前进程使用的语言，可在任意线程读写。
    public static var current: Language {
        get { selected.withLock { $0 } }
        set { selected.withLock { $0 = newValue } }
    }

    /// 实际显示的语言。系统首选语言不是中文时一律用英文。
    public func resolved(preferred: [String] = Locale.preferredLanguages) -> Language {
        self != .system ? self : preferred.first?.hasPrefix("zh") == true ? .chinese : .english
    }
    public var locale: Locale { Locale(identifier: resolved() == .chinese ? "zh_CN" : "en_US") }
}

/// 中英文写在一起，缺少任何一种都无法编译。
public func tr(_ chinese: @autoclosure () -> String, _ english: @autoclosure () -> String) -> String {
    Language.current.resolved() == .chinese ? chinese() : english()
}
public func plural(_ count: Int, _ one: String, _ many: String) -> String { "\(count) \(count == 1 ? one : many)" }

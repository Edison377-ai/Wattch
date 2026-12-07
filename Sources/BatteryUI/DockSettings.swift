import AppKit
import SwiftUI

/// 控制 Dock 图标是否显示，设置持久化到 UserDefaults。
///
/// 这里只负责「状态 + 持久化」。真正切换 `NSApplication.activationPolicy` 的动作
/// 交给 AppDelegate —— 因为切换策略会让应用短暂失活，必须同时处理面板（NSPopover）
/// 不能被系统收走的问题，而那是 UI 外壳的职责。
public final class DockSettings: ObservableObject {
    public static let shared = DockSettings()

    /// 开关变化（含右键菜单里的切换）。
    public static let didChange = Notification.Name("BatteryPower.dockVisibilityDidChange")

    private let storageKey = "BatteryPower.showInDock"

    @Published public var showInDock: Bool {
        didSet {
            guard showInDock != oldValue else { return }
            UserDefaults.standard.set(showInDock, forKey: storageKey)
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }

    private init() {
        if let stored = UserDefaults.standard.object(forKey: "BatteryPower.showInDock") as? Bool {
            showInDock = stored
        } else {
            showInDock = true
        }
    }
}

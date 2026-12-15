import AppKit
import BatteryUI
import IOKit.ps
import ObjectiveC
import SwiftUI

// MARK: - 入口（纯 AppKit，避免 SwiftUI Settings scene 弹出空白窗口）
@main
struct WattchMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

// MARK: - 自定义状态栏按钮：明确区分左键 / 右键
// NSStatusBarButton 上挂 NSClickGestureRecognizer 会吞掉左键事件，
// 而设置 button.menu 会让左键行为依 macOS 版本变化。子类化重写 mouseDown
// 是最可靠的方式：左键开面板、右键弹菜单，完全由代码控制。
final class BatteryStatusBarButton: NSStatusBarButton {
    static var onMouseDown: ((_ isRight: Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let isRight = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
        BatteryStatusBarButton.onMouseDown?(isRight)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = PowerStore()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    /// 观察宿主控制器的理想尺寸，让弹窗高度跟随内容（主页 ≈600、设置页更矮）。
    private var contentSizeObservation: NSKeyValueObservation?
    private var statusMenu: NSMenu?
    /// 右键菜单里需要回写勾选状态的项（风格变了 / Dock 开关变了之后菜单不会自动刷新）。
    private var dockMenuItem: NSMenuItem?
    private var styleMenuItems: [MenuBarStyle: NSMenuItem] = [:]
    private var updateMenuItem: NSMenuItem?
    /// 面板展开时的功率刷新间隔。PSTR 源头约 1 秒更新一次，与它对齐即可。
    private static let powerRefreshInterval: TimeInterval = 1.0
    private var percentTimer: Timer?
    private var powerTimer: Timer?
    /// 插拔电源后的短时补采定时器。
    private var settlingTimer: Timer?
    private var settlingTicks = 0
    private var powerSourceRunLoopSource: CFRunLoopSource?
    /// 管理员授权期间被替换的 popover 行为，用于事后恢复。
    private var pinnedPopoverBehavior: NSPopover.Behavior?
    /// 上一次绘制菜单栏时的状态签名：完全相同就跳过重建 NSImage。
    private var lastMenuBarSignature: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 应用持久化的 Dock 图标设置（关闭时为 accessory，不占 Dock）。
        applyDockPolicy(showInDock: DockSettings.shared.showInDock)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            // isa-swizzling：把系统创建的按钮替换为自定义子类（子类无新增存储属性，安全）。
            object_setClass(button, BatteryStatusBarButton.self)
        }
        statusItem = item
        buildStatusMenu()
        BatteryStatusBarButton.onMouseDown = { [weak self] isRight in
            guard let self else { return }
            if isRight {
                self.showStatusMenu()
            } else {
                self.togglePopover()
            }
        }
        updateMenuBar()

        // 设置界面切换图标样式后，立即重绘菜单栏。
        NotificationCenter.default.addObserver(
            forName: .batteryPowerStyleDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateMenuBar() }
        }

        // 低电量模式（省电模式）开关时立即换色。
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateMenuBar() }
        }

        // 插拔充电器：先同步读 powerd 的电源类型（即时），图标立刻换色；
        // 再做一次完整采样，并在随后两秒内补采几次，让功率数字尽快跟上。
        NotificationCenter.default.addObserver(
            forName: .batteryPowerPowerSourceDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.store.refreshPowerSource()
                self.updateMenuBar()
                self.store.refreshPower()
                self.updateMenuBar()
                self.schedulePowerSettlingBurst()
                // 开启了「仅电池时省电」就按新电源状态立即应用一次：
                // 拔掉→开、插上→关。延迟半秒，等 powerd 把电源类型稳定下来。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    LowPowerModeController.shared.applyFollowedState()
                }
            }
        }
        startPowerSourceMonitor()

        // 切换低电量模式会弹出管理员授权框，期间临时把面板改为常驻，避免它被授权框顶掉。
        NotificationCenter.default.addObserver(
            forName: .batteryPowerAuthorizationWillShow,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let popover = self.popover else { return }
                self.pinnedPopoverBehavior = popover.behavior
                popover.behavior = .applicationDefined
            }
        }
        NotificationCenter.default.addObserver(
            forName: .batteryPowerAuthorizationDidHide,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let popover = self.popover else { return }
                popover.behavior = self.pinnedPopoverBehavior ?? .transient
                self.pinnedPopoverBehavior = nil
            }
        }

        // Dock 图标开关（设置页与右键菜单共用同一条通知）。
        NotificationCenter.default.addObserver(
            forName: DockSettings.didChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.applyDockPolicy(showInDock: DockSettings.shared.showInDock)
                self.dockMenuItem?.state = DockSettings.shared.showInDock ? .on : .off
            }
        }

        let panel = NSPopover()
        panel.contentSize = NSSize(width: 330, height: 600)
        panel.behavior = .transient
        panel.animates = true
        let hosting = NSHostingController(rootView: ContentView(store: store))
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentViewController = hosting
        panel.delegate = self
        popover = panel

        // 弹窗尺寸跟着内容走：设置页只有三四张卡片，比主页矮一大截。
        // 固定 600 高会让设置页下方留出一大片空白。让宿主控制器按 SwiftUI 内容
        // 算出理想尺寸（主页/设置页各算各的），再同步给弹窗，切换时自然收放。
        hosting.sizingOptions = .preferredContentSize
        contentSizeObservation = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, change in
            guard let size = change.newValue, size.width > 1, size.height > 1 else { return }
            Task { @MainActor in self?.applyContentSize(size) }
        }

        startPercentTimer()
        UpdateChecker.shared.startAutoCheck()

        // 开机/重启后按当前电源纠正一次：
        // 低电量模式是持久设置，上次在电池上开的会带过来，接着电源启动时应当关掉。
        LowPowerModeController.shared.applyFollowedState(force: true)

        // 仅供本地量测：`WATTCH_OPEN_PANEL=1` 启动后自动展开面板，
        // 这样可以用 ps / sample 对比「面板收起 vs 展开」两态的 CPU 占用。
        if ProcessInfo.processInfo.environment["WATTCH_OPEN_PANEL"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.showPopover()
            }
        }
    }

    /// 把内容理想尺寸同步给弹窗；宽度固定 330（内容里已定死），只跟随高度变化。
    /// 变化小于半个点时不设置，避免与 SwiftUI 的布局形成来回抖动。
    private func applyContentSize(_ size: NSSize) {
        guard let popover else { return }
        let target = NSSize(width: 330, height: size.height.rounded(.up))
        guard abs(popover.contentSize.height - target.height) > 0.5 else { return }
        popover.contentSize = target
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPercentTimer()
        stopPowerTimer()
        settlingTimer?.invalidate()
        settlingTimer = nil
    }

    // 点击 Dock 图标时重新打开面板。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let popover, !popover.isShown else { return true }
        showPopover()
        return true
    }

    // MARK: - Popover

    private func showPopover() {
        guard let popover, let button = statusItem?.button else { return }
        PanelVisibility.shared.setVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        store.refreshAll()
        LowPowerModeController.shared.refreshState()
        updateMenuBar()
        // 面板展开期间由 1 秒定时器负责采样，5 秒定时器可以停掉，避免重复读 IOKit。
        stopPercentTimer()
        startPowerTimer()
        // 量测/截图时（WATTCH_OPEN_PANEL）把面板钉住，否则失焦就会自动收起，量不到真实开销。
        if ProcessInfo.processInfo.environment["WATTCH_OPEN_PANEL"] != nil {
            popover.behavior = .applicationDefined
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func togglePopover() {
        guard let popover else { return }
        if popover.isShown {
            popover.close()
            return
        }
        showPopover()
    }

    // MARK: - Dock 图标显隐

    /// 切换 `NSApplication.ActivationPolicy`。
    ///
    /// 这里有两个必须同时处理的坑：
    /// 1. 切到 `.accessory` 会让应用立刻失活，`transient` 面板会被系统顺手收走 ——
    ///    表现就是「关掉 Dock 图标，面板跟着消失」。所以切换期间把面板行为临时钉成
    ///    `.applicationDefined`，切完再激活一次，把键盘焦点还给面板。
    /// 2. 切到 `.regular` 时只改策略，Dock 磁贴不会立刻出现（要等应用下一次活跃），
    ///    表现就是「打开开关，Dock 里没有图标」。所以切换后主动 `activate` 一次。
    private func applyDockPolicy(showInDock: Bool) {
        let target: NSApplication.ActivationPolicy = showInDock ? .regular : .accessory
        guard NSApp.activationPolicy() != target else { return }

        let panelShown = popover?.isShown == true
        let originalBehavior = popover?.behavior
        if panelShown {
            popover?.behavior = .applicationDefined
        }

        NSApp.setActivationPolicy(target)

        // 放到下一轮 runloop：策略刚生效时 Dock 还没重建磁贴，同步激活会被吞掉。
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            guard let self, panelShown, let popover = self.popover else { return }
            // 重新拿回键盘焦点；不重新 show，避免面板闪一下。
            popover.contentViewController?.view.window?.makeKey()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                popover.behavior = originalBehavior ?? .transient
            }
        }
    }

    // MARK: - Menu bar

    private func updateMenuBar() {
        guard let button = statusItem?.button else { return }
        // 闪电只表示「接着电源」：插上适配器就画，拔掉才消失。
        // 之前用 effectiveCharging（真正在灌电流），到上限停充时就没有闪电，
        // 看起来像没插上电；这里改成电源接入状态，语义更贴用户直觉。
        let onPower = store.isOnACPower
        let charging = store.snapshot?.effectiveCharging == true
        // 颜色只看「适配器接没接上」（powerd 的即时状态），不看是否正在充电：
        // 插上充电器后要等 SMC 开始灌电流，`IsCharging` 才会翻转，那有几秒空窗。
        let tint = MenuBarTint.resolve(
            onPower: store.isOnACPower,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        let suffix = tint.accessibilitySuffix(charging: charging)
        let percent = store.percent
        let style = MenuBarPreferences.shared.style

        // 充电状态也要进签名：插拔电源时电量往往没变，不带这一项图标就不会重画，
        // 闪电会一直挂在上面（之前就是这个症状）。
        let signature = "\(style.rawValue)|\(percent)|\(tint)|\(onPower)"
        guard signature != lastMenuBarSignature else { return }
        lastMenuBarSignature = signature

        switch style {
        case .inside:
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.image = MenuBarIconFactory.batteryWithInnerNumber(
                percent: percent,
                tint: tint,
                showsBolt: onPower
            )
        case .outside:
            button.title = "\(percent)%"
            button.attributedTitle = NSAttributedString(string: "\(percent)%")
            button.image = MenuBarIconFactory.symbolImage(
                named: batterySymbol,
                tint: tint,
                accessibility: "电池电量 \(percent)%\(suffix)"
            )
            button.imagePosition = .imageLeft
        case .numberOnly:
            button.image = nil
            button.title = "\(percent)%"
            // 只显示数字时没有图标，直接把数字本身着色，保证状态依然可见。
            if let color = tint.color {
                button.attributedTitle = NSAttributedString(
                    string: "\(percent)%",
                    attributes: [
                        .foregroundColor: color,
                        .font: NSFont.systemFont(ofSize: 13, weight: .regular)
                    ]
                )
            } else {
                button.attributedTitle = NSAttributedString(string: "\(percent)%")
            }
        }
    }

    /// 无快照（启动瞬间）时按电量给一个兜底图标；有快照时直接用快照自带的符号，避免两处分档逻辑。
    /// 外侧样式的 SF Symbol：接电源时带闪电，与内嵌图标保持一致。
    private var batterySymbol: String {
        if store.isOnACPower { return "battery.100percent.bolt" }
        switch store.percent {
        case 0..<20:  return "battery.0percent"
        case 20..<40: return "battery.25percent"
        case 40..<60: return "battery.50percent"
        case 60..<80: return "battery.75percent"
        default:      return "battery.100percent"
        }
    }

    // MARK: - Status bar menu (right click)

    private func buildStatusMenu() {
        let menu = NSMenu()

        let styleItem = NSMenuItem(title: "图标样式", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for style in MenuBarStyle.allCases {
            let item = NSMenuItem(title: style.rawValue, action: #selector(selectStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style
            item.state = (style == MenuBarPreferences.shared.style) ? .on : .off
            styleMenuItems[style] = item
            submenu.addItem(item)
        }
        styleItem.submenu = submenu
        menu.addItem(styleItem)

        menu.addItem(NSMenuItem.separator())

        let dockItem = NSMenuItem(
            title: "在 Dock 栏显示图标",
            action: #selector(toggleDockFromMenu(_:)),
            keyEquivalent: ""
        )
        dockItem.target = self
        dockItem.state = DockSettings.shared.showInDock ? .on : .off
        dockMenuItem = dockItem
        menu.addItem(dockItem)

        menu.addItem(NSMenuItem.separator())

        let updateItem = NSMenuItem(
            title: updateMenuTitle,
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        menu.addItem(updateItem)
        updateMenuItem = updateItem

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusMenu = menu
    }

    private func showStatusMenu() {
        guard let menu = statusMenu, let button = statusItem?.button else { return }
        // 菜单是常驻对象，设置页/面板里改过的状态不会自动同步，弹出前先对齐一次。
        let currentStyle = MenuBarPreferences.shared.style
        for (style, item) in styleMenuItems {
            item.state = (style == currentStyle) ? .on : .off
        }
        dockMenuItem?.state = DockSettings.shared.showInDock ? .on : .off
        updateMenuItem?.title = updateMenuTitle
        // 把菜单第一项对准按钮底部，菜单自然向下展开；传入 nil 会用左上角对齐
        // 而 button.bounds.height 会把它顶到屏幕外，导致菜单被截断。
        menu.popUp(positioning: menu.items.first, at: NSPoint(x: 0, y: 0), in: button)
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let style = sender.representedObject as? MenuBarStyle else { return }
        MenuBarPreferences.shared.style = style
        updateMenuBar()
        buildStatusMenu()
    }

    @objc private func toggleDockFromMenu(_ sender: NSMenuItem) {
        DockSettings.shared.showInDock.toggle()
        sender.state = DockSettings.shared.showInDock ? .on : .off
    }

    @objc private func checkForUpdates() {
        Task { @MainActor in
            await UpdateChecker.shared.check(interactive: true)
        }
    }

    /// 菜单项标题随更新状态变化：有新版时直接写进菜单，不额外弹窗打扰。
    private var updateMenuTitle: String {
        switch UpdateChecker.shared.status {
        case let .available(version):
            return "安装新版本 \(version)…"
        case .checking:
            return "正在检查更新…"
        case .downloading, .installing:
            return "正在安装更新…"
        default:
            return "检查更新…"
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Timers

    /// 监听系统电源状态（插拔充电器），把变化转成 App 内通知。
    private func startPowerSourceMonitor() {
        guard powerSourceRunLoopSource == nil else { return }
        let callback: IOPowerSourceCallbackType = { _ in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .batteryPowerPowerSourceDidChange, object: nil)
            }
        }
        guard let source = IOPSNotificationCreateRunLoopSource(callback, nil)?.takeRetainedValue() else {
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSourceRunLoopSource = source
    }

    /// 插拔电源后的短时补采：系统的功率遥测要过几秒才稳定，
    /// 在随后约 2 秒内每 0.4 秒补采一次，让面板上的瓦数尽快收敛到真实值。
    /// 面板展开时本来就有 1 秒的采样，无需重复。
    private func schedulePowerSettlingBurst() {
        settlingTimer?.invalidate()
        settlingTicks = 0
        guard popover?.isShown != true else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                self.settlingTicks += 1
                self.store.refreshPower()
                self.updateMenuBar()
                if self.settlingTicks >= 5 {
                    timer.invalidate()
                    self.settlingTimer = nil
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        settlingTimer = timer
    }

    private func startPercentTimer() {
        stopPercentTimer()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.store.refreshPercent()
                self?.updateMenuBar()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        percentTimer = timer
    }

    private func stopPercentTimer() {
        percentTimer?.invalidate()
        percentTimer = nil
    }

    private func startPowerTimer() {
        stopPowerTimer()
        let timer = Timer(timeInterval: Self.powerRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.store.refreshPower()
                self?.updateMenuBar()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        powerTimer = timer
    }

    private func stopPowerTimer() {
        powerTimer?.invalidate()
        powerTimer = nil
    }
}

// MARK: - NSPopoverDelegate

extension AppDelegate: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        PanelVisibility.shared.setVisible(false)
        // 授权框异常退出时可能没收到「已消失」通知，这里兜底还原，否则面板从此不自动收起。
        if let original = pinnedPopoverBehavior {
            popover?.behavior = original
            pinnedPopoverBehavior = nil
        }
        stopPowerTimer()
        startPercentTimer()
    }
}

import AppKit
import BatteryCore
import BatteryUI
import SwiftUI




// `--store-trace`：不弹窗，直接走 App 的 PowerStore 采样链路，验证真实刷新节奏。
if CommandLine.arguments.contains("--store-trace") {
    Task { @MainActor in
        let store = PowerStore()
        for index in 0..<12 {
            store.refreshPower()
            let display = store.displaySnapshot
            print(String(
                format: "%02d 系统=%5.1fW 充电器=%5.1fW 电池=%5.1fW",
                index,
                display?.systemPowerWatts ?? -1,
                display?.chargerTotalWatts ?? -1,
                display?.batteryDischargingWatts ?? display?.batteryChargingWatts ?? -1
            ))
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        exit(0)
    }
    RunLoop.main.run()
}

/// 离屏 ImageRenderer 无法合成液态玻璃（macOS 26+），因此改用真实窗口渲染并截图。
/// 用法：直接运行，等待约 1.5 秒后自动截图到 /tmp/batterypower_preview.png 并退出。
final class PreviewDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = PowerStore()
        let env = ProcessInfo.processInfo.environment
        let showSettings = env["BP_PREVIEW_SETTINGS"] != nil
        // 预览场景：assist = 充电器功率不足、电池同时放电；battery = 纯电池供电。
        if let scenario = env["BP_PREVIEW_SCENARIO"] {
            store.applyPreviewSnapshot(makeSnapshot(scenario))
        }
        // 预览开关点亮后的琥珀色样式（不触碰真实系统设置）。
        if env["BP_PREVIEW_LOWPOWER"] != nil {
            LowPowerModeController.shared.applyPreviewState(enabled: true)
        }
        let hosting = NSHostingController(rootView: ContentView(store: store, showSettings: showSettings))
        // 窗口尺寸跟随内容：主页与设置页高度不同，固定窗口会在下方留出空白，
        // 截出来的图也就不准了。
        hosting.sizingOptions = .preferredContentSize
        let win = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 330, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "wattch · 玻璃预览"
        win.contentViewController = hosting
        win.layoutIfNeeded()
        if hosting.preferredContentSize.height > 1 {
            win.setContentSize(NSSize(width: 330, height: hosting.preferredContentSize.height))
        }
        win.level = .floating
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let windowNumber = win.windowNumber as Int? else { exit(1) }
            if let cgImage = CGWindowListCreateImage(
                CGRect.null,
                .optionIncludingWindow,
                UInt32(windowNumber),
                [.boundsIgnoreFraming, .bestResolution]
            ) {
                let bitmap = NSBitmapImageRep(cgImage: cgImage)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/batterypower_preview.png"))
                    print("WROTE /tmp/batterypower_preview.png")
                }
            }
            exit(0)
        }
    }

    /// 构造指定场景的假数据，用于验证不同供电状态下的布局。
    private func makeSnapshot(_ scenario: String) -> BatterySnapshot {
        switch scenario {
        case "assist":
            // 充电器 30 W 不足，系统 45 W，电池补 15 W。
            return BatterySnapshot(
                percent: 62, cycleCount: 103, designCapacity: 8694, fullChargeCapacity: 7868,
                remainingCapacity: 4880, voltage: 12000, instantAmperage: -1250,
                isCharging: false, externalConnected: true,
                systemLoadMilliwatts: 45_000, systemPowerInMilliwatts: 30_000,
                batteryTelemetryMilliwatts: -15_000, adapterInputMilliwatts: 30_000,
                adapterWatts: 30, adapterDescription: "Preview", minutesToEmpty: 180, minutesToFull: 65535,
                batteryTemperatureCelsius: 33.6
            )
        default:
            // 纯电池供电：系统 22 W 全部来自电池。
            return BatterySnapshot(
                percent: 62, cycleCount: 103, designCapacity: 8694, fullChargeCapacity: 7868,
                remainingCapacity: 4880, voltage: 12000, instantAmperage: -1830,
                isCharging: false, externalConnected: false,
                systemLoadMilliwatts: 22_000, systemPowerInMilliwatts: 0,
                batteryTelemetryMilliwatts: -22_000, adapterInputMilliwatts: 0,
                adapterWatts: 0, adapterDescription: nil, minutesToEmpty: 210, minutesToFull: 65535,
                batteryTemperatureCelsius: 29.4
            )
        }
    }
}

let app = NSApplication.shared
let delegate = PreviewDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

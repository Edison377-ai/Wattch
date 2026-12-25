import AppKit
import BatteryCore
import BatteryUI
import SwiftUI




// `--icon-big`：把单个图标放大 8 倍，检查描边、填充与数字镂空的接缝。
if CommandLine.arguments.contains("--icon-big") {
    let percents = [100, 88, 62, 12]
    let scale: CGFloat = 8
    let icon = NSSize(width: 31 * scale, height: 18 * scale)
    let size = NSSize(width: icon.width, height: icon.height * CGFloat(percents.count))
    let sheet = NSImage(size: size)
    sheet.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    for (index, percent) in percents.enumerated() {
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            let image = MenuBarIconFactory.batteryWithInnerNumber(percent: percent, tint: .normal, showsBolt: true)
            image.draw(in: NSRect(
                x: 0,
                y: size.height - CGFloat(index + 1) * icon.height,
                width: icon.width,
                height: icon.height
            ))
        }
    }
    sheet.unlockFocus()
    if let tiff = sheet.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "/tmp/wattch_icon_big.png"))
        print("WROTE /tmp/wattch_icon_big.png")
    }
    exit(0)
}

// `--icon-sheet`：把「数字在电池内」的菜单栏图标按不同电量、明暗背景拼成对照图。
// 用于检查外框比例、填充宽度、数字大小与镂空效果，不弹窗口。
if CommandLine.arguments.contains("--icon-sheet") {
    let percents = [100, 88, 62, 35, 12, 3]
    let tintStates: [(String, MenuBarTint)] = [
        ("normal", .normal), ("onPower", .onPower), ("lowPower", .lowPower)
    ]
    let cell = NSSize(width: 76, height: 40)
    let size = NSSize(
        width: cell.width * CGFloat(percents.count),
        height: cell.height * CGFloat(tintStates.count) * 2
    )
    let sheet = NSImage(size: size)
    sheet.lockFocus()
    // 上半区浅色菜单栏底，下半区深色，检查 template 图在两种外观下的可读性。
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: size.width, height: size.height / 2).fill()
    NSColor(white: 0.08, alpha: 1).setFill()
    NSRect(x: 0, y: size.height / 2, width: size.width, height: size.height / 2).fill()

    for (row, state) in tintStates.enumerated() {
        for (column, percent) in percents.enumerated() {
            for (half, appearanceName) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
                let originY = CGFloat(row) * cell.height + (half == 0 ? 0 : size.height / 2)
                let box = NSRect(
                    x: CGFloat(column) * cell.width,
                    y: originY,
                    width: cell.width,
                    height: cell.height
                )
                NSAppearance(named: appearanceName)?.performAsCurrentDrawingAppearance {
                    // 左半边画图标本体，右半边留空，方便对比宽度。
                    let icon = MenuBarIconFactory.batteryWithInnerNumber(percent: percent, tint: state.1, showsBolt: true)
                    icon.draw(in: box.insetBy(dx: 10, dy: 10))
                }
            }
        }
    }
    sheet.unlockFocus()

    guard let tiff = sheet.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        print("ICON_SHEET_FAILED")
        exit(1)
    }
    try? png.write(to: URL(fileURLWithPath: "/tmp/wattch_icons.png"))
    print("WROTE /tmp/wattch_icons.png")
    exit(0)
}

// `--icon-charge-states`：上排「充电中」（带闪电）、下排「未充电」（无闪电），
// 用于确认闪电只在充电时出现，且去掉闪电后数字仍然居中。
if CommandLine.arguments.contains("--icon-charge-states") {
    let percents = [100, 88, 62, 12]
    let scale: CGFloat = 8
    let cell = NSSize(width: 40 * scale, height: 22 * scale)
    let size = NSSize(width: cell.width * CGFloat(percents.count), height: cell.height * 2)
    let sheet = NSImage(size: size)
    sheet.lockFocus()
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    for (row, charging) in [true, false].enumerated() {
        for (column, percent) in percents.enumerated() {
            NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
                let icon = MenuBarIconFactory.batteryWithInnerNumber(
                    percent: percent, tint: .normal, showsBolt: charging
                )
                icon.draw(in: NSRect(
                    x: CGFloat(column) * cell.width + 12,
                    y: size.height - CGFloat(row + 1) * cell.height + 12,
                    width: icon.size.width * scale,
                    height: icon.size.height * scale
                ))
            }
        }
    }
    sheet.unlockFocus()
    if let tiff = sheet.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "/tmp/wattch_charge_states.png"))
        print("WROTE /tmp/wattch_charge_states.png")
    }
    exit(0)
}

// `--lpm-cases`：校验「仅电池时省电」的跟随判定，不插拔电源、不写系统设置。
if CommandLine.arguments.contains("--lpm-cases") {
    typealias Scope = LowPowerModeController.Scope
    var failures = 0

    func check(_ name: String, _ cond: Bool) {
        if !cond { failures += 1 }
        print("\(cond ? "OK  " : "FAIL") \(name)")
    }

    // 目标值映射：接电源一律关；用电池按用户选择。
    check("接电源 → 关（电池档目标为开）",
          LowPowerModeController.followTarget(onAC: true, onBattery: true) == false)
    check("接电源 → 关（电池档目标为关）",
          LowPowerModeController.followTarget(onAC: true, onBattery: false) == false)
    check("用电池 → 开（默认）",
          LowPowerModeController.followTarget(onAC: false, onBattery: true) == true)
    check("用电池 → 关（用户选关）",
          LowPowerModeController.followTarget(onAC: false, onBattery: false) == false)

    // 档位映射：绝不能落到 -a（那会把两档写成同一个值，正是用户遇到的老毛病）。
    check("电池档用 -b", Scope.battery.flag == "-b")
    check("电源档用 -c", Scope.ac.flag == "-c")

    // 电池档解析：关闭后要读准这一项，才能判断「是否还需要把 1 清成 0」。
    let sampleOn = """
    Battery Power:
     Sleep On Power Button 1
     lowpowermode         1
     standby              1
    AC Power:
     Sleep On Power Button 1
     lowpowermode         0
     standby              1
    """
    let sampleOff = """
    Battery Power:
     Sleep On Power Button 1
     lowpowermode         0
    AC Power:
     Sleep On Power Button 1
     lowpowermode         1
    """
    check("读电池档=1", LowPowerModeController.parseBatteryScopeEnabled(sampleOn) == true)
    check("读电池档=0", LowPowerModeController.parseBatteryScopeEnabled(sampleOff) == false)
    // 电源档为 1、电池档为 0 时绝不能误读成「还开着」——那会多做一次无谓写入。
    check("不被电源档串读", LowPowerModeController.parseBatteryScopeEnabled(sampleOff) == false)
    check("空输入按关处理", LowPowerModeController.parseBatteryScopeEnabled("") == false)

    print(failures == 0 ? "全部通过" : "有 \(failures) 项不符合预期")
    exit(failures == 0 ? 0 : 1)
}

// `--update-parse-cases`：校验网页端回退的解析。API 配额用尽时（403）只能靠它，
// 解析错了会下到错的包或拿不到摘要，所以逐项固定住。
if CommandLine.arguments.contains("--update-parse-cases") {
    var failures = 0
    func check(_ name: String, _ cond: Bool) {
        if !cond { failures += 1 }
        print("\(cond ? "OK  " : "FAIL") \(name)")
    }

    // 跳转目标：/releases/latest → /releases/tag/v1.9
    check("从 tag 页地址取版本",
          UpdateChecker.tagFromReleaseURL(URL(string: "https://github.com/o/r/releases/tag/v1.9")!) == "v1.9")
    check("带 query 也能取",
          UpdateChecker.tagFromReleaseURL(URL(string: "https://github.com/o/r/releases/tag/v2.0?x=1")!) == "v2.0")
    check("不是 tag 页则取不到",
          UpdateChecker.tagFromReleaseURL(URL(string: "https://github.com/o/r/releases")!) == nil)
    check("空 tag 取不到",
          UpdateChecker.tagFromReleaseURL(URL(string: "https://github.com/o/r/releases/tag/")!) == nil)

    // 附件页：结构取真实页面（必须是 <li 分块、text-bold 包文件名、
    // clipboard-copy 带 sha256），否则解析出来的是源码包而不是 dmg。
    let assetsHTML = """
    <ul><li data-view-component="true" class="Box-row">
    <a href="/o/r/releases/download/v1.9/Wattch-1.9.dmg" rel="nofollow">
    <span class="text-bold">Wattch-1.9.dmg</span></a>
    <clipboard-copy value="sha256:4fdc4e626f1f7f1683165b6f55a727cfdeffcd77d95448e91584906d26586c99"
    </clipboard-copy></li>
    <li><a href="/o/r/archive/refs/tags/v1.9.zip"><span class="text-bold">Source code</span> (zip)</a></li>
    </ul>
    """
    if let asset = UpdateChecker.parseAsset(fromHTML: assetsHTML) {
        check("取到 dmg 文件名", asset.name == "Wattch-1.9.dmg")
        check("取到下载地址",
              asset.url.absoluteString == "https://github.com/o/r/releases/download/v1.9/Wattch-1.9.dmg")
        check("取到 sha256 摘要",
              asset.digest == "sha256:4fdc4e626f1f7f1683165b6f55a727cfdeffcd77d95448e91584906d26586c99")
    } else {
        check("能从附件页解析出 dmg", false)
        check("取到下载地址", false)
        check("取到 sha256 摘要", false)
    }

    // 只有源码包时不能硬凑出一个包来。
    let sourceOnly = """
    <li><a href="/o/r/archive/refs/tags/v1.9.zip">
    <span class="text-bold">Source code</span> (zip)</a></li>
    """
    check("只有源码包时不误取", UpdateChecker.parseAsset(fromHTML: sourceOnly) == nil)
    check("空页面不误取", UpdateChecker.parseAsset(fromHTML: "") == nil)
    // 摘要缺失时仍返回包信息（由挂载后的版本号+BundleID 兜底校验），不能当成解析失败。
    let noDigest = """
    <li><a href="/o/r/releases/download/v1.9/Wattch-1.9.dmg">
    <span class="text-bold">Wattch-1.9.dmg</span></a></li>
    """
    if let asset = UpdateChecker.parseAsset(fromHTML: noDigest) {
        check("无摘要仍可取包", asset.name == "Wattch-1.9.dmg" && asset.digest == nil)
    } else {
        check("无摘要仍可取包", false)
    }

    print(failures == 0 ? "全部通过" : "有 \(failures) 项不符合预期")
    exit(failures == 0 ? 0 : 1)
}
// `--history-cases`：校验电量曲线的采样合并、取窗、纵轴范围与时间文案。
if CommandLine.arguments.contains("--history-cases") {
    var failures = 0
    func check(_ name: String, _ cond: Bool) {
        if !cond { failures += 1 }
        print("\(cond ? "OK  " : "FAIL") \(name)")
    }

    typealias Sample = ChargeHistorySample
    let t0: TimeInterval = 1_800_000_000

    // 采样合并
    let first = ChargeHistory.updated([], percent: 62, at: t0)
    check("首点记录", first.count == 1 && first[0].percent == 62)
    let same = ChargeHistory.updated(first, percent: 62, at: t0 + 60)
    check("同值未到心跳不追加", same.count == 1)
    let heart = ChargeHistory.updated(first, percent: 62, at: t0 + ChargeHistory.heartbeat)
    check("同值到心跳补点", heart.count == 2)
    let changed = ChargeHistory.updated(first, percent: 61, at: t0 + 60)
    check("变值立刻追加", changed.count == 2 && changed[1].percent == 61)
    let back = ChargeHistory.updated(first, percent: 55, at: t0 - 1)
    check("时间回退不追加", back.count == 1)
    let clamped = ChargeHistory.updated([], percent: 130, at: t0)
    check("百分比越界夹紧", clamped.first?.percent == 100)

    // 裁剪
    let stale = [
        Sample(time: t0 - ChargeHistory.retention - 100, percent: 90),
        Sample(time: t0 - 60, percent: 80),
    ]
    let pruned = ChargeHistory.updated(stale, percent: 70, at: t0)
    check("丢弃超期旧点", pruned.count == 2 && pruned[0].percent == 80 && pruned[1].percent == 70)

    // 取窗
    let now = t0
    let window: TimeInterval = 3600
    let samples = [
        Sample(time: now - 7200, percent: 80),
        Sample(time: now - 3000, percent: 75),
        Sample(time: now - 1500, percent: 70),
    ]
    let series = ChargeHistory.series(samples, window: window, now: now, currentPercent: 68)
    check("窗口前锚点被带上", series.first?.percent == 80 && series.first?.time == now - 7200)
    check("窗口内点都在", series.contains { $0.percent == 75 } && series.contains { $0.percent == 70 })
    check("右端补当前值", series.last?.percent == 68 && series.last?.time == now)
    check("空历史不出曲线",
          ChargeHistory.series([], window: window, now: now, currentPercent: 62).isEmpty)
    let onlyOld = [Sample(time: now - 7200, percent: 80)]
    check("窗口内无采样返回空",
          ChargeHistory.series(onlyOld, window: window, now: now, currentPercent: 62).isEmpty)
    let atNow = [
        Sample(time: now - 10, percent: 60),
        Sample(time: now, percent: 62),
    ]
    let replaced = ChargeHistory.series(atNow, window: window, now: now, currentPercent: 61)
    check("末点贴近现在时替换而不是重复",
          replaced.filter { $0.time == now }.count == 1 && replaced.last?.percent == 61)

    // 纵轴
    let bounds = ChargeHistory.yBounds([Sample(time: 0, percent: 62), Sample(time: 1, percent: 80)])
    check("纵轴包住数据并留余量", bounds.low < 62 && bounds.high > 80)
    let flatBounds = ChargeHistory.yBounds([Sample(time: 0, percent: 62)])
    check("平坦数据至少 4 个百分点高",
          flatBounds.low <= 62 && flatBounds.high >= 62 && flatBounds.high - flatBounds.low >= 4)
    let topBounds = ChargeHistory.yBounds([Sample(time: 0, percent: 100)])
    check("纵轴不超过 100%", topBounds.high <= 100 && topBounds.low >= 0)
    let bottomBounds = ChargeHistory.yBounds([Sample(time: 0, percent: 0)])
    check("纵轴不低于 0%", bottomBounds.low >= 0 && bottomBounds.high <= 100 && bottomBounds.high > 0)

    // 变化量与时间文案
    check("变化量末减首", ChargeHistory.delta([
        Sample(time: 0, percent: 80), Sample(time: 1, percent: 62)
    ]) == -18)
    check("单点无变化量", ChargeHistory.delta([Sample(time: 0, percent: 62)]) == nil)
    check("60 秒显示 1 分钟前", ChargeHistory.spanLabel(60) == "1 分钟前")
    check("59 分钟不上进位", ChargeHistory.spanLabel(59 * 60) == "59 分钟前")
    check("60 分钟进位 1 小时前", ChargeHistory.spanLabel(3600) == "1 小时前")
    check("24 小时前", ChargeHistory.spanLabel(24 * 3600) == "24 小时前")

    print(failures == 0 ? "全部通过" : "有 \(failures) 项不符合预期")
    exit(failures == 0 ? 0 : 1)
}

if CommandLine.arguments.contains("--print-lpm-script") {
    let scopeName = ProcessInfo.processInfo.environment["LPM_SCOPE"] ?? "battery"
    let scope: LowPowerModeController.Scope =
        (scopeName == "ac" || scopeName == "-c") ? .ac : .battery
    let target = (ProcessInfo.processInfo.environment["LPM_TARGET"] ?? "1") == "1"
    // LPM_FOLLOW：1 = 跟随（电池档开）、0 = 跟随但电池档关、nil/缺省 = 不跟随。
    let followToken = ProcessInfo.processInfo.environment["LPM_FOLLOW"]
    let follow: Bool? = followToken == nil ? true : (followToken == "nil" ? nil : followToken == "1")
    print(LowPowerModeController.debugInstallScript(
        scope: scope,
        target: target,
        follow: follow
    ))
    exit(0)
}

// `--update-check`：走一遍更新检查流程（可配合 WATTCH_FAKE_CURRENT / WATTCH_UPDATE_DRYRUN 验证）。
if CommandLine.arguments.contains("--update-check") {
    Task { @MainActor in
        await UpdateChecker.shared.check(interactive: false)
        let status: String
        switch UpdateChecker.shared.status {
        case .idle: status = "idle"
        case .checking: status = "checking"
        case .upToDate: status = "upToDate"
        case let .available(version): status = "available(\(version))"
        case .downloading: status = "downloading"
        case .installing: status = "installing"
        case let .failed(message): status = "failed(\(message))"
        }
        print("current=\(UpdateChecker.shared.currentVersion) status=\(status) latest=\(UpdateChecker.shared.latestVersion ?? "-")")
        exit(0)
    }
    RunLoop.main.run()
}

// `--icon-gap`：把图标按 8 倍位图渲染后扫描像素，实测数字墨迹到电池上/下沿的距离。
// 纯数值校验，不截图、不依赖肉眼看。
if CommandLine.arguments.contains("--icon-gap") {
    let scale: CGFloat = 16
    for percent in [3, 35, 62, 88, 100] {
        let icon = MenuBarIconFactory.batteryWithInnerNumber(percent: percent, tint: .normal, showsBolt: true)
        let pxW = Int(icon.size.width * scale)
        let pxH = Int(icon.size.height * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let bitmapContext = NSGraphicsContext(bitmapImageRep: rep) else { continue }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = bitmapContext
        // 位图按 8 倍建立，这里把坐标系同样放大，再按图标的自然尺寸绘制。
        bitmapContext.cgContext.scaleBy(x: scale, y: scale)
        icon.draw(in: NSRect(origin: .zero, size: icon.size))
        NSGraphicsContext.restoreGraphicsState()

        // 画在透明底上：本体有不透明度，打孔处 alpha 为 0，用 alpha 判定最可靠。
        func alpha(_ x: Int, _ y: Int) -> CGFloat {
            rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
        }
        // 每行先取该行的实体范围（alpha>0.2 的首尾像素），再在这段内部找打孔，
        // 这样圆角处的空白不会被误判成数字。
        var bodyRows: [Int] = []
        var rowRanges: [Int: (Int, Int)] = [:]
        for y in 0..<pxH {
            var first = -1
            var last = -1
            // 轨道是 50% 透明，阈值放宽到 0.2 才能覆盖「未充到」的那一段。
            for x in 0..<pxW where alpha(x, y) > 0.2 {
                if first < 0 { first = x }
                last = x
            }
            if first >= 0, last - first > pxW / 3 {
                bodyRows.append(y)
                rowRanges[y] = (first, last)
            }
        }
        var glyphRows: [Int] = []
        for y in bodyRows {
            guard let range = rowRanges[y], range.1 - range.0 > 8 else { continue }
            var holes = 0
            for x in (range.0 + 3)...(range.1 - 3) where alpha(x, y) < 0.1 { holes += 1 }
            if holes > 1 { glyphRows.append(y) }
        }
        guard let bodyTop = bodyRows.first, let bodyBottom = bodyRows.last,
              let glyphTop = glyphRows.first, let glyphBottom = glyphRows.last else {
            print("\(percent)% 扫描失败（body=\(bodyRows.count) glyph=\(glyphRows.count)）")
            continue
        }
        let topGap = Double(glyphTop - bodyTop) / Double(scale)
        let bottomGap = Double(bodyBottom - glyphBottom) / Double(scale)
        print(String(
            format: "%3d%%  顶隙=%.3fpt  底隙=%.3fpt  差=%.3fpt  %@",
            percent, topGap, bottomGap, topGap - bottomGap,
            abs(topGap - bottomGap) < 0.2 ? "OK" : "MISMATCH"
        ))
    }
    exit(0)
}

// `--icon-metrics`：直接打印图标内数字的排版度量，核对上下间距是否相等（不截图）。
if CommandLine.arguments.contains("--icon-metrics") {
    for percent in [0, 3, 12, 62, 88, 100] {
        let metrics = MenuBarIconFactory.contentMetrics(percent: percent)
        print(String(
            format: "%3d%%  字号=%.2f  顶隙=%.3f  底隙=%.3f  差=%.4f  %@",
            percent,
            metrics.fontSize,
            metrics.topGap,
            metrics.bottomGap,
            metrics.topGap - metrics.bottomGap,
            metrics.isVerticallyBalanced ? "OK" : "MISMATCH"
        ))
    }
    exit(0)
}

// `--store-trace`：不弹窗，直接走 App 的 PowerStore 采样链路，验证真实刷新节奏。
if CommandLine.arguments.contains("--store-trace") {
    Task { @MainActor in
        let store = PowerStore()
        for index in 0..<12 {
            store.refreshPower()
            let display = store.displaySnapshot
            print(String(
                format: "%02d 系统=%5.1fW 充电器=%5.1fW 充入=%5.1fW 输出=%5.1fW",
                index,
                display?.systemPowerWatts ?? -1,
                display?.chargerTotalWatts ?? -1,
                display?.batteryChargingWatts ?? -1,
                display?.batteryDischargingWatts ?? -1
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
    /// 基准测试模式下保留窗口引用，供每秒重新置前。
    var benchWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = PowerStore()
        let env = ProcessInfo.processInfo.environment
        let showSettings = env["BP_PREVIEW_SETTINGS"] != nil
        // 预览场景：assist = 充电器功率不足、电池同时放电；battery = 纯电池供电。
        if let scenario = env["BP_PREVIEW_SCENARIO"] {
            store.applyPreviewSnapshot(makeSnapshot(scenario))
        }
        // `BP_PREVIEW_HISTORY=1`：注入演示用的 24 小时电量曲线（文档截图用，不落盘）。
        if env["BP_PREVIEW_HISTORY"] != nil {
            ChargeHistoryStore.shared.applyPreview(makePreviewHistory())
        }
        // `BP_PREVIEW_LPM_FOLLOW=1`：渲染「仅电池时省电」已开启的样子（含提示小字），
        // 用于检查该行在开启态下的高度与对齐。
        if env["BP_PREVIEW_LPM_FOLLOW"] != nil {
            LowPowerModeController.shared.applyPreviewFollow(enabled: true, ready: env["BP_PREVIEW_LPM_READY"] != nil)
        }
        // 预览开关点亮后的琥珀色样式（不触碰真实系统设置）。
        if env["BP_PREVIEW_LOWPOWER"] != nil {
            LowPowerModeController.shared.applyPreviewState(enabled: true)
        }
        // `BP_PREVIEW_BACKDROP=1`：在面板后面铺一张彩色底图。
        // 液态玻璃会采样身后的内容，只有深色纯底时看不出透明度差异；
        // 垫上彩色渐变才能判断「透多少」是否合适。
        let useBackdrop = env["BP_PREVIEW_BACKDROP"] != nil
        let root: AnyView = useBackdrop
            ? AnyView(
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.98, green: 0.55, blue: 0.25),
                                 Color(red: 0.85, green: 0.25, blue: 0.55),
                                 Color(red: 0.25, green: 0.45, blue: 0.95)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    ContentView(store: store, showSettings: showSettings)
                        .padding(20)
                }
            )
            : AnyView(ContentView(store: store, showSettings: showSettings))

        let hosting = NSHostingController(rootView: root)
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
        benchWindow = win

        // `BP_BENCH_SECONDS`：把窗口留在前台若干秒，并每秒注入一次抖动的功率数据，
        // 复现「面板展开 + 数字每秒刷新」的真实负载，便于用 sample / CPU 采样定位热点。
        if let bench = ProcessInfo.processInfo.environment["BP_BENCH_SECONDS"].flatMap(Double.init) {
            // 真实面板展开时 PanelVisibility 为 true，装饰动画才会跑；这里对齐这个前提，
            // 否则量到的是「动画暂停」的值，无法反映用户看到的开销。
            PanelVisibility.shared.setVisible(true)
            // `BP_BENCH_STATIC=1` 时不注入新数据，用来单独量「装饰动画」本身的成本。
            let staticBench = ProcessInfo.processInfo.environment["BP_BENCH_STATIC"] != nil
            var tick = 0.0
            let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
                guard !staticBench else { return }
                tick += 0.9
                let watts = 20 + 4 * sin(tick)
                MainActor.assumeIsolated {
                    store.applyPreviewSnapshot(delegate.benchSnapshot(watts: watts))
                    // 基准测试期间若被别的 App 抢走焦点，动画会被暂停，量出来的值会失真；
                    // 每秒把窗口重新置前一次，并打印可观测的状态，方便核对测量条件。
                    // 只在前两秒抢一次焦点：每秒都调用会反复触发整窗重排，
                    // 把测量噪声算进被测代码。
                    if tick < 2 {
                        NSApp.activate(ignoringOtherApps: true)
                        delegate.benchWindow?.makeKeyAndOrderFront(nil)
                    }
                    print("BENCH active=\(NSApp.isActive) key=\(delegate.benchWindow?.isKeyWindow ?? false)")
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(bench * 1_000_000_000))
                exit(0)
            }
            return
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let windowNumber = win.windowNumber as Int? else { exit(1) }
            var captured: CGImage?
            if let cgImage = CGWindowListCreateImage(
                CGRect.null,
                .optionIncludingWindow,
                UInt32(windowNumber),
                [.boundsIgnoreFraming, .bestResolution]
            ) {
                captured = cgImage
            }
            // 锁屏时窗口截图为空白。视图层直接绘制也拿不到完整内容（SwiftUI 的玻璃层
            // 依赖窗口合成），只会得到残缺图。宁可明确报错，也不要悄悄写下一张坏图
            // 把 docs 里的正式截图覆盖掉。
            guard let cgImage = captured, cgImage.isBlank == false else {
                FileHandle.standardError.write(
                    Data("截图失败：窗口内容为空，屏幕可能已锁定，请解锁后重试\n".utf8)
                )
                exit(2)
            }
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "/tmp/batterypower_preview.png"))
                print("WROTE /tmp/batterypower_preview.png")
            }
            exit(0)
        }
    }

    /// 演示用的 24 小时电量曲线：先掉电、午间充电、下午再掉到 62%（与预览快照一致）。
    private func makePreviewHistory() -> [ChargeHistorySample] {
        let now = Date().timeIntervalSince1970
        let anchors: [(hoursAgo: Double, percent: Int)] = [
            (24, 88), (23, 86), (22, 83), (21, 80), (20, 76), (19, 72),
            (18, 68), (17, 63), (16, 57), (15.5, 52), (15, 46),
            (14.6, 48), (14.2, 52), (13.8, 57), (13.4, 62), (13, 67),
            (12.6, 72), (12.2, 77), (11.8, 81), (11.4, 84), (11, 87),
            (10.5, 89), (10, 90), (9, 90),
            (8, 88), (7, 85), (6, 82), (5, 78), (4, 75), (3, 71),
            (2, 68), (1.2, 65), (0.5, 63), (0.2, 62), (0, 62),
        ]
        return anchors.map {
            ChargeHistorySample(time: now - $0.hoursAgo * 3600, percent: $0.percent)
        }
    }

    /// 基准测试用的假数据：功率随参数变化，触发平滑与进度条的动画路径。
    func benchSnapshot(watts: Double) -> BatterySnapshot {
        BatterySnapshot(
            percent: 62, cycleCount: 103, designCapacity: 8694, fullChargeCapacity: 7868,
            remainingCapacity: 4880, voltage: 12000, instantAmperage: -1830,
            isCharging: false, externalConnected: false,
            systemLoadMilliwatts: Int(watts * 1000), systemPowerInMilliwatts: 0,
            batteryTelemetryMilliwatts: Int(-watts * 1000), adapterInputMilliwatts: 0,
            adapterWatts: 0, adapterDescription: nil, minutesToEmpty: 210, minutesToFull: 65535,
            batteryTemperatureCelsius: 29.4
        )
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
        case "charging":
            // 正常充电：适配器 40 W，系统用 22 W，其余 18 W 充进电池。
            return BatterySnapshot(
                percent: 76, cycleCount: 103, designCapacity: 8694, fullChargeCapacity: 7868,
                remainingCapacity: 5980, voltage: 12000, instantAmperage: 1500,
                isCharging: true, externalConnected: true,
                systemLoadMilliwatts: 22_000, systemPowerInMilliwatts: 40_000,
                batteryTelemetryMilliwatts: 18_000, adapterInputMilliwatts: 40_000,
                adapterWatts: 65, adapterDescription: "Preview", minutesToEmpty: 65535, minutesToFull: 45,
                batteryTemperatureCelsius: 32.0
            )
        case "holding":
            // 接着电源但没在充电（刚到上限，或刚调高上限还没开始充）。
            // 端电流只有 -60 mA，SMC PPBR 却有 0.8 W 残值——这一档要显示"未充电"，不能显示"电池输出"。
            return BatterySnapshot(
                percent: 90, cycleCount: 103, designCapacity: 8694, fullChargeCapacity: 7868,
                remainingCapacity: 7115, voltage: 12700, instantAmperage: -60,
                isCharging: false, externalConnected: true,
                systemLoadMilliwatts: 20_000, systemPowerInMilliwatts: 20_000,
                batteryTelemetryMilliwatts: 0, adapterInputMilliwatts: 20_000,
                adapterWatts: 65, adapterDescription: "Preview", minutesToEmpty: 65535, minutesToFull: 65535,
                batteryTemperatureCelsius: 31.2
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

/// 判断截图是否为纯色空白（锁屏或无屏幕录制权限时窗口截图会返回全空）。
extension CGImage {
    var isBlank: Bool {
        guard let provider = dataProvider,
              let data = provider.data,
              let ptr = CFDataGetBytePtr(data) else { return false }
        let length = CFDataGetLength(data)
        guard length > 4 else { return false }
        let bytes = UnsafeRawBufferPointer(start: ptr, count: length)
        let step = max(1, length / 4096)
        var minValue = 255, maxValue = 0
        for index in stride(from: 0, to: length, by: step) {
            let value = Int(bytes[index])
            if value < minValue { minValue = value }
            if value > maxValue { maxValue = value }
        }
        return maxValue - minValue <= 2
    }
}

let app = NSApplication.shared
// `BP_PREVIEW_LIGHT=1`：强制浅色外观，用来检查浅色模式下的对比度
// （面板底色、文字与开关在浅色下是否还看得清）。
if ProcessInfo.processInfo.environment["BP_PREVIEW_LIGHT"] != nil {
    app.appearance = NSAppearance(named: .aqua)
}
let delegate = PreviewDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

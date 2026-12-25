import AppKit
import BatteryCore
import SwiftUI

/// 清爽双色：薄荷绿代表电池，柔紫代表充电器；琥珀黄专用于低电量模式，与菜单栏图标同色。
enum PowerPalette {
    static let mint = Color(red: 0.16, green: 0.76, blue: 0.64)
    static let violet = Color(red: 0.58, green: 0.48, blue: 0.88)
    static let amber = Color(red: 0.95, green: 0.71, blue: 0.10)
}

// MARK: - 液态玻璃容器（macOS 26+，低版本降级为材质背景）

/// 面板整体玻璃容器。
///
/// 圆角必须等于 `NSPopover` 自身内容区的圆角（实测 12pt）。早期用 20pt 时，
/// 玻璃的弧比弹窗的弧更早收进去，四个角各露出一小片弹窗底色，形成「两层边」。
private struct GlassPanel<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { GlassBackdrop(tint: nil, cornerRadius: 12, underlayOpacity: 0.60) }
        } else {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 12).fill(.regularMaterial))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator, lineWidth: 1))
        }
    }
}

/// 内部卡片玻璃：薄荷色轻微着色。
private struct GlassCard: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.background { GlassBackdrop(tint: tint, cornerRadius: 16, underlayOpacity: 0.44) }
        } else {
            content
                .background(RoundedRectangle(cornerRadius: 16).fill(tint ?? Color.secondary.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.15), lineWidth: 1))
        }
    }
}


/// 独立的玻璃背景层。
///
/// 关键点：玻璃必须挂在 `.background` 上，而不是直接作用于内容（`content.glassEffect(...)`）。
/// 后者的 `content` 每秒都会变，SwiftUI 于是每秒重建一次玻璃节点，而液态玻璃的合成
/// （采样桌面、模糊、折射）是重活——实测面板展开时单核被吃掉 16%。
/// 背景层的入参只有 tint 与圆角，常年不变，可以稳定复用已合成的图层。
private struct GlassBackdrop: View, Equatable {
    let tint: Color?
    let cornerRadius: CGFloat
    /// 底色不透明度：玻璃下方垫一层近乎实色的底，压低「能看清桌面内容」的观感。
    ///
    /// 液态玻璃本身几乎全透，面板贴在深色桌面上时会透出背后的内容，读数字时干扰明显。
    /// 这里不换素材、也不把玻璃改成纯色，只在它下面垫一层窗口底色——
    /// 玻璃依然做模糊与折射，但采样的是这层底色，于是观感更实、文字对比度更高。
    let underlayOpacity: Double

    var body: some View {
        if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(
                    .regular.tint(tint),
                    in: RoundedRectangle(cornerRadius: cornerRadius)
                )
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(underlayOpacity))
                }
        } else {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(tint ?? Color.secondary.opacity(0.08))
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(underlayOpacity))
                )
        }
    }
}

/// 胶囊形玻璃按钮：选中时用薄荷色着色。
struct GlassPill: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let glass = tint.map { Glass.regular.tint($0).interactive() } ?? Glass.regular.interactive()
            content.glassEffect(glass, in: Capsule())
        } else {
            content.background(
                Capsule().fill(tint ?? Color.secondary.opacity(0.12))
            )
        }
    }
}

public struct ContentView: View {
    @ObservedObject var store: PowerStore
    @ObservedObject var dockSettings = DockSettings.shared
    @ObservedObject var menuPrefs = MenuBarPreferences.shared
    @ObservedObject var lowPower = LowPowerModeController.shared
    @ObservedObject var cleanup = HelperCleanup.shared
    @ObservedObject var launchAtLogin = LaunchAtLogin.shared
    @ObservedObject var updater = UpdateChecker.shared
    @ObservedObject var panelVisibility = PanelVisibility.shared
    @State private var limitDraft: Double = 100
    @State private var showingSettings: Bool

    /// - Parameter showSettings: 初始是否显示设置页（默认主页；预览工具可传 true）。
    public init(store: PowerStore, showSettings: Bool = false) {
        self.store = store
        _showingSettings = State(initialValue: showSettings)
    }

    private var snapshot: BatterySnapshot? { store.snapshot }
    /// 功率数字与流向条走平滑后的展示快照；状态文案、电量、温度仍走原始快照。
    private var displayed: BatterySnapshot? { store.displaySnapshot ?? store.snapshot }

    public var body: some View {
        GlassPanel {
            Group {
                if showingSettings {
                    settingsView
                } else {
                    mainView
                }
            }
            .padding(14)
            .frame(width: 330)
        }
        .onReceive(store.$chargeLimit) { newValue in
            limitDraft = Double(newValue)
        }
    }

    // MARK: - Main view

    private var mainView: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            powerCard

            ChargeHistoryCard(currentPercent: store.percent)
                .padding(12)
                .modifier(GlassCard(tint: PowerPalette.mint.opacity(0.08)))

            chargeLimitSection
                .padding(12)
                .modifier(GlassCard(tint: PowerPalette.violet.opacity(0.08)))

            statsGrid
                .padding(12)
                .modifier(GlassCard(tint: nil))
        }
    }

    // MARK: - Header

    /// 顶栏：第一行是图标 + 「wattch」+ 低电量开关 + 电量百分比 + 设置入口，
    /// 第二行整行留给状态（充电 / 放电 / 提示），避免被开关挤到截断。
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: snapshot?.batterySymbol ?? "battery.100percent")
                    .font(.system(size: 22))
                    .foregroundStyle(snapshot?.effectiveCharging == true ? PowerPalette.mint : Color.primary)
                    .frame(height: 22)

                Text("wattch")
                    .font(.headline)
                    .fixedSize()

                Spacer(minLength: 6)

                LowPowerPill(
                    isOn: lowPower.isEnabled,
                    isWorking: lowPower.isWorking,
                    isInteractive: lowPower.isSupported,
                    help: lowPowerHelp
                ) {
                    lowPower.toggle()
                }

                Spacer(minLength: 6)

                Text("\(store.percent)%")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .fixedSize()

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showingSettings = true }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("设置")
            }

            Text(lowPower.hint ?? statusText)
                .font(.caption)
                .foregroundStyle(lowPower.hint == nil ? Color.secondary : PowerPalette.amber)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .padding(.leading, 2)
        }
    }

    /// 悬停提示：把原来那行小字说明挪到 tooltip 里，保持顶栏干净。
    private var lowPowerHelp: String {
        if let hint = lowPower.hint { return hint }
        guard lowPower.isSupported else { return "本机不支持低电量模式" }
        if !lowPower.isPasswordlessReady, !lowPower.isEnabled {
            return "点按开启低电量模式 · 首次切换需授权一次"
        }
        return lowPower.isEnabled ? "低电量模式已开启 · 点按关闭" : "点按开启低电量模式"
    }

    private var statusText: String {
        guard let s = snapshot else { return "正在读取电池数据…" }
        if s.effectiveCharging {
            return s.minutesToFull < 65535 && s.minutesToFull > 0
                ? "充电中 · 约 \(s.minutesToFull) 分钟充满"
                : "充电中"
        }
        if s.externalConnected {
            // 接着电源却没在充电：可能是刚调高上限、系统还没开始充，也可能是到了上限。
            // 只有电池确实在补电时才说「电池补电」，与「电池输出」那一栏保持一致。
            if (displayed?.batteryDischargingWatts ?? 0) > 1 {
                return "已接电源 · 电池补电"
            }
            // 接近上限时系统会暂停充电，直到掉到上限以下约 5 个百分点才恢复。
            // 这段「保持带」里若还说「等待开始充电」，会让人以为卡住了，
            // 配合「充入电池 0.0 W」看着就像故障，所以如实说明停在限位。
            if s.percent > store.chargeLimit - 5 {
                return "已接电源 · 已达上限，暂停充电"
            }
            return "已接电源 · 等待开始充电"
        }
        return s.minutesToEmpty < 65535 && s.minutesToEmpty > 0
            ? "电池供电 · 约 \(s.minutesToEmpty) 分钟剩余"
            : "电池供电"
    }

    // MARK: - Power card

    private var powerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                PulsingDot(color: PowerPalette.mint, isActive: panelVisibility.isVisible)
                Text("系统功耗")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("实时")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(displayed.map { String(format: "%.1f", $0.systemPowerWatts) } ?? "--")
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(
                        LinearGradient(
                            colors: [PowerPalette.mint, PowerPalette.violet],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                Text("W")
                    .font(.title3)
                    .foregroundStyle(.secondary)

                Spacer()

                if displayed != nil {
                    Text(dominantSourceText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(dominantSourceColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(dominantSourceColor.opacity(0.14)))
                }
            }

            if displayed != nil {
                PowerFlowView(
                    chargerTotalWatts: displayed?.chargerTotalWatts ?? 0,
                    chargerSystemWatts: displayed?.chargerSystemWatts ?? 0,
                    batteryChargingWatts: displayed?.batteryChargingWatts ?? 0,
                    batteryDischargingWatts: displayed?.batteryDischargingWatts ?? 0,
                    systemPowerWatts: displayed?.systemPowerWatts ?? 0,
                    externalConnected: displayed?.externalConnected ?? false,
                    animationsActive: panelVisibility.isVisible
                )
            }
        }
        .padding(12)
        .modifier(GlassCard(tint: PowerPalette.mint.opacity(0.16)))
    }

    private var dominantSourceText: String {
        let battery = displayed?.batteryShare ?? 0
        let charger = displayed?.chargerShare ?? 0
        guard battery + charger > 0.01 else { return "暂无负载" }
        return battery >= charger ? "电池为主" : "充电器为主"
    }

    private var dominantSourceColor: Color {
        let battery = displayed?.batteryShare ?? 0
        let charger = displayed?.chargerShare ?? 0
        guard battery + charger > 0.01 else { return .secondary }
        return battery >= charger ? PowerPalette.mint : PowerPalette.violet
    }

    // MARK: - Charge limit

    private var chargeLimitSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("充电上限")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(store.chargeLimit)%")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(PowerPalette.mint)
            }

            LimitSlider(value: $limitDraft) { value in
                store.setChargeLimit(Int(value.rounded()))
            }

            HStack {
                Text("80%").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text("90%").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text("100%").font(.caption2).foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                presetButton(title: "80%", value: 80)
                presetButton(title: "90%", value: 90)
                presetButton(title: "100%", value: 100)
                Spacer()
            }

            if let message = store.chargeLimitMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(PowerPalette.violet)
            }

            Divider()
                .overlay(Color.secondary.opacity(0.15))
                .padding(.vertical, 2)

            chargeGuardRow
        }
    }

    // MARK: - 充电上限的自动控制

    /// 只读状态行：到上限自动停止充电，回落到上限及以下自动恢复充电。
    private var chargeGuardRow: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: store.isChargePaused ? "pause.circle.fill" : "bolt.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(store.isChargePaused ? PowerPalette.amber : PowerPalette.mint)
                .frame(width: 14)

            Text(store.chargeGuardText)
                .font(.caption2)
                .foregroundStyle(store.isChargePaused ? PowerPalette.amber : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help("电量到达设定上限时自动停止充电；回落到上限及以下时自动恢复充电。")
    }

    private func presetButton(title: String, value: Int) -> some View {
        let selected = store.chargeLimit == value
        return Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(selected ? Color.white : PowerPalette.mint)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .modifier(GlassPill(tint: selected ? PowerPalette.mint : nil))
            .onTapGesture {
                limitDraft = Double(value)
                store.setChargeLimit(value)
            }
    }

    // MARK: - Stats

    private var statsGrid: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12)
            ],
            spacing: 10
        ) {
            // 「当前电量」不在这里重复：顶栏和菜单栏都已经显示百分比。
            StatCell(title: "循环次数", value: "\(snapshot?.cycleCount ?? 0) 次")
            StatCell(title: "设计额定容量", value: capacityText(snapshot?.designCapacity))
            StatCell(title: "当前实际容量", value: capacityText(snapshot?.fullChargeCapacity))
            StatCell(title: "电池健康度", value: healthText)
            StatCell(
                title: "电池温度",
                value: snapshot?.batteryTemperatureCelsius.map { String(format: "%.1f ℃", $0) } ?? "--",
                tint: (snapshot?.batteryTemperatureCelsius ?? 0) >= 40 ? PowerPalette.amber : nil
            )
            StatCell(title: "剩余容量", value: capacityText(snapshot?.remainingCapacity))
        }
    }

    /// 容量文本。读不到时显示 `--` 而不是「0 mAh」——
    /// 机型差异导致键缺失时，0 会被误读成「电池坏了」。
    private func capacityText(_ value: Int?) -> String {
        guard let value, value > 0 else { return "--" }
        return "\(value) mAh"
    }

    /// 健康度文本。设计容量或满充容量任一缺失时不显示百分比。
    private var healthText: String {
        guard let snapshot, snapshot.designCapacity > 0, snapshot.fullChargeCapacity > 0 else {
            return "--"
        }
        return "\(snapshot.healthPercent)%"
    }

    // MARK: - Dock setting

    private var dockSettingRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "dock.rectangle")
                .font(.system(size: 13))
                .foregroundStyle(PowerPalette.mint)
            Text("Dock 栏图标")
                .font(.callout)
            Spacer()
            CapsuleToggle(
                isOn: $dockSettings.showInDock,
                label: "Dock 栏图标",
                onValue: "显示",
                offValue: "隐藏"
            )
        }
    }

    /// 开机自启动开关。系统要求批准时给出一次性提示，失败时显示系统原文。
    /// 检查更新：自动检查开关 + 当前版本 + 手动检查入口。
    private var updateRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13))
                    .foregroundStyle(PowerPalette.mint)
                Text("自动检查更新")
                    .font(.callout)
                Spacer()
                CapsuleToggle(
                    isOn: Binding(
                        get: { updater.isAutoCheckEnabled },
                        set: { updater.setAutoCheck($0) }
                    ),
                    label: "自动检查更新",
                    onValue: "已开启",
                    offValue: "已关闭"
                )
            }

            HStack(spacing: 6) {
                Text("当前版本 \(updater.currentVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(updateStatusText)
                    .font(.caption2)
                    .foregroundStyle(updateStatusColor)
                if case .available = updater.status {
                    Button("安装") {
                        Task { @MainActor in await updater.check(interactive: true) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PowerPalette.mint)
                } else {
                    Button("检查") {
                        Task { @MainActor in await updater.check(interactive: true) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PowerPalette.violet)
                }
            }

            // 检查失败时给一条手动通道，不必让用户去翻日志。
            if case .failed = updater.status {
                HStack(spacing: 6) {
                    Spacer()
                    Button("打开发布页") { updater.openReleasePage() }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PowerPalette.violet)
                }
            }
        }
    }

    private var updateStatusText: String {
        switch updater.status {
        case .idle: return "未检查"
        case .checking: return "正在检查…"
        case .upToDate: return "已是最新"
        case let .available(version): return "可更新到 \(version)"
        case .downloading: return "正在下载…"
        case .installing: return "正在安装…"
        case let .failed(message): return message
        }
    }

    private var updateStatusColor: Color {
        switch updater.status {
        case .available: return PowerPalette.mint
        case .failed: return PowerPalette.amber
        default: return .secondary
        }
    }

    private var launchAtLoginRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "power")
                    .font(.system(size: 13))
                    .foregroundStyle(PowerPalette.mint)
                Text("开机自启动")
                    .font(.callout)
                Spacer()
                CapsuleToggle(
                    isOn: Binding(
                        get: { launchAtLogin.isRegistered },
                        set: { launchAtLogin.setRegistered($0) }
                    ),
                    label: "开机自启动",
                    onValue: "已开启",
                    offValue: "已关闭"
                )
            }

            if launchAtLogin.needsApproval {
                Text("已登记，需在系统设置的「登录项」中允许")
                    .font(.caption2)
                    .foregroundStyle(PowerPalette.amber)
                    .onTapGesture { launchAtLogin.openSystemSettings() }
                    .help("打开系统设置 › 通用 › 登录项")
            }

            if let error = launchAtLogin.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(PowerPalette.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 低电量跟随电源

    /// 「仅使用电池时开启低电量模式」：接上电源自动关闭，拔掉自动开启。
    private var lowPowerFollowRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.batteryblock")
                    .font(.system(size: 13))
                    .foregroundStyle(PowerPalette.amber)
                Text("仅电池时省电")
                    .font(.callout)
                Spacer()
                CapsuleToggle(
                    isOn: Binding(
                        get: { lowPower.followsPowerSource },
                        set: { lowPower.followsPowerSource = $0 }
                    ),
                    label: "仅电池时省电",
                    onValue: "已开启",
                    offValue: "已关闭"
                )
                .disabled(!lowPower.isSupported)
            }

            // 只在需要时给一句提示，平时不占版面。
            if lowPower.followsPowerSource, !lowPower.isPasswordlessReady {
                Text(lowPower.channelOutdated
                     ? "授权规则需要更新一次：先关掉开关再打开即可"
                     : "首次切换需授权一次，之后插拔电源自动生效")
                    .font(.caption2)
                    .foregroundStyle(PowerPalette.amber)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let hint = lowPower.hint, lowPower.followsPowerSource {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(PowerPalette.amber)
                    .fixedSize(horizontal: false, vertical: true)
            } else if lowPower.hasPendingReset, !lowPower.followsPowerSource {
                // 开关关了、但系统的电池档还留着一份「开启」，拔电仍会跳省电。
                // 静默失败的代价是用户以为已经关好了，所以这里必须说清楚。
                Text("已关闭，但系统里那份“仅电池时开启”还没清掉，请点开再关一次")
                    .font(.caption2)
                    .foregroundStyle(PowerPalette.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 残留授权清理

    private var cleanupRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "trash")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.secondary)
                Text("清理旧版授权")
                    .font(.caption)
                Spacer()
                if cleanup.isWorking {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Text("清理")
                        .font(.caption2)
                        .foregroundStyle(PowerPalette.violet)
                        .onTapGesture { Task { await cleanup.remove() } }
                }
            }

            Text(cleanup.errorText
                 ?? "旧版「放电模式」曾安装 root 助手与免密授权，该功能已移除，建议清理（需授权一次）。")
                .font(.caption2)
                .foregroundStyle(cleanup.errorText == nil ? Color.secondary : PowerPalette.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Settings view

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 标题栏 + 返回
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showingSettings = false }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(PowerPalette.mint)
                }
                .buttonStyle(.plain)

                Text("设置")
                    .font(.headline)

                Spacer()

                Image(systemName: "gearshape")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 2)

            // 图标样式三选一
            VStack(alignment: .leading, spacing: 8) {
                Text("菜单栏图标样式")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    ForEach(MenuBarStyle.allCases) { style in
                        styleOption(style)
                    }
                }
            }
            .padding(12)
            .modifier(GlassCard(tint: PowerPalette.mint.opacity(0.08)))

            // Dock 开关
            dockSettingRow
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .modifier(GlassCard(tint: nil))

            // 开机自启动
            launchAtLoginRow
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .modifier(GlassCard(tint: nil))

            // 仅电池时省电
            lowPowerFollowRow
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .modifier(GlassCard(tint: PowerPalette.amber.opacity(0.08)))

            // 检查更新
            updateRow
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .modifier(GlassCard(tint: nil))

            // 旧版放电模式留下的授权（仅当确实存在时显示）
            if cleanup.isInstalled {
                cleanupRow
                    .padding(12)
                    .modifier(GlassCard(tint: nil))
            }

            // 退出
            HStack {
                Spacer()
                Text("退出应用")
                    .font(.caption)
                    .foregroundStyle(PowerPalette.violet)
                    .onTapGesture {
                        NSApplication.shared.terminate(nil)
                    }
                Spacer()
            }
            .padding(.vertical, 8)
            .modifier(GlassCard(tint: PowerPalette.violet.opacity(0.08)))
        }
        // 用户可能在系统设置里改过登录项状态，进设置页时对一次真实值。
        .onAppear { launchAtLogin.refresh() }
    }

    /// 单个图标样式选项卡片（含小预览）。
    private func styleOption(_ style: MenuBarStyle) -> some View {
        let selected = menuPrefs.style == style
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? PowerPalette.mint.opacity(0.16) : Color.secondary.opacity(0.08))
                stylePreview(style)
            }
            .frame(height: 40)

            Text(style.rawValue)
                .font(.caption2)
                .foregroundStyle(selected ? PowerPalette.mint : .secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(selected ? PowerPalette.mint : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            menuPrefs.style = style
        }
    }

    /// 三种样式的缩略预览。
    @ViewBuilder
    private func stylePreview(_ style: MenuBarStyle) -> some View {
        switch style {
        case .inside:
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.primary.opacity(0.75), lineWidth: 1.2)
                    .frame(width: 26, height: 14)
                Text("68")
                    .font(.system(size: 8, weight: .bold))
            }
        case .outside:
            HStack(spacing: 2) {
                Image(systemName: "battery.75percent")
                    .font(.system(size: 13))
                Text("68%")
                    .font(.system(size: 10))
            }
        case .numberOnly:
            Text("68%")
                .font(.system(size: 12, weight: .medium))
        }
    }
}

/// 功率流向：左边是「输入来源」，右边是「去向 / 消耗」。
///
/// - 充电器功率足以覆盖系统负载时：左侧只有「充电器功率」，右侧「系统使用」；
///   确实有功率流进电池时，才多出一行「充入电池」（0 W 不显示，避免看着像故障）。
/// - 充电器功率不足（电池同时在放电）或未接电源时：左侧上下排列「充电器功率」与「电池输出」，
///   右侧只显示一栏「系统功耗」（即系统实时总消耗）。
private struct PowerFlowView: View {
    let chargerTotalWatts: Double
    let chargerSystemWatts: Double
    let batteryChargingWatts: Double
    let batteryDischargingWatts: Double
    let systemPowerWatts: Double
    let externalConnected: Bool
    let animationsActive: Bool

    private var hasCharger: Bool { externalConnected && chargerTotalWatts > 0.05 }
    private var batteryAssists: Bool { batteryDischargingWatts > 0.05 }
    /// 充电器是否独自承担了全部系统负载。
    private var chargerCoversSystem: Bool { hasCharger && !batteryAssists }

    /// 是否真的有功率流进电池。低于 0.5 W 视为没有充电（读表噪声与平滑过渡都在这以下），
    /// 此时不显示「充入电池」这一行 —— 挂一个 0.0 W 只会让人以为算错了。
    private var isChargingBattery: Bool { hasCharger && batteryChargingWatts > 0.5 }

    private var splitSum: Double { max(chargerSystemWatts, 0) + max(batteryChargingWatts, 0) }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                if hasCharger {
                    sourceTile(
                        title: "充电器功率",
                        watts: chargerTotalWatts,
                        color: PowerPalette.violet
                    )
                }
                if batteryAssists || !hasCharger {
                    sourceTile(
                        title: "电池输出",
                        watts: batteryDischargingWatts,
                        color: PowerPalette.mint
                    )
                }
            }

            FlowChevrons(isActive: animationsActive)

            VStack(alignment: .leading, spacing: 7) {
                if chargerCoversSystem {
                    flowRow(
                        title: "系统使用",
                        watts: chargerSystemWatts,
                        color: PowerPalette.violet,
                        ratio: splitSum > 0.01 ? chargerSystemWatts / splitSum : 0
                    )
                    if isChargingBattery {
                        flowRow(
                            title: "充入电池",
                            watts: batteryChargingWatts,
                            color: PowerPalette.mint,
                            ratio: splitSum > 0.01 ? batteryChargingWatts / splitSum : 0
                        )
                    }
                } else {
                    flowRow(
                        title: "系统功耗",
                        watts: systemPowerWatts,
                        color: nil,
                        ratio: 1
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        if chargerCoversSystem {
            return isChargingBattery
                ? String(
                    format: "充电器功率 %.1f W，其中系统使用 %.1f W，充入电池 %.1f W",
                    chargerTotalWatts, chargerSystemWatts, batteryChargingWatts
                )
                : String(
                    format: "充电器功率 %.1f W，系统使用 %.1f W，电池未充电",
                    chargerTotalWatts, chargerSystemWatts
                )
        }
        if hasCharger {
            return String(
                format: "充电器功率 %.1f W，电池输出 %.1f W，系统功耗 %.1f W",
                chargerTotalWatts, batteryDischargingWatts, systemPowerWatts
            )
        }
        return String(
            format: "电池输出 %.1f W，系统功耗 %.1f W",
            batteryDischargingWatts, systemPowerWatts
        )
    }

    // MARK: - 左侧来源块

    private func sourceTile(
        title: String,
        watts: Double,
        color: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(String(format: "%.1f", watts))
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text("W")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(width: 88, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(
                    LinearGradient(
                        colors: [color, color.opacity(0.78)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
    }

    // MARK: - 右侧去向行

    /// `color` 为 nil 时用薄荷→柔紫渐变，表示「系统总消耗」这一汇总项。
    private func flowRow(
        title: String,
        watts: Double,
        color: Color?,
        ratio: Double
    ) -> some View {
        let clamped = min(max(ratio, 0), 1)
        let barStyle: AnyShapeStyle = color.map { AnyShapeStyle($0) }
            ?? AnyShapeStyle(
                LinearGradient(
                    colors: [PowerPalette.mint, PowerPalette.violet],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(barStyle)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(String(format: "%.1f W", watts))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.14))
                    Capsule()
                        .fill(barStyle)
                        .frame(width: geo.size.width * clamped)
                }
            }
            .frame(height: 5)
            .animation(.easeInOut(duration: 0.85), value: clamped)
        }
    }
}

/// 中间的「流向」指示：三重箭头由左向右依次点亮，直观表达功率从来源流向去向。
///
/// 动画交给 Core Animation。早期用 `TimelineView(.animation)` 每帧重算透明度与缩放，
/// 面板展开时主线程每秒被唤醒十几次，实测稳定占掉单核 2%（面板打开期间一直如此）；
/// 改成图层补间后，插值由渲染进程完成，主线程只在开关状态变化时参与一次。
private struct FlowChevrons: NSViewRepresentable {
    let isActive: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private var running: Bool { isActive && controlActiveState != .inactive }

    func makeNSView(context: Context) -> ChevronFlowView {
        let view = ChevronFlowView()
        view.setRunning(running)
        return view
    }

    func updateNSView(_ view: ChevronFlowView, context: Context) {
        view.setRunning(running)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChevronFlowView, context: Context) -> CGSize? {
        CGSize(width: 30, height: 13)
    }
}

/// 三个带渐变的箭头图层，靠 `CAKeyframeAnimation` 的 `beginTime` 错开相位形成向右的波。
final class ChevronFlowView: NSView {
    private static let chevronSize = CGSize(width: 6.4, height: 9)
    private static let spacing: CGFloat = 1
    /// 一个完整循环 3.3 秒；三个箭头各错开 1/3 周期，观感与原实现一致。
    private static let cycle: CFTimeInterval = 3.3
    private static let phaseGap: CFTimeInterval = cycle / 3

    private var chevrons: [CAGradientLayer] = []
    private var running = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        buildLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 30, height: 13) }

    /// 纯装饰，不参与命中测试，避免挡住面板里的点击。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func buildLayers() {
        let colors = [NSColor(PowerPalette.mint).cgColor, NSColor(PowerPalette.violet).cgColor]
        for _ in 0..<3 {
            let gradient = CAGradientLayer()
            gradient.colors = colors
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.opacity = 0.28

            let mask = CAShapeLayer()
            mask.fillColor = nil
            mask.strokeColor = NSColor.black.cgColor
            mask.lineWidth = 2
            mask.lineCap = .round
            mask.lineJoin = .round
            mask.path = Self.chevronPath(in: CGRect(origin: .zero, size: Self.chevronSize))
            gradient.mask = mask

            layer?.addSublayer(gradient)
            chevrons.append(gradient)
        }
    }

    /// 折线箭头；坐标按目标尺寸归一化后直接画，避免依赖 SF Symbol 的位图。
    private static func chevronPath(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + 1, y: rect.maxY - 1))
        path.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + 1, y: rect.minY + 1))
        return path
    }

    override func layout() {
        super.layout()
        let size = Self.chevronSize
        let totalWidth = size.width * 3 + Self.spacing * 2
        var x = (bounds.width - totalWidth) / 2
        let y = (bounds.height - size.height) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for gradient in chevrons {
            gradient.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            (gradient.mask as? CAShapeLayer)?.frame = CGRect(origin: .zero, size: size)
            x += size.width + Self.spacing
        }
        CATransaction.commit()
    }

    func setRunning(_ running: Bool) {
        guard running != self.running else { return }
        self.running = running
        if running {
            startAnimating()
        } else {
            stopAnimating()
        }
    }

    private func startAnimating() {
        let now = CACurrentMediaTime()
        for (index, gradient) in chevrons.enumerated() {
            gradient.removeAllAnimations()
            let begin = now + Double(index) * Self.phaseGap

            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.28, 1.0, 0.28]
            fade.keyTimes = [0, 0.5, 1]
            fade.duration = Self.cycle
            fade.repeatCount = .infinity
            fade.beginTime = begin
            fade.isRemovedOnCompletion = false
            gradient.add(fade, forKey: "flow.fade")

            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [0.92, 1.04, 0.92]
            scale.keyTimes = [0, 0.5, 1]
            scale.duration = Self.cycle
            scale.repeatCount = .infinity
            scale.beginTime = begin
            scale.isRemovedOnCompletion = false
            gradient.add(scale, forKey: "flow.scale")
        }
    }

    private func stopAnimating() {
        for gradient in chevrons {
            gradient.removeAllAnimations()
            gradient.opacity = 0.28
            gradient.transform = CATransform3DIdentity
        }
    }
}

/// 呼吸圆点：同样交给 Core Animation，面板展开时不再逐帧重算。
private struct PulsingDot: NSViewRepresentable {
    let color: Color
    let isActive: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private var running: Bool { isActive && controlActiveState != .inactive }

    func makeNSView(context: Context) -> PulsingDotView {
        let view = PulsingDotView(color: NSColor(color))
        view.setRunning(running)
        return view
    }

    func updateNSView(_ view: PulsingDotView, context: Context) {
        view.setColor(NSColor(color))
        view.setRunning(running)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PulsingDotView, context: Context) -> CGSize? {
        CGSize(width: 12, height: 12)
    }
}

final class PulsingDotView: NSView {
    private static let dotSize: CGFloat = 6
    private static let breath: CFTimeInterval = 0.98

    private let core = CAShapeLayer()
    private let ring = CAShapeLayer()
    private var running = false
    private var dotColor: NSColor

    init(color: NSColor) {
        dotColor = color
        super.init(frame: .zero)
        wantsLayer = true
        buildLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 12, height: 12) }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func buildLayers() {
        let size = Self.dotSize
        let circle = CGPath(
            ellipseIn: CGRect(x: 0, y: 0, width: size, height: size),
            transform: nil
        )

        core.path = circle
        core.fillColor = dotColor.cgColor
        layer?.addSublayer(core)

        // 外圈是同一路径的描边，靠缩放做呼吸；线宽固定 1pt。
        ring.path = circle
        ring.fillColor = nil
        ring.strokeColor = dotColor.withAlphaComponent(0.45).cgColor
        ring.lineWidth = 1
        layer?.addSublayer(ring)

        needsLayout = true
    }

    override func layout() {
        super.layout()
        let size = Self.dotSize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [core, ring] {
            shape.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            shape.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        CATransaction.commit()
    }

    func setColor(_ color: NSColor) {
        guard color != dotColor else { return }
        dotColor = color
        core.fillColor = color.cgColor
        ring.strokeColor = color.withAlphaComponent(0.45).cgColor
    }

    func setRunning(_ running: Bool) {
        guard running != self.running else { return }
        self.running = running
        if running {
            startAnimating()
        } else {
            core.removeAllAnimations()
            ring.removeAllAnimations()
            core.transform = CATransform3DIdentity
            ring.transform = CATransform3DIdentity
        }
    }

    private func startAnimating() {
        core.removeAllAnimations()
        ring.removeAllAnimations()

        let coreScale = CABasicAnimation(keyPath: "transform.scale")
        coreScale.fromValue = 0.92
        coreScale.toValue = 1.0
        coreScale.duration = Self.breath
        coreScale.autoreverses = true
        coreScale.repeatCount = .infinity
        core.add(coreScale, forKey: "breath")

        let ringScale = CABasicAnimation(keyPath: "transform.scale")
        ringScale.fromValue = 1.25
        ringScale.toValue = 1.95
        ringScale.duration = Self.breath
        ringScale.autoreverses = true
        ringScale.repeatCount = .infinity
        ring.add(ringScale, forKey: "breath")
    }
}

/// 自绘滑块，避免原生 NSSlider 在菜单栏面板中的渲染差异。
private struct LimitSlider: View {
    @Binding var value: Double
    let onCommit: (Double) -> Void

    private let minimum = 80.0
    private let maximum = 100.0
    private let ticks = [80, 85, 90, 95, 100]
    private let knobSize: CGFloat = 16
    private let trackHeight: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = min(max((value - minimum) / (maximum - minimum), 0), 1)
            let trackOffset = (knobSize - trackHeight) / 2

            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.12))
                    .frame(width: width, height: trackHeight)
                    .offset(y: trackOffset)

                Capsule()
                    .fill(PowerPalette.mint.opacity(0.22))
                    .frame(width: width * fraction, height: trackHeight)
                    .offset(y: trackOffset)

                // 刻度：每 5% 一格；接近当前值的刻度用薄荷色强调。
                ForEach(ticks, id: \.self) { tick in
                    let tickFraction = CGFloat(tick - 80) / 20
                    let active = abs(value - Double(tick)) < 0.5
                    Rectangle()
                        .fill(active ? PowerPalette.mint : Color.secondary.opacity(0.32))
                        .frame(width: 1, height: active ? 5 : 4)
                        .offset(
                            x: width * tickFraction - 0.5,
                            y: knobSize + 3
                        )
                }
                .allowsHitTesting(false)

                Circle()
                    .fill(Color.white)
                    .overlay(
                        Circle().stroke(PowerPalette.mint, lineWidth: 2)
                    )
                    .shadow(radius: 2, y: 1)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: width * fraction - knobSize / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let x = min(max(gesture.location.x, 0), width)
                        let raw = minimum + (x / max(width, 1)) * (maximum - minimum)
                        value = raw.rounded()
                    }
                    .onEnded { _ in onCommit(value) }
            )
        }
        .frame(height: 24)
    }
}

/// 17pt 白圆里的小转圈：一段圆弧匀速旋转。
/// 系统 `ProgressView` 在这个尺寸下线条太细、对比度太低，几乎看不见，所以自绘。
private struct MiniSpinner: View {
    @State private var angle: Double = 0

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(
                Color.black.opacity(0.55),
                style: StrokeStyle(lineWidth: 1.7, lineCap: .round)
            )
            .frame(width: 9, height: 9)
            .rotationEffect(.degrees(angle))
            .onAppear {
                withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                    angle = 360
                }
            }
    }
}

/// 顶栏低电量开关：胶囊里直接写「低电量」三字，点按即切换；
/// 开启时底色、描边和文字一起平滑过渡成琥珀黄，滑块同时从左侧滑到右侧。
/// 开关进行中（调用 pmset / 等待授权）时，滑块位置换成一个小转圈，避免状态来回跳。
private struct LowPowerPill: View {
    let isOn: Bool
    let isWorking: Bool
    let isInteractive: Bool
    let help: String
    let action: () -> Void

    /// 只有用户点过之后才开启动画：面板刚打开、状态从系统同步过来时不该看到滑动。
    @State private var animatesChanges = false

    private let width: CGFloat = 62
    private let height: CGFloat = 22
    private let knob: CGFloat = 17
    /// 滑块左右行程与文字左右偏移，由胶囊宽度推出，保证胶囊内两侧空间对称。
    private var travel: CGFloat { (width - knob) / 2 - 2 }
    private var textOffset: CGFloat { travel / 2 }

    var body: some View {
        ZStack {
            Capsule()
                .fill(isOn ? PowerPalette.amber : Color.secondary.opacity(0.16))
                .overlay(
                    Capsule().stroke(
                        isOn ? PowerPalette.amber.opacity(0.9) : Color.secondary.opacity(0.18),
                        lineWidth: 1
                    )
                )
                .shadow(color: isOn ? PowerPalette.amber.opacity(0.45) : .clear, radius: 6, y: 1)

            Text("低电量")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isOn ? Color.black.opacity(0.74) : Color.secondary)
                .offset(x: isOn ? -textOffset : textOffset)

            knobView
        }
        .frame(width: width, height: height)
        .contentShape(Capsule())
        .onTapGesture {
            guard !isWorking else { return }
            // 第一次交互后才让位置变化带上动画，避免打开面板时状态回填造成「跳一下」。
            animatesChanges = true
            action()
        }
        .opacity(isInteractive ? 1 : 0.45)
        .allowsHitTesting(isInteractive)
        // 滑块用弹性曲线走位，颜色跟着同一条曲线过渡，看起来是一次连贯的移动。
        .animation(animatesChanges ? .spring(response: 0.34, dampingFraction: 0.74) : nil, value: isOn)
        .animation(.easeOut(duration: 0.18), value: isWorking)
        .help(help)
        .accessibilityElement()
        .accessibilityLabel("低电量模式")
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(.isButton)
    }

    /// 滑块本体。
    ///
    /// 之前工作时是把圆形整个换成 `ProgressView`，视图身份变了，位置变化就没有过渡，
    /// 看起来是「等待结束后滑块直接闪到另一侧」。现在圆形始终在，转圈叠在它里面，
    /// 位移可以一路插值过去。
    private var knobView: some View {
        ZStack {
            Circle()
                .fill(Color.white)
                .shadow(color: .black.opacity(0.16), radius: 1.2, y: 0.6)
                .opacity(isWorking ? 0.92 : 1)

            if isWorking {
                // 自绘小转圈：系统的 ProgressView 在 17pt 白圆里对比度太低，几乎看不见。
                MiniSpinner()
            }
        }
        .frame(width: knob, height: knob)
        .offset(x: isOn ? travel : -travel)
    }
}

/// 自绘开关，避免原生 Toggle 在菜单栏面板 / 离屏渲染中的样式差异。
/// 自绘胶囊开关，避免原生 Toggle 在菜单栏面板 / 离屏渲染中的样式差异。
private struct CapsuleToggle: View {
    @Binding var isOn: Bool
    let label: String
    var onValue: String = "开启"
    var offValue: String = "关闭"

    private let width: CGFloat = 36
    private let height: CGFloat = 20
    private var knobSize: CGFloat { height - 4 }
    /// 用位移而不是 ZStack 的 alignment：对齐方式不可插值，切换时会直接跳到另一侧。
    private var travel: CGFloat { (width - knobSize) / 2 - 2 }

    var body: some View {
        ZStack {
            Capsule()
                .fill(isOn ? PowerPalette.mint : Color.secondary.opacity(0.28))
            Circle()
                .fill(Color.white)
                .frame(width: knobSize, height: knobSize)
                .shadow(radius: 1, y: 0.5)
                .offset(x: isOn ? travel : -travel)
        }
        .frame(width: width, height: height)
        .contentShape(Capsule())
        .onTapGesture { isOn.toggle() }
        .animation(.spring(response: 0.3, dampingFraction: 0.76), value: isOn)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? onValue : offValue)
    }
}

private struct StatCell: View {
    let title: String
    let value: String
    var tint: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint ?? Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

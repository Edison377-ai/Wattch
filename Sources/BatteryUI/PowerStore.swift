import BatteryCore
import Foundation
import SwiftUI

@MainActor
public final class PowerStore: ObservableObject {
    /// 原始快照：只用于状态判断（充电、电源接入、上限维持、百分比）。
    ///
    /// 刻意不用 `@Published`：它每秒都会变，而页面上一半的内容读的是 `displaySnapshot`。
    /// 两个属性都发布时，SwiftUI 每秒要把整棵树重算两遍；这里只在最后发布一次
    /// `displaySnapshot`，视图照样能读到最新的 `snapshot`（body 重算时取当前值）。
    public private(set) var snapshot: BatterySnapshot?
    /// 展示快照：SMC 数据按 1 秒刷新并平滑后的功率数据，只喂给页面上的数字与流向条。
    @Published public private(set) var displaySnapshot: BatterySnapshot?
    /// 电量百分比。同理不单独发布：它随 `displaySnapshot` 一起更新，
    /// 菜单栏那边本来也是定时器主动来读，不需要额外的失效通知。
    public private(set) var percent: Int = 0
    @Published public private(set) var chargeLimit: Int = 100
    @Published public private(set) var chargeLimitSupported: Bool = false
    @Published public private(set) var chargeLimitMessage: String?

    /// 是否接着电源适配器。
    ///
    /// 走 powerd 的提供电源类型这条快路径：插上适配器即刻为 true，不等 `IsCharging`
    /// 翻转（那要等 SMC 开始灌电流，常有几秒延迟），也不等慢吞吞的功率遥测。
    /// 菜单栏图标颜色只看这个值，所以插上就绿、拔掉就恢复。
    public private(set) var isOnACPower: Bool = false

    /// 最近一帧「端测量有效」的快照，用于拔插电源瞬间的功率兜底。
    private var lastGoodPower: BatterySnapshot?
    private var lastGoodPowerAt: Date = .distantPast

    /// SMC 展示层平滑器。原始快照不经过它，避免渐变影响充电状态与上限控制。
    private let smcSmoother = SMCPowerSmoother()
    /// SMC `PSTR`：整机实时功耗，更新频率远高于 AppleSmartBattery 的 60 秒采样。
    private let smcSystemPower = SMCSystemPowerReader()

    /// 用户上次设定的充电上限（跨启动保留，用于启动时把系统设置重新应用回去）。
    private static let limitDefaultsKey = "BatteryPower.chargeLimit"
    private var didReassertLimit = false
    /// 维持充电上限的节流时间：每 60 秒最多核对一次，避免频繁调用系统私有接口。
    private var lastLimitEnforce = Date.distantPast

    public init() {
        percent = BatteryReader.readPercent() ?? 0
        refreshAll()
    }

    /// 只刷新电源接入状态，开销极小。
    ///
    /// 插拔充电器时由电源状态回调第一时间调用，配合 `updateMenuBar()` 让图标立刻变色。
    public func refreshPowerSource() {
        if let onAC = PowerSourceProbe.isOnAC() {
            isOnACPower = onAC
        } else if let snapshot {
            isOnACPower = snapshot.externalConnected
        }
    }

    /// 面板打开时的高频采样：功耗与容量。
    ///
    /// 拔掉 / 插入电源的瞬间，IOKit 会短暂读不到电流，或者整个服务暂时不可用。
    /// 这里绝不用「读不到」去覆盖上一帧，否则界面上的瓦数会整块闪成 0；
    /// 端测量不可用时短时沿用上一帧的功率，等驱动恢复后再切回真实值。
    public func refreshPower() {
        guard let fresh = BatteryReader.read() else {
            PowerDiagnostics.log("READ_NIL 保留上一帧")
            return
        }

        let resolved: BatterySnapshot
        if fresh.hasUsablePowerReading {
            resolved = fresh
            lastGoodPower = fresh
            lastGoodPowerAt = Date()
        } else if let previous = lastGoodPower,
                  Date().timeIntervalSince(lastGoodPowerAt) < Self.staleReuseWindow {
            resolved = fresh.inheritingPower(from: previous)
            PowerDiagnostics.log(
                "STALE_REUSE ext=\(fresh.externalConnected) charging=\(fresh.isCharging)"
                + " volt=\(fresh.voltage) amp=\(fresh.instantAmperage) pct=\(fresh.percent)"
                + " load=\(fresh.systemLoadMilliwatts) in=\(fresh.systemPowerInMilliwatts)"
                + " batt=\(fresh.batteryTelemetryMilliwatts)"
                + " -> load=\(resolved.systemLoadMilliwatts) battery=\(resolved.batteryTelemetryMilliwatts)"
            )
        } else {
            resolved = fresh
            PowerDiagnostics.log(
                "STALE_NO_CACHE ext=\(fresh.externalConnected) volt=\(fresh.voltage) amp=\(fresh.instantAmperage)"
                + " load=\(fresh.systemLoadMilliwatts) in=\(fresh.systemPowerInMilliwatts)"
                + " batt=\(fresh.batteryTelemetryMilliwatts)"
            )
        }

        if resolved.externalConnected != lastExternalConnected {
            PowerDiagnostics.log(
                "POWER_STATE externalConnected=\(resolved.externalConnected)"
                + " charging=\(resolved.isCharging) volt=\(resolved.voltage) amp=\(resolved.instantAmperage)"
            )
            lastExternalConnected = resolved.externalConnected
        }

        snapshot = resolved
        percent = resolved.percent
        ChargeHistoryStore.shared.record(percent: resolved.percent)
        let smc = smcSystemPower.readPowerSample()
        let batteryNetWatts = Self.batteryNetWatts(from: smc, snapshot: resolved)
        let systemWatts = Self.systemWattsForDisplay(from: smc, batteryNetWatts: batteryNetWatts)
        displaySnapshot = smcSmoother.displaySnapshot(
            from: resolved,
            systemPowerWatts: systemWatts,
            adapterPowerWatts: smc.adapterWatts,
            batteryNetWatts: batteryNetWatts
        )
        refreshPowerSource()
        enforceChargeLimit()
    }

    /// 用 SMC 功率键推导电池净功率：正数充电、负数放电。
    ///
    /// 具体分支见 `BatteryPowerResolver`：充电时用 `PDTR - PSTR`，放电时用 `PPBR`，
    /// 接电源但未开始充电时归零，避免把 `PPBR` 的 0.8 W 残值显示成「电池输出」。
    private static func batteryNetWatts(
        from sample: SMCPowerSample,
        snapshot: BatterySnapshot
    ) -> Double? {
        BatteryPowerResolver.netWatts(
            charging: snapshot.effectiveCharging,
            externalConnected: snapshot.externalConnected,
            terminalWatts: snapshot.batteryTerminalWatts,
            adapterWatts: sample.adapterWatts,
            systemWatts: sample.systemWatts,
            dischargeWatts: sample.batteryDischargeWatts
        )
    }

    /// 展示用整机功耗。
    ///
    /// 三个数字必须在同一时间窗内自洽，否则「大字」永远对不上「充电器 + 电池」：
    /// `PSTR` 报的是**上一秒窗口**的系统功耗，而 `PDTR` 是**当前窗口**的适配器输入，
    /// 两者天然相差一帧。电池既不充也不放时，没有任何量能桥接这个差，
    /// 面板就会稳定偏 1~2 W，而且随负载抖动看起来「总是对不上」。
    ///
    /// 所以统一由适配器输入推算：**系统 = 充电器 − 电池净功率**
    /// （充电时相减、电池补电时相加），三栏因此恒等；只有读不到适配器时才回退 `PSTR`。
    private static func systemWattsForDisplay(
        from sample: SMCPowerSample,
        batteryNetWatts: Double?
    ) -> Double? {
        guard let net = batteryNetWatts else { return sample.systemWatts }
        let adapter = sample.adapterWatts ?? 0
        if adapter > 0.05 {
            return max(0, adapter - net)
        }
        // 未接电源时整机负载就等于电池输出，不必再看 PSTR。
        if net < -0.05 { return -net }
        return sample.systemWatts
    }

    /// 端测量失效后，最多沿用上一帧功率的时长。
    /// 覆盖系统遥测约 60 秒才发布一次的空窗，同时避免唤醒后拿几小时前的旧值。
    private static let staleReuseWindow: TimeInterval = 300
    private var lastExternalConnected: Bool?

    /// 面板打开瞬间的完整采样，额外读取充电上限。
    public func refreshAll() {
        refreshPower()
        chargeLimitSupported = ChargeLimitController.shared.isSupported
        if let limit = ChargeLimitController.shared.currentLimit() {
            chargeLimit = limit
        }
        reassertSavedLimitIfNeeded()
    }

    /// 启动后第一次读取时，如果系统里的上限和用户上次设定不一致（例如被 macOS 重置、
    /// 或「充满一次」的临时覆盖），主动把用户的上限写回去。只在启动后做一次，避免和
    /// 系统的临时行为互相打架。
    private func reassertSavedLimitIfNeeded() {
        guard !didReassertLimit else { return }
        didReassertLimit = true
        guard chargeLimitSupported,
              let saved = UserDefaults.standard.object(forKey: Self.limitDefaultsKey) as? Int,
              saved >= 80, saved <= 100,
              saved != chargeLimit else { return }
        switch ChargeLimitController.shared.apply(limit: saved) {
        case .applied(let value), .clamped(let value):
            chargeLimit = value
        case .unsupported, .failed:
            break
        }
    }

    /// 面板收起时的 5 秒心跳：刷新电量与**充电状态**，不做 SMC 功耗采样。
    ///
    /// 这里必须整份读一次快照，而不是只读百分比：菜单栏的闪电图标依赖
    /// `snapshot.effectiveCharging`。`IsCharging` 是在插上电源几秒后才翻转的，
    /// 那一刻没有任何通知，只读百分比会让 `charging` 一直停在旧值——图标始终没有闪电，
    /// 直到打开面板触发一次完整采样才补上。完整读取约 0.2 ms，5 秒一次可以忽略。
    public func refreshPercent() {
        if let fresh = BatteryReader.read() {
            snapshot = fresh
            percent = fresh.percent
            ChargeHistoryStore.shared.record(percent: fresh.percent)
        } else if let value = BatteryReader.readPercent() {
            percent = value
            ChargeHistoryStore.shared.record(percent: value)
        }
        enforceChargeLimit()
        // 顺带对齐电源状态，万一漏掉了插拔回调，图标最多晚 5 秒自我纠正。
        refreshPowerSource()
    }

    // MARK: - 充电上限的自动维持

    /// 是否已到上限、且充电确实已经停下（未接电源、或系统仍在收尾充电时都不算）。
    public var isChargePaused: Bool {
        chargeLimitSupported
            && snapshot?.externalConnected == true
            && percent >= chargeLimit
            && snapshot?.effectiveCharging != true
    }

    /// 「到上限自动停、回落自动充」的当前状态文案。
    public var chargeGuardText: String {
        guard chargeLimitSupported else { return "本机不支持充电上限控制" }
        guard snapshot?.externalConnected == true else {
            return "未接电源，接上后充至 \(chargeLimit)% 自动停止"
        }
        if percent >= chargeLimit {
            // 到上限后系统可能还有一段「收尾充电」，此时不能写成已停止。
            return snapshot?.effectiveCharging == true
                ? "已达上限 \(chargeLimit)%（当前 \(percent)%），系统正在收尾充电"
                : "已达上限 \(chargeLimit)%（当前 \(percent)%），充电已停止；回落后自动恢复"
        }
        if snapshot?.effectiveCharging == true {
            return "充电中，到达 \(chargeLimit)% 后自动停止"
        }
        return "低于上限 \(chargeLimit)%，回充至上限后自动停止"
    }

    /// 维持充电上限：系统里的上限若被重置（例如「充满一次」校准或别的设置改动），
    /// 就把它写回用户设定的值。充电的启停由系统按该上限执行：到上限停止，回落后恢复。
    private func enforceChargeLimit() {
        guard didReassertLimit, chargeLimitSupported else { return }
        guard Date().timeIntervalSince(lastLimitEnforce) > 60 else { return }
        lastLimitEnforce = Date()
        guard let systemLimit = ChargeLimitController.shared.currentLimit(),
              systemLimit != chargeLimit else { return }
        switch ChargeLimitController.shared.apply(limit: chargeLimit) {
        case .applied, .clamped:
            PowerDiagnostics.log("CHARGELIMIT 重新写回 \(chargeLimit)%（系统值 \(systemLimit)%）")
        case .unsupported:
            PowerDiagnostics.log("CHARGELIMIT 写回失败：本机不支持")
        case .failed(let message):
            PowerDiagnostics.log("CHARGELIMIT 写回失败：\(message)")
        }
    }

    /// 仅供 BatteryPreview 预览工具注入假数据，App 本身不会调用。
    public func applyPreviewSnapshot(_ value: BatterySnapshot) {
        smcSmoother.reset()
        // 先写不发布的字段，最后写 `displaySnapshot`，保证视图重算时读到的都是一致的。
        snapshot = value
        percent = value.percent
        displaySnapshot = value
    }

    public func setChargeLimit(_ requested: Int) {
        switch ChargeLimitController.shared.apply(limit: requested) {
        case .applied(let value):
            chargeLimit = value
            chargeLimitMessage = nil
            UserDefaults.standard.set(value, forKey: Self.limitDefaultsKey)
        case .clamped(let value):
            chargeLimit = value
            chargeLimitMessage = "macOS 只接受 80~100%，已按 \(value)% 应用"
            UserDefaults.standard.set(value, forKey: Self.limitDefaultsKey)
        case .unsupported:
            chargeLimitMessage = "当前系统不支持设置充电上限"
        case .failed(let message):
            chargeLimitMessage = "设置失败：\(message)"
        }
    }
}

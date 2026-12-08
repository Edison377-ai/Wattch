import Foundation

/// SMC 功率数据的展示层平滑器。
///
/// 数据链路上的分工：
/// - `BatterySnapshot`（原始快照）继续承载充电状态、电源接入、充电上限判断；
/// - 本类只产出用于页面展示的快照，把 SMC `PSTR`（整机）、`PDTR`（适配器输入）
///   和电池净功率做成平滑渐变，让功率数字和流向条在负载突变时自然过渡。
///
/// 采用指数平滑而不是滑动窗口：O(1) 内存、无数组分配，适合面板展开时的 1 秒定时器。
/// 正常采样时用 1.0 秒时间常数；电源状态或电流方向变化时缩短到 0.12 秒，
/// 避免短时间内显示与真实供电方向相反的画面；休眠唤醒等长时间间隔直接吸附到目标。
public final class SMCPowerSmoother {
    /// 正常采样的时间常数。1 秒定时器下每帧向目标推进约 63%，
    /// 约 3 秒收敛到新负载，避免单帧跳变过大。
    public static let normalTimeConstant: TimeInterval = 1.0
    /// 电源插入 / 拔出、充放电方向翻转时的快速收敛时间常数。
    public static let transitionTimeConstant: TimeInterval = 0.12

    /// 异常 SMC 读数的展示上限（500 W），防止脏数据把流向条冲到满格甚至溢出。
    private static let maxAbsoluteMilliwatts = 500_000.0
    /// 超过这个间隔视为休眠唤醒，直接吸附到新目标。
    private static let snapInterval: TimeInterval = 5

    private var smoothedMilliwatts: Double?
    private var smoothedSystemMilliwatts: Double?
    private var smoothedAdapterMilliwatts: Double?
    private var smoothedBatteryNetMilliwatts: Double?
    private var lastUpdateAt: Date?
    private var lastExternalConnected: Bool?
    private var lastDirection: Int?

    public init() {}

    /// 丢弃历史值。预览工具注入假数据、或数据源刚恢复时调用。
    public func reset() {
        smoothedMilliwatts = nil
        smoothedSystemMilliwatts = nil
        smoothedAdapterMilliwatts = nil
        smoothedBatteryNetMilliwatts = nil
        lastUpdateAt = nil
        lastExternalConnected = nil
        lastDirection = nil
    }

    /// 根据原始快照产出平滑后的展示快照。
    ///
    /// - 参数 `raw`: 本轮 IOKit 读到的原始快照（可能已经做过「沿用上一帧功率」兜底）。
    /// - 参数 `systemPowerWatts`: SMC `PSTR` 整机功耗；nil 时沿用推导值。
    /// - 参数 `adapterPowerWatts`: SMC `PDTR` 适配器输入功率；nil 时沿用旧遥测。
    /// - 参数 `batteryNetWatts`: SMC 推导的电池净功率，正数充电、负数放电；nil 时沿用端测量。
    /// - 参数 `now`: 便于诊断与离线验证时注入固定时间。
    public func displaySnapshot(
        from raw: BatterySnapshot,
        now: Date = Date(),
        systemPowerWatts: Double? = nil,
        adapterPowerWatts: Double? = nil,
        batteryNetWatts: Double? = nil
    ) -> BatterySnapshot {
        // 电压是 SMC 端测量的基准；读不到就退回原始快照，不拿旧值冒充实时数据。
        guard raw.voltage > 0 else {
            reset()
            return raw
        }

        let terminalTarget = Self.clamp(Double(raw.voltage) * Double(raw.instantAmperage) / 1_000.0)
        let batteryTarget = batteryNetWatts.map { Self.clamp($0 * 1_000.0) }
        let directionSource = batteryTarget ?? terminalTarget
        let direction = directionSource > 5 ? 1 : (directionSource < -5 ? -1 : 0)

        let stateChanged = raw.externalConnected != lastExternalConnected
            || (lastDirection != nil && direction != 0 && lastDirection != direction)
        let timeConstant = stateChanged ? Self.transitionTimeConstant : Self.normalTimeConstant

        let dt = lastUpdateAt.map { max(0, now.timeIntervalSince($0)) } ?? Self.snapInterval
        let alpha = dt >= Self.snapInterval ? 1 : 1 - exp(-dt / timeConstant)

        let current = smoothedMilliwatts ?? terminalTarget
        let value = Self.clamp(current + (terminalTarget - current) * alpha)
        smoothedMilliwatts = value

        lastUpdateAt = now
        lastExternalConnected = raw.externalConnected
        if direction != 0 { lastDirection = direction }

        // PSTR / PDTR 没有方向，读不到时清掉历史，恢复后首帧直接吸附。
        var smoothedSystemLoad: Int?
        if let target = systemPowerWatts, target.isFinite, target > 0 {
            let targetMilliwatts = Self.clamp(target * 1_000.0)
            let current = smoothedSystemMilliwatts ?? targetMilliwatts
            let next = Self.clamp(current + (targetMilliwatts - current) * alpha)
            smoothedSystemMilliwatts = next
            smoothedSystemLoad = Int(next.rounded())
        } else {
            smoothedSystemMilliwatts = nil
        }

        var smoothedAdapterInput: Int?
        if let target = adapterPowerWatts, target.isFinite, target >= 0 {
            let targetMilliwatts = Self.clamp(target * 1_000.0)
            let current = smoothedAdapterMilliwatts ?? targetMilliwatts
            let next = Self.clamp(current + (targetMilliwatts - current) * alpha)
            smoothedAdapterMilliwatts = next
            smoothedAdapterInput = Int(next.rounded())
        } else {
            smoothedAdapterMilliwatts = nil
        }

        var smoothedBatteryNet: Int?
        if let target = batteryTarget {
            let current = smoothedBatteryNetMilliwatts ?? target
            let next = Self.clamp(current + (target - current) * alpha)
            smoothedBatteryNetMilliwatts = next
            smoothedBatteryNet = Int(next.rounded())
        } else {
            smoothedBatteryNetMilliwatts = nil
        }

        // 净功率与端功率都由展示快照统一换算成电流，保证读数一致。
        let displayMilliwatts = smoothedBatteryNet ?? Int(value.rounded())
        return raw.displaySnapshot(
            terminalMilliwatts: displayMilliwatts,
            systemLoadMilliwatts: smoothedSystemLoad,
            chargerInputMilliwatts: smoothedAdapterInput,
            batteryNetMilliwatts: smoothedBatteryNet
        )
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(-maxAbsoluteMilliwatts, min(maxAbsoluteMilliwatts, value))
    }
}

import Foundation

/// 电池净功率的判定规则（正数=充入电池，负数=电池输出）。
///
/// 背景：SMC 的 `PPBR` 只在真正放电时才可信。接上电源后，即使正在 20 W 充电，
/// 它也会稳定吐出 1 W 以内的残值（实测 0.82~0.84 W）。把这个残值当成「电池在放电」，
/// 面板就会在「接着电源、尚未开始充电」或「某一帧读不到 `PDTR` / `PSTR`」时
/// 显示「电池输出 0.8 W」，并且把「充入电池」那一栏顶掉。
///
/// 因此判定顺序固定为：
/// 1. 正在充电 → `PDTR − PSTR`（适配器输入扣掉系统侧功耗），负值夹到 0；
/// 2. 端实测明确在放电 → 以端实测为准（响应最快，也能识别适配器功率不足时的补电）；
/// 3. 接着电源但端实测近乎为零 → 视为静止，返回 0，不让 `PPBR` 残值冒充满电功率；
/// 4. 用电池供电 → 取 `PPBR`，读不到时退回端实测。
public enum BatteryPowerResolver {
    /// 低于这个功率视为静止。读表噪声与 `PPBR` 残值都在 1 W 以内，
    /// 2 W 的阈值既能滤掉它们，又不会漏掉真实的低功率输出。
    public static let idleFloorWatts: Double = 2.0

    public static func netWatts(
        charging: Bool,
        externalConnected: Bool,
        terminalWatts: Double,
        adapterWatts: Double?,
        systemWatts: Double?,
        dischargeWatts: Double?
    ) -> Double? {
        if charging {
            if let adapterWatts, let systemWatts {
                return max(0, adapterWatts - systemWatts)
            }
            // 适配器或系统侧读数缺失：只有明确在放电时才用 `PPBR` 兜底，
            // 否则留着 nil，让调用方沿用上一帧，避免瞬间翻成「电池输出」。
            if let dischargeWatts, dischargeWatts > idleFloorWatts {
                return -dischargeWatts
            }
            return nil
        }

        if terminalWatts < -idleFloorWatts {
            return terminalWatts
        }

        if externalConnected {
            // 接电源但没在充电：只有明显大于噪声的 `PPBR` 才算真实输出（适配器补电）。
            if let dischargeWatts, dischargeWatts > idleFloorWatts {
                return -dischargeWatts
            }
            return 0
        }

        if let dischargeWatts, dischargeWatts > idleFloorWatts {
            return -dischargeWatts
        }
        return min(0, terminalWatts)
    }
}

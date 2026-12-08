import Foundation
import IOKit.ps

/// 「现在是不是接着电源适配器」的快速探测。
///
/// 电池节点里的 `IsCharging` 要等 SMC 真正开始向电池灌电流才翻转，插上充电器后
/// 常有几秒延迟；`PowerTelemetryData` 里的功率更是几十秒才发布一次。这两者都不适合
/// 决定「插上了没有」。
///
/// powerd 的提供电源类型（`IOPSGetProvidingPowerSourceType`）在适配器被识别到的瞬间
/// 就会变，插拔都是即时的，读一次只是取一个已缓存的值，没有 IO 开销。
public enum PowerSourceProbe {
    /// 当前是否由适配器供电。读不到（极少数无电池机型/服务未就绪）时返回 nil。
    public static func isOnAC() -> Bool? {
        guard let raw = IOPSGetProvidingPowerSourceType(nil) else { return nil }
        switch raw.takeUnretainedValue() as String {
        case kIOPSACPowerValue: return true
        case kIOPSBatteryPowerValue: return false
        default: return nil
        }
    }
}

import Foundation
import IOKit

/// 一次采样的电池与电源状态。
public struct BatterySnapshot {
    public let percent: Int
    public let cycleCount: Int
    public let designCapacity: Int      // mAh
    public let fullChargeCapacity: Int  // mAh，当前实际满充容量
    public let remainingCapacity: Int   // mAh
    public let voltage: Int             // mV
    public let instantAmperage: Int     // mA，负数表示放电
    public let isCharging: Bool
    public let externalConnected: Bool
    public let systemLoadMilliwatts: Int
    public let systemPowerInMilliwatts: Int
    public let batteryTelemetryMilliwatts: Int // 负数表示电池在向系统供电
    public let adapterInputMilliwatts: Int
    public let adapterWatts: Int
    public let adapterDescription: String?
    public let minutesToEmpty: Int
    public let minutesToFull: Int
    /// 电池温度（℃）。读不到时为 nil，界面显示占位符而不是假的 0℃。
    public let batteryTemperatureCelsius: Double?

    public init(
        percent: Int,
        cycleCount: Int,
        designCapacity: Int,
        fullChargeCapacity: Int,
        remainingCapacity: Int,
        voltage: Int,
        instantAmperage: Int,
        isCharging: Bool,
        externalConnected: Bool,
        systemLoadMilliwatts: Int,
        systemPowerInMilliwatts: Int,
        batteryTelemetryMilliwatts: Int,
        adapterInputMilliwatts: Int,
        adapterWatts: Int,
        adapterDescription: String?,
        minutesToEmpty: Int,
        minutesToFull: Int,
        batteryTemperatureCelsius: Double? = nil
    ) {
        self.percent = percent
        self.cycleCount = cycleCount
        self.designCapacity = designCapacity
        self.fullChargeCapacity = fullChargeCapacity
        self.remainingCapacity = remainingCapacity
        self.voltage = voltage
        self.instantAmperage = instantAmperage
        self.isCharging = isCharging
        self.externalConnected = externalConnected
        self.systemLoadMilliwatts = systemLoadMilliwatts
        self.systemPowerInMilliwatts = systemPowerInMilliwatts
        self.batteryTelemetryMilliwatts = batteryTelemetryMilliwatts
        self.adapterInputMilliwatts = adapterInputMilliwatts
        self.adapterWatts = adapterWatts
        self.adapterDescription = adapterDescription
        self.minutesToEmpty = minutesToEmpty
        self.minutesToFull = minutesToFull
        self.batteryTemperatureCelsius = batteryTemperatureCelsius
    }

    /// 电池端实测功率 = 电压(mV) × 电流(mA) / 1e6，单位 W。
    /// 负数表示放电，正数表示充电。这是最快、最可靠的信号（刷新远快于系统遥测）。
    public var batteryTerminalWatts: Double {
        Double(voltage) * Double(instantAmperage) / 1_000_000.0
    }

    /// 实际是否正在充电。
    ///
    /// 拔掉电源的瞬间 `IsCharging` 常残留为 true，配合端电流方向判断才不会显示「充电中」。
    public var effectiveCharging: Bool {
        guard externalConnected else { return false }
        // 拔电瞬间 `IsCharging` 会残留一两秒，靠电流方向兜底；
        // 但充电时电流偶尔会小幅回落到 -10~-30 mA，用 0 当阈值会把闪电闪掉，
        // 所以只在明显放电（< -50 mA）时判定为未充电。
        if instantAmperage < -50 { return false }
        return isCharging
    }

    /// 遥测里的电池功率（W）。负数=放电，正数=充电。
    private var telemetryBatteryWatts: Double {
        Double(batteryTelemetryMilliwatts) / 1000.0
    }

    /// 电池放电功率：电池向系统供电（>0 表示正在放电）。
    ///
    /// 系统遥测（`BatteryPower`）刷新很慢，拔掉充电器的瞬间还会残留旧的充电值；
    /// 因此以端电压×电流的实测方向为准：端实测明确在充电时直接判 0，方向一致时才采用遥测幅值。
    public var batteryDischargingWatts: Double {
        let terminal = -batteryTerminalWatts
        let telemetry = -telemetryBatteryWatts
        if terminal > 0.05 {
            let value = telemetry > 0.05 ? telemetry : terminal
            // 接着电源时，1 W 以内只是读表残值：SMC `PPBR` 在充电态会稳定吐 0.8 W，
            // 端电流也会在 0 附近抖动。这一档不能显示成「电池在输出」，
            // 否则会把「充入电池」顶掉；真实补电都在数瓦以上，不受影响。
            if externalConnected && value < BatteryPowerResolver.idleFloorWatts { return 0 }
            return value
        }
        if terminal < -0.05 { return 0 }
        return max(0, telemetry)
    }

    /// 电池充电功率：充电器流入电池的功率（>0 表示正在充电）。
    /// 未接电源时不可能充电，直接返回 0，避免遥测残留值造成误显示。
    public var batteryChargingWatts: Double {
        guard externalConnected else { return 0 }
        let terminal = batteryTerminalWatts
        let telemetry = telemetryBatteryWatts
        if terminal > 0.05 { return telemetry > 0.05 ? telemetry : terminal }
        if terminal < -0.05 { return 0 }
        return max(0, telemetry)
    }

    /// 充电器送入机器的总功率（优先用系统遥测 SystemPowerIn，不含适配器自身损耗）。
    /// 遥测为 0 但确实接着电源时，退回用 PD 输入功率估算，避免整块显示为 0。
    public var chargerTotalWatts: Double {
        guard externalConnected else { return 0 }
        let telemetry = max(0, Double(systemPowerInMilliwatts) / 1000.0)
        if telemetry > 0.05 { return telemetry }
        return max(0, Double(adapterInputMilliwatts) / 1000.0)
    }

    /// 充电器中直接供系统使用的功率 = 充电器总功率 − 充入电池的功率。
    /// 充电时充电器功率会大于系统负载，差额就是流向电池的部分。
    public var chargerSystemWatts: Double {
        max(0, chargerTotalWatts - batteryChargingWatts)
    }

    /// 系统当前总功耗。优先使用 Apple 电源遥测的 SystemLoad；
    /// 遥测无效（为 0 或回绕成负数）时，用两端实测功率推算，避免显示 0。
    public var systemPowerWatts: Double {
        let telemetry = Double(systemLoadMilliwatts) / 1000.0
        if telemetry > 0.05 { return telemetry }
        return batteryDischargingWatts + chargerSystemWatts
    }

    /// 这次采样是否给出了可用的功率读数。
    ///
    /// 拔掉 / 插入电源的瞬间，电池服务会短暂重新枚举，此时电压或电流可能读到 0；
    /// 直接采信就会让界面上所有瓦数同时变成 0。
    public var hasUsablePowerReading: Bool {
        voltage > 0 && instantAmperage != 0
    }

    /// 端测量暂不可用时，沿用上一帧的功率字段。
    ///
    /// 拔电瞬间的物理事实是「负载不变、改由电池供电」，所以跨电源状态时按这个规律补全，
    /// 而不是简单复制旧的充电拆分（那样会显示成还在充电）。
    public func inheritingPower(from previous: BatterySnapshot) -> BatterySnapshot {
        let prevLoad = previous.systemLoadMilliwatts > 0
            ? previous.systemLoadMilliwatts
            : Int((previous.sourceTotalWatts * 1000).rounded())

        var load = prevLoad
        var powerIn = previous.systemPowerInMilliwatts
        var batteryPower = previous.batteryTelemetryMilliwatts

        if externalConnected != previous.externalConnected {
            if externalConnected {
                // 刚插上电源：负载不变，进电侧尚不可知，交给 PD 输入估算。
                powerIn = 0
                batteryPower = 0
            } else {
                // 刚拔掉电源：全部负载转由电池承担。
                powerIn = 0
                batteryPower = -load
            }
        } else if batteryPower == 0 {
            // 上一帧遥测同样没给出电池功率时，按端测量的方向补齐。
            if previous.batteryDischargingWatts > 0.05 {
                batteryPower = -load
            } else if previous.batteryChargingWatts > 0.05 {
                batteryPower = Int((previous.batteryChargingWatts * 1000).rounded())
            }
        }

        if load <= 0 { load = prevLoad }

        return BatterySnapshot(
            percent: percent,
            cycleCount: cycleCount,
            designCapacity: designCapacity,
            fullChargeCapacity: fullChargeCapacity,
            remainingCapacity: remainingCapacity,
            voltage: voltage,
            instantAmperage: instantAmperage,
            isCharging: isCharging,
            externalConnected: externalConnected,
            systemLoadMilliwatts: load,
            systemPowerInMilliwatts: powerIn,
            batteryTelemetryMilliwatts: batteryPower,
            adapterInputMilliwatts: adapterInputMilliwatts,
            adapterWatts: adapterWatts,
            adapterDescription: adapterDescription,
            minutesToEmpty: minutesToEmpty,
            minutesToFull: minutesToFull,
            batteryTemperatureCelsius: batteryTemperatureCelsius
        )
    }

    /// 生成只用于展示的快照：把电源遥测字段换成 SMC 端测量值。
    ///
    /// 原始快照里的 `IsCharging` / `ExternalConnected` / 百分比保持不变，所以充电状态、
    /// 上限维持、菜单栏颜色这些判断完全不受平滑影响。这里只重写页面上的瓦数与流向条：
    /// - 电池功率直接取 SMC 平滑净功率；
    /// - 系统功耗优先用传入的 SMC `PSTR` 整机功耗，读不到时才按
    ///   「充电器输入 − 电池端功率」推导，未接电源时就是电池输出；
    /// - 充电器输入优先用 SMC `PDTR`，缺失时才退回旧遥测 / PD 实测。
    public func displaySnapshot(
        terminalMilliwatts: Int,
        systemLoadMilliwatts: Int? = nil,
        chargerInputMilliwatts: Int? = nil,
        batteryNetMilliwatts: Int? = nil
    ) -> BatterySnapshot {
        let fallbackAdapterWatts = Double(max(0, adapterInputMilliwatts)) / 1_000.0
        let telemetryInputWatts = Double(max(0, systemPowerInMilliwatts)) / 1_000.0
        let chargerWatts: Double
        if let chargerInputMilliwatts {
            chargerWatts = externalConnected
                ? Double(max(0, chargerInputMilliwatts)) / 1_000.0
                : 0
        } else {
            chargerWatts = externalConnected
                ? (fallbackAdapterWatts > 0.05 ? fallbackAdapterWatts : telemetryInputWatts)
                : 0
        }

        let rawNetWatts = batteryNetMilliwatts.map { Double($0) / 1_000.0 }
            ?? Double(terminalMilliwatts) / 1_000.0
        // 接着电源时，1 W 以内的负值只是读表残值：SMC `PPBR` 在充电态会稳定输出
        // 约 0.8 W，端电流也会在 0 附近来回抖。把它当成「电池在输出」会顶掉
        // 「充入电池」那一栏，所以这里统一归零；真实的补电都是数瓦以上，不受影响。
        let netWatts: Double
        if externalConnected,
           rawNetWatts < 0,
           abs(rawNetWatts) < BatteryPowerResolver.idleFloorWatts {
            netWatts = 0
        } else {
            netWatts = rawNetWatts
        }

        // 充电器输入有效时，电池端充电功率不可能超过它；异常读数夹到输入值。
        // 输入读数为 0 时不能反过来把真实的电池充电功率抹掉。
        let boundedTerminalWatts = externalConnected && netWatts > 0 && chargerWatts > 0.05
            ? min(netWatts, chargerWatts)
            : netWatts
        let boundedMilliwatts = Int((boundedTerminalWatts * 1_000.0).rounded())
        let displayAmperage = Int(
            (boundedTerminalWatts * 1_000_000.0 / Double(max(1, voltage))).rounded()
        )
        let derivedLoadWatts = max(0, chargerWatts - boundedTerminalWatts)
        // SMC 的 PSTR 是整机功耗，优先于由充放电拆分推导出的负载；读不到时自动退回推导值。
        let finalLoadMilliwatts = systemLoadMilliwatts.map { max(0, $0) }
            ?? Int((derivedLoadWatts * 1_000.0).rounded())

        return BatterySnapshot(
            percent: percent,
            cycleCount: cycleCount,
            designCapacity: designCapacity,
            fullChargeCapacity: fullChargeCapacity,
            remainingCapacity: remainingCapacity,
            voltage: voltage,
            instantAmperage: displayAmperage,
            isCharging: isCharging,
            externalConnected: externalConnected,
            systemLoadMilliwatts: finalLoadMilliwatts,
            systemPowerInMilliwatts: externalConnected ? Int((chargerWatts * 1_000.0).rounded()) : 0,
            batteryTelemetryMilliwatts: boundedMilliwatts,
            adapterInputMilliwatts: Int((chargerWatts * 1_000.0).rounded()),
            adapterWatts: adapterWatts,
            adapterDescription: adapterDescription,
            minutesToEmpty: minutesToEmpty,
            minutesToFull: minutesToFull,
            batteryTemperatureCelsius: batteryTemperatureCelsius
        )
    }

    /// 系统负载的两个来源：电池放电 + 充电器供系统（两者之和约等于 SystemLoad）。
    public var sourceTotalWatts: Double {
        batteryDischargingWatts + chargerSystemWatts
    }

    public var batteryShare: Double {
        guard sourceTotalWatts > 0 else { return 0 }
        return batteryDischargingWatts / sourceTotalWatts
    }

    public var chargerShare: Double {
        guard sourceTotalWatts > 0 else { return 0 }
        return chargerSystemWatts / sourceTotalWatts
    }

    public var healthPercent: Int {
        guard designCapacity > 0 else { return 0 }
        return Int((Double(fullChargeCapacity) / Double(designCapacity) * 100).rounded())
    }

    public var batterySymbol: String {
        if effectiveCharging { return "battery.100percent.bolt" }
        switch percent {
        case 0..<20:  return "battery.0percent"
        case 20..<40: return "battery.25percent"
        case 40..<60: return "battery.50percent"
        case 60..<80: return "battery.75percent"
        default:      return "battery.100percent"
        }
    }
}

/// 通过 IOKit 直接读取 AppleSmartBattery，不依赖任何第三方库。
public enum BatteryReader {
    public static func read() -> BatterySnapshot? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        )
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        func raw(_ key: String) -> CFTypeRef? {
            IORegistryEntryCreateCFProperty(
                service,
                key as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue()
        }

        func number(_ key: String) -> Int {
            (raw(key) as? NSNumber)?.intValue ?? 0
        }

        func boolean(_ key: String) -> Bool {
            (raw(key) as? NSNumber)?.boolValue ?? false
        }

        func table(_ key: String) -> [String: Any] {
            (raw(key) as? [String: Any]) ?? [:]
        }

        func int(_ key: String, in container: [String: Any]) -> Int {
            (container[key] as? NSNumber)?.intValue ?? 0
        }

        let telemetry = table("PowerTelemetryData")
        let batteryData = table("BatteryData")
        let distribution = table("PowerDistribution")
        let adapter = table("AdapterDetails")

        // 拔插电源的瞬间 PowerTelemetryData 可能整个读空；此时顶层还有同名的
        // SystemLoad / SystemPowerIn / BatteryPower，退回顶层能避免全部功率读成 0。
        let telemetryUsable = !telemetry.isEmpty
        func powerValue(_ key: String) -> Int {
            telemetryUsable ? int(key, in: telemetry) : number(key)
        }

        func firstPositive(_ values: Int...) -> Int {
            for value in values where value > 0 { return value }
            return 0
        }

        func firstNonZero(_ values: Int...) -> Int {
            for value in values where value != 0 { return value }
            return 0
        }

        let percentCandidateRaw = firstNonZero(
            int("CurrentCapacity", in: batteryData),
            number("CurrentCapacity")
        )

        // 容量这几个键在不同机型 / 不同 macOS 版本上的有无并不一致：
        // Apple Silicon 上 `BatteryData` 里的 `AppleRaw*` 才是 mAh，顶层 `MaxCapacity`
        // 反而是 0~100 的百分比；而部分机器（如 MacBook Air M2 的报告）会把这些键
        // 读成 0，界面就整栏显示「0 mAh」。所以这里按可信度逐级回退，而不是只看两个键。
        var design = firstPositive(
            int("DesignCapacity", in: batteryData),
            number("DesignCapacity"),
            int("BatteryDesignCapacity", in: batteryData)
        )
        // 笔记本的设计容量都在数千 mAh；小于 1000 基本是误读了别的字段（例如百分比）。
        if design < 1000 { design = 0 }

        var full = firstPositive(
            // 实际满充容量：AppleRawMaxCapacity 最准，NominalChargeCapacity 是稳定的后备。
            int("AppleRawMaxCapacity", in: batteryData),
            int("NominalChargeCapacity", in: batteryData),
            int("FullChargeCapacity", in: batteryData),
            number("AppleRawMaxCapacity"),
            number("NominalChargeCapacity"),
            number("FullChargeCapacity")
        )
        // 顶层 MaxCapacity 在 Apple Silicon 上是百分比，只在明显是 mAh（≥1000）时才采用。
        if full <= 0, number("MaxCapacity") >= 1000 { full = number("MaxCapacity") }
        if full < 1000 { full = 0 }

        let remainingCandidate = firstNonZero(
            int("AppleRawCurrentCapacity", in: batteryData),
            int("RemainingCapacity", in: batteryData),
            number("AppleRawCurrentCapacity"),
            number("RemainingCapacity")
        )
        var remaining = max(0, remainingCandidate)
        // 兜底：剩余容量读不到但百分比正常时，用百分比 × 满充容量反推。
        if remaining == 0, full > 0, percentCandidateRaw > 0 {
            remaining = Int((Double(full) * Double(percentCandidateRaw) / 100).rounded())
        }

        // 拔电瞬间顶层属性可能读成 0，依次退回 BatteryData 里的同名值。
        let voltage = firstPositive(
            number("Voltage"),
            int("Voltage", in: batteryData),
            number("AppleRawBatteryVoltage"),
            int("AppleRawBatteryVoltage", in: batteryData)
        )
        let amperage = firstNonZero(
            number("InstantAmperage"),
            int("InstantAmperage", in: batteryData),
            number("Amperage"),
            int("Amperage", in: batteryData)
        )

        let adapterPower = int("IPDInputPower", in: distribution) > 0
            ? int("IPDInputPower", in: distribution)
            : int("Watts", in: adapter) * 1000

        let minutesToEmpty = int("AvgTimeToEmpty", in: batteryData) != 0
            ? int("AvgTimeToEmpty", in: batteryData)
            : number("AvgTimeToEmpty")

        let minutesToFull = int("AvgTimeToFull", in: batteryData) != 0
            ? int("AvgTimeToFull", in: batteryData)
            : number("AvgTimeToFull")

        // 极少数情况下 CurrentCapacity 读不到，用剩余容量 / 满充容量推算，避免闪成 0%。
        let percent = percentCandidateRaw > 0
            ? percentCandidateRaw
            : (full > 0 ? min(100, Int((Double(remaining) / Double(full) * 100).rounded())) : 0)

        return BatterySnapshot(
            percent: percent,
            cycleCount: number("CycleCount"),
            designCapacity: design,
            fullChargeCapacity: full,
            remainingCapacity: remaining,
            voltage: voltage,
            instantAmperage: amperage,
            isCharging: boolean("IsCharging"),
            externalConnected: boolean("ExternalConnected"),
            systemLoadMilliwatts: powerValue("SystemLoad"),
            systemPowerInMilliwatts: powerValue("SystemPowerIn"),
            batteryTelemetryMilliwatts: powerValue("BatteryPower"),
            adapterInputMilliwatts: adapterPower,
            adapterWatts: int("Watts", in: adapter),
            adapterDescription: adapter["Description"] as? String,
            minutesToEmpty: minutesToEmpty,
            minutesToFull: minutesToFull,
            batteryTemperatureCelsius: readPackTemperature()
        )
    }

    /// 读电池包温度（℃）。
    ///
    /// 温度不在 `AppleSmartBattery` 顶层，而在子节点 `AppleSmartBatteryPack` 的
    /// `BatteryData` 字典里。单位随机型不同：Apple Silicon 是 0.01 ℃（实测
    /// 2339 → 23.39 ℃），Intel 与部分老机型是 0.1 K。两种解释都试，取落在合理
    /// 温区的那一个，避免把 23 ℃ 显示成 -39 ℃。
    private static func readPackTemperature() -> Double? {
        var raw: Int?

        let pack = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
        if pack != 0 {
            defer { IOObjectRelease(pack) }
            let data = IORegistryEntryCreateCFProperty(
                pack, "BatteryData" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any]
            if let value = data?["Temperature"] as? NSNumber {
                raw = value.intValue
            }
        }

        // 少数机型把温度放在电池节点顶层。
        if raw == nil {
            let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if battery != 0 {
                defer { IOObjectRelease(battery) }
                let value = IORegistryEntryCreateCFProperty(
                    battery, "Temperature" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? NSNumber
                raw = value?.intValue
            }
        }

        guard let raw, raw > 0 else { return nil }

        let celsius = Double(raw) / 100.0
        if (-10...80).contains(celsius) { return celsius }

        let fromTenthKelvin = Double(raw) / 10.0 - 273.15
        if (-10...80).contains(fromTenthKelvin) { return fromTenthKelvin }

        return nil
    }

    /// 只读取电量百分比，供菜单栏在面板收起时低频刷新，开销远低于完整采样。
    public static func readPercent() -> Int? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        )
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        func number(_ key: String) -> Int {
            guard let value = IORegistryEntryCreateCFProperty(
                service,
                key as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? NSNumber else { return 0 }
            return value.intValue
        }

        let percent = number("CurrentCapacity")
        return percent > 0 ? percent : nil
    }
}

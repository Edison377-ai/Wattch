import Foundation
import IOKit
import BatteryCore

// `--mcl <百分比>`：写入系统充电上限，用于诊断电源管理状态（会改真实系统设置）。
if let index = CommandLine.arguments.firstIndex(of: "--mcl"),
   CommandLine.arguments.count > index + 1,
   let value = Int(CommandLine.arguments[index + 1]) {
    let controller = ChargeLimitController.shared
    print("before: enabled=\(controller.isEnabled()) limit=\(controller.currentLimit() ?? -1)")
    switch controller.apply(limit: value) {
    case .applied(let applied): print("applied=\(applied)")
    case .clamped(let applied): print("clamped=\(applied)")
    case .unsupported: print("unsupported")
    case .failed(let message): print("failed=\(message)")
    }
    Thread.sleep(forTimeInterval: 1.5)
    print("after: enabled=\(controller.isEnabled()) limit=\(controller.currentLimit() ?? -1)")
    exit(0)
}

// `--smc-trace`：验证 AppleSMC 的 PSTR 读取频率与数值。
if CommandLine.arguments.contains("--smc-trace") {
    let reader = SMCSystemPowerReader()
    for index in 0..<12 {
        let system = reader.readSystemPowerWatts().map { String(format: "%.2f", $0) } ?? "--"
        let adapter = reader.readAdapterInputWatts().map { String(format: "%.2f", $0) } ?? "--"
        let battery = reader.readBatteryDischargeWatts().map { String(format: "%.2f", $0) } ?? "--"
        print("\(String(format: "%02d", index)) PSTR=\(system)W PDTR=\(adapter)W PPBR=\(battery)W")
        Thread.sleep(forTimeInterval: 1.0)
    }
    exit(0)
}

// `--charging-cases`：验证「是否正在充电」的判定，重点是充电时电流小幅回落不能把闪电闪掉。
if CommandLine.arguments.contains("--charging-cases") {
    func snapshot(external: Bool, charging: Bool, amperage: Int) -> BatterySnapshot {
        BatterySnapshot(
            percent: 80, cycleCount: 100, designCapacity: 8694, fullChargeCapacity: 7405,
            remainingCapacity: 5900, voltage: 11600, instantAmperage: amperage,
            isCharging: charging, externalConnected: external,
            systemLoadMilliwatts: 0, systemPowerInMilliwatts: 0,
            batteryTelemetryMilliwatts: 0, adapterInputMilliwatts: 0,
            adapterWatts: 0, adapterDescription: nil, minutesToEmpty: 0, minutesToFull: 0
        )
    }

    let cases: [(String, BatterySnapshot, Bool)] = [
        ("充电中（+1500 mA）", snapshot(external: true, charging: true, amperage: 1500), true),
        ("充电中，电流小幅回落（-20 mA）", snapshot(external: true, charging: true, amperage: -20), true),
        ("拔电瞬间（IsCharging 残留，-1200 mA）", snapshot(external: true, charging: true, amperage: -1200), false),
        ("接电源但未充电（0 mA）", snapshot(external: true, charging: false, amperage: 0), false),
        ("未接电源（IsCharging 残留）", snapshot(external: false, charging: true, amperage: 500), false),
    ]

    var failures = 0
    for (name, value, expected) in cases {
        let actual = value.effectiveCharging
        if actual != expected { failures += 1 }
        print("\(actual == expected ? "OK  " : "FAIL") \(name) → \(actual)（期望 \(expected)）")
    }
    print(failures == 0 ? "全部通过" : "有 \(failures) 项不符合预期")
    exit(failures == 0 ? 0 : 1)
}

// `--raw-capacity`：把容量相关的原始键全部打印出来（顶层 + BatteryData），
// 用于排查「某机型容量显示 0 mAh」——不同机型/系统版本给出的键并不一致。
if CommandLine.arguments.contains("--raw-capacity") {
    func describe(_ value: Any?) -> String {
        guard let value else { return "nil" }
        if let number = value as? NSNumber {
            return "\(number) (\(String(cString: number.objCType)))"
        }
        return "\(value)"
    }

    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != 0 else {
        print("找不到 AppleSmartBattery 服务")
        exit(1)
    }
    defer { IOObjectRelease(service) }

    func raw(_ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }

    let batteryData = (raw("BatteryData") as? [String: Any]) ?? [:]
    let keys = [
        "DesignCapacity", "NominalChargeCapacity", "AppleRawMaxCapacity",
        "FullChargeCapacity", "MaxCapacity", "AppleRawCurrentCapacity",
        "RemainingCapacity", "CurrentCapacity", "CycleCount",
    ]

    print("=== 顶层 AppleSmartBattery ===")
    for key in keys {
        print("\(key.padding(toLength: 24, withPad: " ", startingAt: 0)) = \(describe(raw(key)))")
    }

    print()
    print("=== BatteryData（\(batteryData.count) 个键）===")
    for key in keys {
        print("\(key.padding(toLength: 24, withPad: " ", startingAt: 0)) = \(describe(batteryData[key]))")
    }

    let capacityKeys = batteryData.keys.filter { $0.localizedCaseInsensitiveContains("Capacity") }
    if !capacityKeys.isEmpty {
        print()
        print("=== BatteryData 里所有含 Capacity 的键 ===")
        for key in capacityKeys.sorted() {
            print("\(key.padding(toLength: 32, withPad: " ", startingAt: 0)) = \(describe(batteryData[key]))")
        }
    }

    if let snapshot = BatteryReader.read() {
        print()
        print("=== App 解析结果 ===")
        print("DESIGN=\(snapshot.designCapacity) FULL=\(snapshot.fullChargeCapacity)"
            + " REMAIN=\(snapshot.remainingCapacity) PERCENT=\(snapshot.percent)")
    }
    exit(0)
}

// `--read-bench`：量测一次完整采样里，注册表查找与各个属性的读取耗时。
if CommandLine.arguments.contains("--read-bench") {
    func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    let iterations = 100

    var start = now()
    for _ in 0..<iterations {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 { IOObjectRelease(service) }
    }
    print(String(format: "注册表查找           %7.3f ms/次", (now() - start) / Double(iterations)))

    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    let keys = [
        "PowerTelemetryData", "BatteryData", "PowerDistribution", "AdapterDetails",
        "InstantAmperage", "Voltage", "CurrentCapacity", "IsCharging",
        "ExternalConnected", "Temperature", "DesignCapacity",
    ]
    for key in keys {
        start = now()
        for _ in 0..<iterations {
            _ = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue()
        }
        print(String(format: "%-20@ %7.3f ms/次", key as NSString, (now() - start) / Double(iterations)))
    }
    IOObjectRelease(service)

    start = now()
    for _ in 0..<iterations { _ = BatteryReader.read() }
    print(String(format: "BatteryReader.read() %7.3f ms/次", (now() - start) / Double(iterations)))

    let smc = SMCSystemPowerReader()
    start = now()
    for _ in 0..<iterations { _ = smc.readPowerSample() }
    print(String(format: "SMC readPowerSample  %7.3f ms/次", (now() - start) / Double(iterations)))

    start = now()
    for _ in 0..<iterations { _ = PowerSourceProbe.isOnAC() }
    print(String(format: "PowerSourceProbe     %7.3f ms/次", (now() - start) / Double(iterations)))

    start = now()
    for _ in 0..<iterations { _ = ChargeLimitController.shared.currentLimit() }
    print(String(format: "ChargeLimit.current  %7.3f ms/次", (now() - start) / Double(iterations)))
    exit(0)
}

// `--power-cases`：验证电池净功率判定，重点是「接电源但未充电」时不能把 PPBR 残值当成输出。
if CommandLine.arguments.contains("--power-cases") {
    var failures = 0
    func check(
        _ name: String,
        charging: Bool,
        external: Bool,
        terminal: Double,
        adapter: Double?,
        system: Double?,
        discharge: Double?,
        expect: Double?
    ) {
        let value = BatteryPowerResolver.netWatts(
            charging: charging,
            externalConnected: external,
            terminalWatts: terminal,
            adapterWatts: adapter,
            systemWatts: system,
            dischargeWatts: discharge
        )
        let ok: Bool
        switch (value, expect) {
        case let (value?, expect?): ok = abs(value - expect) < 0.05
        case (nil, nil): ok = true
        default: ok = false
        }
        if !ok { failures += 1 }
        let shown = value.map { String(format: "%+.2f W", $0) } ?? "nil"
        let wanted = expect.map { String(format: "%+.2f W", $0) } ?? "nil"
        print("\(ok ? "PASS" : "FAIL") \(name): \(shown)（期望 \(wanted)）")
    }

    // 正在充电：PDTR − PSTR
    check("充电中 适配器 40 / 系统 20", charging: true, external: true,
          terminal: 21, adapter: 40, system: 20, discharge: 0.83, expect: 20)
    // 充电中但适配器读数缺失：不能退回 PPBR 的 0.83 W
    check("充电中 缺 PDTR（PPBR 残值 0.83）", charging: true, external: true,
          terminal: 21, adapter: nil, system: 20, discharge: 0.83, expect: nil)
    // 接电源、尚未开始充电（刚调高上限）：PPBR 残值不能显示成输出
    check("接电源 未充电（PPBR 残值 0.83）", charging: false, external: true,
          terminal: -0.8, adapter: 40, system: 20, discharge: 0.83, expect: 0)
    // 接电源、适配器功率不足，电池确实在补电
    check("接电源 电池补电 15 W", charging: false, external: true,
          terminal: -15, adapter: 20, system: 35, discharge: 15, expect: -15)
    // 拔电瞬间：端实测开始反向，PPBR 仍是旧值
    check("拔电瞬间 端实测 -30 W", charging: false, external: false,
          terminal: -30, adapter: 0, system: 0, discharge: 0.83, expect: -30)
    // 纯电池供电
    check("电池供电 20 W", charging: false, external: false,
          terminal: -20, adapter: nil, system: nil, discharge: 20, expect: -20)

    print(failures == 0 ? "\n全部通过" : "\n\(failures) 项失败")
    exit(failures == 0 ? 0 : 1)
}

// `--verify`：用构造数据验证各种异常遥测下的功率推导，不读真实硬件。
if CommandLine.arguments.contains("--verify") {
    func make(
        ext: Bool, volt: Int, amp: Int, systemLoad: Int, systemPowerIn: Int, batteryPower: Int,
        adapterInput: Int
    ) -> BatterySnapshot {
        BatterySnapshot(
            percent: 60, cycleCount: 100, designCapacity: 8694, fullChargeCapacity: 7868,
            remainingCapacity: 4700, voltage: volt, instantAmperage: amp,
            isCharging: false, externalConnected: ext,
            systemLoadMilliwatts: systemLoad, systemPowerInMilliwatts: systemPowerIn,
            batteryTelemetryMilliwatts: batteryPower, adapterInputMilliwatts: adapterInput,
            adapterWatts: 0, adapterDescription: nil, minutesToEmpty: 200, minutesToFull: 65535
        )
    }

    let cases: [(String, BatterySnapshot)] = [
        ("正常拔电", make(ext: false, volt: 11900, amp: -1500, systemLoad: 17850, systemPowerIn: 0, batteryPower: -17850, adapterInput: 0)),
        ("遥测全为0", make(ext: false, volt: 11900, amp: -1500, systemLoad: 0, systemPowerIn: 0, batteryPower: 0, adapterInput: 0)),
        ("SystemLoad负值", make(ext: false, volt: 11900, amp: -1500, systemLoad: -17850, systemPowerIn: 0, batteryPower: -17850, adapterInput: 0)),
        ("遥测残留充电值", make(ext: false, volt: 11900, amp: -1500, systemLoad: 17850, systemPowerIn: 0, batteryPower: 58000, adapterInput: 0)),
        ("正常充电", make(ext: true, volt: 12200, amp: 4800, systemLoad: 26000, systemPowerIn: 84600, batteryPower: 58600, adapterInput: 89200)),
        ("充电遥测为0", make(ext: true, volt: 12200, amp: 4800, systemLoad: 0, systemPowerIn: 0, batteryPower: 0, adapterInput: 89200)),
        ("充电器功率不足", make(ext: true, volt: 11900, amp: -1200, systemLoad: 45000, systemPowerIn: 30000, batteryPower: -15000, adapterInput: 30000))
    ]

    for (name, s) in cases {
        print(String(
            format: "%@ | 端=%+6.2fW 电池输出=%6.2f 充电器=%6.2f 充入电池=%6.2f 系统功耗=%6.2f",
            name, s.batteryTerminalWatts, s.batteryDischargingWatts,
            s.chargerTotalWatts, s.batteryChargingWatts, s.systemPowerWatts
        ))
    }

    // 第二组：拔插电源瞬间端测量读成 0，验证「沿用上一帧功率」的兜底。
    print("\n--- 拔插瞬间（端测量不可用）---")
    let chargingGood = make(
        ext: true, volt: 12634, amp: 4027, systemLoad: 31356,
        systemPowerIn: 84578, batteryPower: 53222, adapterInput: 92000
    )
    let unpluggedBroken = make(
        ext: false, volt: 0, amp: 0, systemLoad: 0,
        systemPowerIn: 0, batteryPower: 0, adapterInput: 0
    )
    let dischargingGood = make(
        ext: false, volt: 12008, amp: -2210, systemLoad: 26640,
        systemPowerIn: 0, batteryPower: -26640, adapterInput: 0
    )
    let dischargingBroken = make(
        ext: false, volt: 0, amp: 0, systemLoad: 0,
        systemPowerIn: 0, batteryPower: 0, adapterInput: 0
    )

    let pairs: [(String, BatterySnapshot, BatterySnapshot)] = [
        ("充电中→拔电瞬间", unpluggedBroken, chargingGood),
        ("放电中→电流瞬断", dischargingBroken, dischargingGood)
    ]
    for (name, broken, previous) in pairs {
        let fixed = broken.inheritingPower(from: previous)
        print(String(
            format: "%@ | 可用=%@ 电池输出=%6.2f 充电器=%6.2f 充入电池=%6.2f 系统功耗=%6.2f",
            name, broken.hasUsablePowerReading ? "是" : "否",
            fixed.batteryDischargingWatts, fixed.chargerTotalWatts,
            fixed.batteryChargingWatts, fixed.systemPowerWatts
        ))
    }
    exit(0)
}

// `--smooth-verify`：固定时间步验证 SMC 平滑器的渐变、方向翻转与异常值边界。
if CommandLine.arguments.contains("--smooth-verify") {
    func make(ext: Bool, volt: Int, amp: Int, adapter: Int) -> BatterySnapshot {
        BatterySnapshot(
            percent: 60, cycleCount: 100, designCapacity: 8694, fullChargeCapacity: 7868,
            remainingCapacity: 4700, voltage: volt, instantAmperage: amp,
            isCharging: false, externalConnected: ext,
            systemLoadMilliwatts: 0, systemPowerInMilliwatts: 0,
            batteryTelemetryMilliwatts: 0, adapterInputMilliwatts: adapter,
            adapterWatts: 0, adapterDescription: nil, minutesToEmpty: 200, minutesToFull: 65535
        )
    }

    let smoother = SMCPowerSmoother()
    var now = Date(timeIntervalSinceReferenceDate: 0)
    let discharging = make(ext: false, volt: 12_000, amp: -2_000, adapter: 0)

    print("--- 首帧吸附到 -24.0 W ---")
    let first = smoother.displaySnapshot(from: discharging, now: now)
    print(String(
        format: "t=%4.1fs 系统=%6.2fW 电池输出=%6.2fW 端=%+6.2fW",
        now.timeIntervalSinceReferenceDate,
        first.systemPowerWatts, first.batteryDischargingWatts, first.batteryTerminalWatts
    ))
    now = now.addingTimeInterval(1.0)

    print("\n--- 同向负载突变：-24 W → -36 W（1 秒刷新，1 秒时间常数）---")
    let heavier = make(ext: false, volt: 12_000, amp: -3_000, adapter: 0)
    for _ in 0..<4 {
        let out = smoother.displaySnapshot(from: heavier, now: now)
        print(String(
            format: "t=%4.1fs 系统=%6.2fW 电池输出=%6.2fW 端=%+6.2fW",
            now.timeIntervalSinceReferenceDate,
            out.systemPowerWatts, out.batteryDischargingWatts, out.batteryTerminalWatts
        ))
        now = now.addingTimeInterval(1.0)
    }

    print("\n--- 插上电源，方向翻转到 +48.0 W（快速收敛）---")
    let charging = make(ext: true, volt: 12_000, amp: 4_000, adapter: 84_000)
    for _ in 0..<3 {
        let out = smoother.displaySnapshot(from: charging, now: now)
        print(String(
            format: "t=%4.1fs 系统=%6.2fW 充入电池=%6.2fW 充电器=%6.2fW",
            now.timeIntervalSinceReferenceDate,
            out.systemPowerWatts, out.batteryChargingWatts, out.chargerTotalWatts
        ))
        now = now.addingTimeInterval(1.0)
    }

    print("\n--- 异常读数边界 ---")
    let corrupted = make(ext: false, volt: 12_000, amp: Int.max, adapter: 0)
    let bounded = smoother.displaySnapshot(from: corrupted, now: now)
    print(String(
        format: "AMP=Int.max -> 端=%6.2fW 系统=%6.2fW（上限 500 W）",
        bounded.batteryTerminalWatts, bounded.systemPowerWatts
    ))

    // 已接电源但 PD 输入暂未读出时，不能把真实的电池充电功率夹成 0。
    smoother.reset()
    let noAdapterReading = smoother.displaySnapshot(
        from: make(ext: true, volt: 12_000, amp: 4_000, adapter: 0),
        now: now
    )
    print(String(
        format: "充电器读数缺失 -> 充入电池=%6.2fW（保留 SMC 实测）",
        noAdapterReading.batteryChargingWatts
    ))

    print("\n--- SMC PSTR 整机功耗 20 W → 40 W 的 1 秒渐变 ---")
    smoother.reset()
    for target in [20.0, 30.0, 40.0, 40.0, 40.0] {
        let out = smoother.displaySnapshot(
            from: make(ext: false, volt: 12_000, amp: -2_000, adapter: 0),
            now: now,
            systemPowerWatts: target
        )
        print(String(format: "目标=%5.1fW -> 系统=%6.2fW", target, out.systemPowerWatts))
        now = now.addingTimeInterval(1.0)
    }
    exit(0)
}

guard let s = BatteryReader.read() else {
    print("NO_BATTERY_SERVICE")
    exit(1)
}

print("PERCENT=\(s.percent)% CYCLES=\(s.cycleCount)")
print("DESIGN=\(s.designCapacity)mAh FULL=\(s.fullChargeCapacity)mAh REMAIN=\(s.remainingCapacity)mAh HEALTH=\(s.healthPercent)%")
print(String(
    format: "VOLT=%dmV INST=%dmA TERMINAL_W=%+.3f PT_BATT_W=%+.3f",
    s.voltage, s.instantAmperage, s.batteryTerminalWatts,
    Double(s.batteryTelemetryMilliwatts) / 1000.0
))
print(String(
    format: "SYSTEM_W=%.3f ADAPTER_IN_W=%.3f",
    s.systemPowerWatts, Double(s.adapterInputMilliwatts) / 1000.0
))
print(String(
    format: "CHARGER_TOTAL_W=%.3f CHARGER_SYSTEM_W=%.3f CHARGING_W=%.3f DISCHARGING_W=%.3f",
    s.chargerTotalWatts, s.chargerSystemWatts, s.batteryChargingWatts, s.batteryDischargingWatts
))
print(String(
    format: "SOURCE_TOTAL_W=%.3f BATT_SHARE=%.3f CHARGER_SHARE=%.3f",
    s.sourceTotalWatts, s.batteryShare, s.chargerShare
))
let controller = ChargeLimitController.shared
print("CHARGE_LIMIT_SUPPORTED=\(controller.isSupported) LIMIT=\(controller.currentLimit() ?? -1) ENABLED=\(controller.isEnabled())")

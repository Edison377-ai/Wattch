import Foundation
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

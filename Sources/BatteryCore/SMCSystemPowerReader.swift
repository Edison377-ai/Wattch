import Foundation
import IOKit

/// 一次 SMC 功率采样。字段为 nil 表示该键不可读，调用方应回退到旧遥测。
public struct SMCPowerSample {
    public let systemWatts: Double?
    public let adapterWatts: Double?
    public let batteryDischargeWatts: Double?

    public init(
        systemWatts: Double?,
        adapterWatts: Double?,
        batteryDischargeWatts: Double?
    ) {
        self.systemWatts = systemWatts
        self.adapterWatts = adapterWatts
        self.batteryDischargeWatts = batteryDischargeWatts
    }
}

/// 通过 AppleSMC 用户客户端读取实时功率键（单位 W）。
///
/// - `PSTR`：整机系统功耗
/// - `PDTR`：适配器 DC 输入功率
/// - `PPBR`：电池放电功率（充电时不是充电功率）
///
/// 这些都是 powermetrics / macmon 使用的只读通道，普通权限可读，更新频率远高于
/// `AppleSmartBattery`（后者每 60 秒才更新一次 `UpdateTime`）。仅读取，不写任何 SMC 键。
public final class SMCSystemPowerReader {
    /// SMC 请求/响应块，严格 80 字节。
    ///
    /// 字段按 C 布局手工展开并插入 padding，避免 Swift 嵌套结构体的 stride 差异
    /// 把 `result` / `bytes` 挪到错误偏移。
    private struct KeyData {
        var key: UInt32 = 0
        var versionMajorMinor: UInt16 = 0
        var versionBuildReserved: UInt16 = 0
        var versionRelease: UInt16 = 0
        var pad0: UInt16 = 0
        var limitVersion: UInt16 = 0
        var limitLength: UInt16 = 0
        var limitCPU: UInt32 = 0
        var limitGPU: UInt32 = 0
        var limitMemory: UInt32 = 0
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var pad1: UInt8 = 0
        var pad2: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var pad3: UInt8 = 0
        var data32: UInt32 = 0
        var bytes0: UInt64 = 0
        var bytes1: UInt64 = 0
        var bytes2: UInt64 = 0
        var bytes3: UInt64 = 0
    }

    /// FourCC `flt `：Apple Silicon 上 `PSTR` 的值类型。
    private static let floatType: UInt32 = 1_718_383_648
    private static let selector: UInt32 = 2
    private static let blockSize = MemoryLayout<KeyData>.stride

    private var connection: io_connect_t = 0
    private var cachedInfos: [UInt32: KeyData] = [:]

    public init() {
        assert(MemoryLayout<KeyData>.size == 80)
        assert(MemoryLayout<KeyData>.stride == 80)

        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSMCKeysEndpoint")
        )
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        let result = IOServiceOpen(service, mach_task_self_, 0, &connection)
        if result != kIOReturnSuccess { connection = 0 }
    }

    deinit {
        if connection != 0 { _ = IOServiceClose(connection) }
    }

    /// 一次读取本轮需要的三个功率键，避免调用方重复打开 SMC。
    public func readPowerSample() -> SMCPowerSample {
        SMCPowerSample(
            systemWatts: readSystemPowerWatts(),
            adapterWatts: readAdapterInputWatts(),
            batteryDischargeWatts: readBatteryDischargeWatts()
        )
    }

    /// 当前整机功耗（W）。读不到返回 nil，调用方继续用原有推导值兜底。
    public func readSystemPowerWatts() -> Double? {
        guard let watts = readPowerWatts("PSTR"), watts > 0.01 else { return nil }
        return watts
    }

    /// 适配器 DC 输入功率（W）。未接电源时通常为 0；键不可读时返回 nil。
    public func readAdapterInputWatts() -> Double? {
        readPowerWatts("PDTR")
    }

    /// 电池放电功率（W）。充电或空闲时为 0；键不可读时返回 nil。
    public func readBatteryDischargeWatts() -> Double? {
        readPowerWatts("PPBR")
    }

    /// 读取任意 4 字节 `flt ` 功率键。
    public func readPowerWatts(_ name: String) -> Double? {
        guard connection != 0, let key = Self.fourCC(name) else { return nil }
        let info: KeyData
        if let cached = cachedInfos[key] {
            info = cached
        } else {
            guard let fresh = readKeyInfo(key) else { return nil }
            info = fresh
        }
        guard info.dataSize == 4, info.dataType == Self.floatType else { return nil }

        var input = KeyData()
        input.key = key
        input.data8 = 5
        input.dataSize = info.dataSize
        input.dataType = info.dataType
        input.dataAttributes = info.dataAttributes

        var output = KeyData()
        var outputSize = Self.blockSize
        let status = call(input: input, output: &output, outputSize: &outputSize)
        guard status == kIOReturnSuccess, output.result == 0 else { return nil }

        let bits = withUnsafeBytes(of: output.bytes0) { raw in
            raw.load(fromByteOffset: 0, as: UInt32.self)
        }
        let watts = Float(bitPattern: bits)
        guard watts.isFinite, watts >= 0, watts < 1_000 else { return nil }
        return Double(watts)
    }

    private func readKeyInfo(_ key: UInt32) -> KeyData? {
        var input = KeyData()
        input.key = key
        input.data8 = 9

        var output = KeyData()
        var outputSize = Self.blockSize
        let status = call(input: input, output: &output, outputSize: &outputSize)
        guard status == kIOReturnSuccess, output.result == 0 else { return nil }
        cachedInfos[key] = output
        return output
    }

    private func call(input: KeyData, output: inout KeyData, outputSize: inout Int) -> IOReturn {
        withUnsafePointer(to: input) { inputPtr in
            withUnsafeMutablePointer(to: &output) { outputPtr in
                IOConnectCallStructMethod(
                    connection,
                    Self.selector,
                    inputPtr,
                    Self.blockSize,
                    outputPtr,
                    &outputSize
                )
            }
        }
    }

    private static func fourCC(_ key: String) -> UInt32? {
        guard key.utf8.count == 4 else { return nil }
        return key.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}

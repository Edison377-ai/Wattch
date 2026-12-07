import Foundation
import ObjectiveC

public enum ChargeLimitResult {
    case applied(Int)
    /// 用户选了 70~79，系统最低只支持 80，已按 80 应用。
    case clamped(Int)
    case unsupported
    case failed(String)
}

/// 调用 macOS 自身的充电上限接口（PowerUI 私有 API）。
/// 该接口在 macOS 26.4+ / Apple Silicon 上可用，支持 80~100 的整数百分比。
public final class ChargeLimitController {
    public static let shared = ChargeLimitController()

    private typealias BoolIMP = @convention(c) (AnyObject?, Selector) -> Bool
    private typealias SetLimitIMP = @convention(c) (
        AnyObject?, Selector, UInt8, UnsafeMutablePointer<Unmanaged<NSError>?>?
    ) -> Bool
    private typealias GetLimitIMP = @convention(c) (
        AnyObject?, Selector, UnsafeMutablePointer<Unmanaged<NSError>?>?
    ) -> UInt8
    private typealias U64ErrIMP = @convention(c) (
        AnyObject?, Selector, UnsafeMutablePointer<Unmanaged<NSError>?>?
    ) -> UInt64

    private var client: AnyObject? = nil
    private var supportedIMP: BoolIMP? = nil
    private var setLimitIMP: SetLimitIMP? = nil
    private var getLimitIMP: GetLimitIMP? = nil
    private var enabledIMP: U64ErrIMP? = nil

    private init() {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/PowerUI.framework/Versions/A/PowerUI",
            RTLD_NOW
        ), let cls = NSClassFromString("PowerUISmartChargeClient"),
           let symbol = dlsym(handle, "PowerUISmartChargeClientSettings") else { return }

        let clientName = symbol.withMemoryRebound(to: Unmanaged<NSString>.self, capacity: 1) {
            $0.pointee.takeUnretainedValue() as String
        }

        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let msgSend = dlsym(defaultHandle, "objc_msgSend") else { return }
        typealias AllocIMP = @convention(c) (AnyObject?, Selector) -> Unmanaged<NSObject>?
        let alloc = unsafeBitCast(msgSend, to: AllocIMP.self)
        guard let allocated = alloc(cls, NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              let instance = allocated
                .perform(NSSelectorFromString("initWithClientName:"), with: clientName)?
                .takeUnretainedValue() else { return }

        // 先确认方法真的存在：系统升级删掉某个 selector 时，直接 unsafeBitCast(nil) 会在调用处崩溃，
        // 这里退化成「不支持」更安全。
        func imp<T>(_ name: String, _ type: T.Type) -> T? {
            guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else {
                return nil
            }
            return unsafeBitCast(method_getImplementation(method), to: type.self)
        }

        guard let supported = imp("isMCLSupported", BoolIMP.self),
              let setLimit = imp("setMCLLimit:error:", SetLimitIMP.self),
              let getLimit = imp("getMCLLimitWithError:", GetLimitIMP.self),
              let enabled = imp("isMCLCurrentlyEnabled:", U64ErrIMP.self) else { return }

        client = instance
        supportedIMP = supported
        setLimitIMP = setLimit
        getLimitIMP = getLimit
        enabledIMP = enabled
    }

    public var isSupported: Bool {
        guard let client, let supportedIMP else { return false }
        return supportedIMP(client, NSSelectorFromString("isMCLSupported"))
    }

    public func isEnabled() -> Bool {
        guard let client, let enabledIMP else { return false }
        var error: Unmanaged<NSError>? = nil
        return enabledIMP(client, NSSelectorFromString("isMCLCurrentlyEnabled:"), &error) != 0
    }

    public func currentLimit() -> Int? {
        guard let client, let getLimitIMP else { return nil }
        var error: Unmanaged<NSError>? = nil
        let value = getLimitIMP(client, NSSelectorFromString("getMCLLimitWithError:"), &error)
        guard error == nil else { return nil }
        // 系统未启用上限时会回 0；直接返回 0 会让界面把上限画成 0%，按「无有效值」处理。
        guard value >= 80, value <= 100 else { return nil }
        return Int(value)
    }

    @discardableResult
    public func apply(limit requested: Int) -> ChargeLimitResult {
        guard isSupported, let client, let setLimitIMP else { return .unsupported }

        // 系统只允许 80~100；低于 80 的请求按最小值 80 应用。
        let effective = max(80, min(100, requested))
        var error: Unmanaged<NSError>? = nil
        let success = setLimitIMP(
            client,
            NSSelectorFromString("setMCLLimit:error:"),
            UInt8(effective),
            &error
        )
        guard success else {
            return .failed(error?.takeUnretainedValue().localizedDescription ?? "未知错误")
        }
        return effective == requested ? .applied(effective) : .clamped(effective)
    }
}

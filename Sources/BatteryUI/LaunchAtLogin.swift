import Foundation
import ServiceManagement
import SwiftUI

/// 「登录时启动」开关，基于 macOS 13 的 `SMAppService.mainApp`。
///
/// 不用自己往 `~/Library/LaunchAgents` 写 plist：那种做法不会出现在系统设置的
/// 「登录项」列表里（只会出现在「允许在后台」），用户没法从系统层面关掉它，卸载后
/// 还会留一条僵尸记录。`SMAppService` 注册的是应用自身，系统正确归类，也能被用户
/// 在「系统设置 › 通用 › 登录项」里直接关。
///
/// 首次登记后系统可能要求用户手动允许（`requiresApproval`），此时开关保持打开、
/// 但要提示用户去系统设置确认一次。
public final class LaunchAtLogin: ObservableObject {
    public static let shared = LaunchAtLogin()

    private let service = SMAppService.mainApp

    /// 已登记为登录项（包含「等待用户批准」这种中间态）。
    @Published public private(set) var isRegistered = false
    /// 已登记，但需要用户在系统设置里点一下允许。
    @Published public private(set) var needsApproval = false
    /// 最近一次操作失败的原因；成功后清空。
    @Published public private(set) var lastError: String?

    private init() {
        refresh()
    }

    /// 重新读取系统里的真实状态。用户可能在系统设置里改过，面板打开时要对一次。
    public func refresh() {
        let status = service.status
        isRegistered = (status == .enabled || status == .requiresApproval)
        needsApproval = (status == .requiresApproval)
    }

    /// 打开「系统设置 › 通用 › 登录项」，让用户手动允许。
    public func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    public func setRegistered(_ registered: Bool) {
        lastError = nil
        let status = service.status
        if registered, let reason = Self.blockedReason {
            lastError = reason
            refresh()
            return
        }
        do {
            if registered {
                guard status != .enabled, status != .requiresApproval else {
                    refresh()
                    return
                }
                try service.register()
            } else {
                // `.notFound` 表示系统里压根没有这条记录（比如从未注册过，或
                // 应用刚从别的路径挪过来），此时调 unregister 会抛错，直接返回。
                guard status != .notRegistered, status != .notFound else {
                    refresh()
                    return
                }
                try service.unregister()
            }
        } catch {
            // 常见失败：应用还在 DMG / 下载目录里（SMAppService 要求包路径稳定），
            // 或签名被破坏。把系统给的原文留给用户，比一句「操作失败」有用。
            lastError = error.localizedDescription
        }
        refresh()
    }

    /// 应用当前所在位置不适合登记为登录项时，返回给用户看的原因。
    ///
    /// 登录项记录的是**当前这个路径**：还在 DMG 里（`/Volumes/…`）或处于 Gatekeeper
    /// 的 App Translocation 临时目录时，重启后那个路径往往已经不存在，登记等于无效。
    private static var blockedReason: String? {
        let path = Bundle.main.bundlePath
        if path.hasPrefix("/Volumes/") {
            return "请先把 wattch 拖进「应用程序」文件夹再开启"
        }
        if path.contains("/AppTranslocation/") {
            return "请先把 wattch 移入「应用程序」文件夹再开启"
        }
        return nil
    }
}

import AppKit
import SwiftUI

public extension Notification.Name {
    /// 图标样式变更时发出，AppDelegate 监听后立即重绘菜单栏。
    static let batteryPowerStyleDidChange = Notification.Name("BatteryPower.styleDidChange")
    /// 电源接入状态变化（插拔充电器）时发出。
    static let batteryPowerPowerSourceDidChange = Notification.Name("BatteryPower.powerSourceDidChange")
}

/// 菜单栏图标的着色状态。
public enum MenuBarTint {
    /// 正在充电：薄荷绿。
    case charging
    /// 低电量模式（省电模式）：琥珀黄。
    case lowPower
    /// 常规：跟随菜单栏前景色（深色/浅色自适应）。
    case normal

    public var color: NSColor? {
        switch self {
        case .charging:
            return NSColor(red: 0.16, green: 0.76, blue: 0.64, alpha: 1)
        case .lowPower:
            return NSColor(red: 0.95, green: 0.71, blue: 0.10, alpha: 1)
        case .normal:
            return nil
        }
    }

    /// 供无障碍描述使用的状态说明。
    public var accessibilitySuffix: String {
        switch self {
        case .charging: return "，正在充电"
        case .lowPower: return "，低电量模式"
        case .normal: return ""
        }
    }

    /// 优先级：充电 > 省电模式 > 常规。
    public static func resolve(charging: Bool, lowPowerMode: Bool) -> MenuBarTint {
        if charging { return .charging }
        if lowPowerMode { return .lowPower }
        return .normal
    }
}

/// 菜单栏图标样式。
public enum MenuBarStyle: String, CaseIterable, Identifiable {
    case inside = "数字在电池内"
    case outside = "数字在电池外"
    case numberOnly = "只显示数字"

    public var id: String { rawValue }
}

/// 菜单栏样式偏好，持久化到 UserDefaults。
public final class MenuBarPreferences: ObservableObject {
    public static let shared = MenuBarPreferences()

    private let storageKey = "BatteryPower.menuBarStyle"

    @Published public var style: MenuBarStyle {
        didSet {
            UserDefaults.standard.set(style.rawValue, forKey: storageKey)
            NotificationCenter.default.post(name: .batteryPowerStyleDidChange, object: self)
        }
    }

    private init() {
        if let raw = UserDefaults.standard.string(forKey: "BatteryPower.menuBarStyle"),
           let saved = MenuBarStyle(rawValue: raw) {
            style = saved
        } else {
            style = .outside
        }
    }
}

/// 绘制菜单栏图标。
public enum MenuBarIconFactory {
    /// 「数字在电池内」的图标。
    /// - Parameters:
    ///   - percent: 电量百分比
    ///   - tint: 着色状态；`.normal` 时输出 template 图像，跟随菜单栏深浅色。
    public static func batteryWithInnerNumber(percent: Int, tint: MenuBarTint) -> NSImage {
        let w: CGFloat = 30
        let h: CGFloat = 16
        let image = NSImage(size: NSSize(width: w, height: h))
        let tintColor = tint.color
        let stroke: NSColor = tintColor ?? .labelColor

        image.lockFocus()

        let bodyRect = NSRect(x: 0.5, y: 1.5, width: 24, height: 13)
        let body = NSBezierPath(roundedRect: bodyRect, xRadius: 3.5, yRadius: 3.5)
        stroke.setStroke()
        body.lineWidth = 1.4
        body.stroke()

        let cap = NSBezierPath(
            roundedRect: NSRect(x: 25, y: 5.5, width: 2.6, height: 5),
            xRadius: 1,
            yRadius: 1
        )
        stroke.setFill()
        cap.fill()

        let title = "\(percent)" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .bold),
            .foregroundColor: stroke
        ]
        let textSize = title.size(withAttributes: attributes)
        let textOrigin = NSPoint(
            x: bodyRect.minX + (bodyRect.width - textSize.width) / 2,
            y: bodyRect.minY + (bodyRect.height - textSize.height) / 2 + 0.5
        )
        title.draw(at: textOrigin, withAttributes: attributes)

        image.unlockFocus()
        image.isTemplate = (tintColor == nil)
        return image
    }

    /// 系统符号图标的着色版本；`.normal` 时返回 template 图像。
    public static func symbolImage(
        named symbolName: String,
        tint: MenuBarTint,
        accessibility: String
    ) -> NSImage? {
        guard let base = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibility
        ) else { return nil }
        guard let color = tint.color else { return base }
        let config = NSImage.SymbolConfiguration(paletteColors: [color])
        let image = base.withSymbolConfiguration(config) ?? base
        // 彩色版本必须显式退出 template，否则菜单栏会把它当成单色图再染一遍。
        image.isTemplate = false
        return image
    }
}

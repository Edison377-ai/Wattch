import AppKit
import CoreText
import SwiftUI

public extension Notification.Name {
    /// 图标样式变更时发出，AppDelegate 监听后立即重绘菜单栏。
    static let batteryPowerStyleDidChange = Notification.Name("BatteryPower.styleDidChange")
    /// 电源接入状态变化（插拔充电器）时发出。
    static let batteryPowerPowerSourceDidChange = Notification.Name("BatteryPower.powerSourceDidChange")
}

/// 菜单栏图标的着色状态。
public enum MenuBarTint {
    /// 接着电源适配器（充电中、或已达上限停充）：薄荷绿。
    ///
    /// 判据是「适配器是否接入」，不是「是否正在充电」——后者要等系统开始灌电流，
    /// 插上充电器后有几秒空窗，图标就会迟迟不变色。
    case onPower
    /// 低电量模式（省电模式）：琥珀黄。
    case lowPower
    /// 常规：跟随菜单栏前景色（深色/浅色自适应）。
    case normal

    public var color: NSColor? {
        switch self {
        case .onPower:
            return NSColor(red: 0.16, green: 0.76, blue: 0.64, alpha: 1)
        case .lowPower:
            return NSColor(red: 0.95, green: 0.71, blue: 0.10, alpha: 1)
        case .normal:
            return nil
        }
    }

    /// 供无障碍描述使用的状态说明。
    /// - Parameter charging: 是否确实在充电（已接电源但停充时是「已接电源」）。
    public func accessibilitySuffix(charging: Bool) -> String {
        switch self {
        case .onPower: return charging ? "，正在充电" : "，已接电源"
        case .lowPower: return "，低电量模式"
        case .normal: return ""
        }
    }

    /// 优先级：已接电源 > 省电模式 > 常规。
    public static func resolve(onPower: Bool, lowPowerMode: Bool) -> MenuBarTint {
        if onPower { return .onPower }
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
    /// 数字的视觉重心补偿（pt）。负数=上移。
    ///
    /// 实测值参考：按行盒居中时数字偏上 0.37pt（能看出「偏高」）；纯按墨迹居中
    /// 又略偏下。取 0.25pt——正好是 2x 屏的半个设备像素，也是还能改变抗锯齿的最小步长。
    private static let baselineNudge: CGFloat = -0.25
    /// 「数字在电池内」的图标。
    /// - Parameters:
    ///   - percent: 电量百分比
    ///   - tint: 着色状态；`.normal` 时输出 template 图像，跟随菜单栏深浅色。
    public static func batteryWithInnerNumber(percent: Int, tint: MenuBarTint) -> NSImage {
        let size = NSSize(width: 30, height: 16)
        let tintColor = tint.color
        let stroke = tintColor ?? .labelColor

        // 用绘图闭包而不是 lockFocus：系统会按目标屏幕的缩放（Retina 2x）
        // 以对应分辨率重新光栅化。固定 1x 位图在 2x 屏上是被放大绘制的，
        // 数字边缘发虚、位置还会被整像素量化，看着就像「没准在中间」。
        let image = NSImage(size: size, flipped: false) { rect in
            drawBatteryBody(percent: percent, stroke: stroke, in: rect)
            return true
        }
        image.isTemplate = (tintColor == nil)
        return image
    }

    /// 在给定矩形里画电池与数字。
    private static func drawBatteryBody(percent: Int, stroke: NSColor, in rect: NSRect) {
        // 以 30×16 为基准坐标，按传入矩形缩放，保证任意倍率下比例一致。
        let sx = rect.width / 30
        let sy = rect.height / 16
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.scaleBy(x: sx, y: sy)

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

        let title = "\(percent)"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .bold),
            .foregroundColor: stroke
        ]
        // 数字没有下伸部，按行盒（含 descent 预留）居中会让字形看起来偏上，
        // 所以先按字形的实际墨迹范围居中；再叠一个 `baselineNudge` 做光学补偿：
        // SF 数字底边带 overshoot（略伸出基线）、顶边是平的，纯几何居中看着会偏下一点。
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: title, attributes: attributes)
        )
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textPosition = CGPoint(
            x: bodyRect.midX - ink.midX,
            y: bodyRect.midY - ink.midY + Self.baselineNudge
        )
        CTLineDraw(line, context)

        context.restoreGState()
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

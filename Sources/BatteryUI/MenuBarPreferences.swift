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
    /// 「数字在电池内」的图标：仿系统原生电量显示。
    ///
    /// 结构完全照系统菜单栏的电池来：圆角外框 + 右侧触点 + 内部按电量比例填充，
    /// 百分比缩小后居中放在电池里，并对填充部分做镂空，保证数字在满格区域也能看清。
    /// - Parameters:
    ///   - percent: 电量百分比
    ///   - tint: 着色状态；`.normal` 时输出 template 图像，跟随菜单栏深浅色。
    ///   - charging: 是否正在充电。只有充电时才在数字旁画闪电；未接电源或接电源但没在
    ///     充电（例如到了上限停充）时留空，否则闪电会让人误以为一直在充。
    public static func batteryWithInnerNumber(
        percent: Int,
        tint: MenuBarTint,
        charging: Bool
    ) -> NSImage {
        // 画布比上一版放大一档（27×16 → 33×18），菜单栏里更醒目。
        let size = canvasSize
        // 电量告急时跟系统一样转红，其余仍按电源/省电状态着色。
        let isCritical = percent <= 10 && tint.color == nil
        let tintColor = isCritical ? NSColor.systemRed : tint.color
        let fill = tintColor ?? .labelColor

        // 用绘图闭包而不是 lockFocus：系统会按目标屏幕的缩放（Retina 2x）
        // 以对应分辨率重新光栅化。固定 1x 位图在 2x 屏上是被放大绘制的，
        // 数字边缘发虚、位置还会被整像素量化，看着就像「没准在中间」。
        let image = NSImage(size: size, flipped: false) { rect in
            drawBatteryBody(percent: percent, fill: fill, showsBolt: charging, in: rect)
            return true
        }
        image.isTemplate = (tintColor == nil)
        return image
    }

    /// 画布尺寸（pt）。菜单栏里按 1:1 绘制。
    static let canvasSize = NSSize(width: 33, height: 18)
    /// 电池主体：25×13.4pt，圆角 4.4（约为高度的 1/3）。
    private static let bodyRect = NSRect(x: 0.7, y: 2.3, width: 25.0, height: 13.4)
    private static let bodyRadius: CGFloat = 4.4
    /// 右侧触点：2×4.6pt，与主体间距 0.9pt，垂直居中。
    private static let capRect = NSRect(x: 26.6, y: 6.7, width: 2.0, height: 4.6)
    private static let capRadius: CGFloat = 1.0
    /// 数字字号。图标整体放大后同步上调，字形高度约占内腔 2/3。
    private static let numberFontSize: CGFloat = 11.0
    /// 闪电与数字之间的间距。
    private static let contentGap: CGFloat = 1.3
    /// 闪电的目标尺寸（pt）；实际会按数字字号微调。
    private static let boltSize = NSSize(width: 4.8, height: 7.8)

    /// 「数字 + 闪电」的排版结果，绘制与度量共用同一份计算，避免两边各写一套。
    private struct ContentLayout {
        let line: CTLine
        let fontSize: CGFloat
        /// 字形墨迹框（相对基线）。
        let ink: CGRect
        /// 基线在电池坐标系里的位置。
        let baselineY: CGFloat
        /// 数字墨迹左边缘的 x。
        let textX: CGFloat
        let boltRect: NSRect
    }

    /// 排版度量，供离线核对「数字上下间距是否相等」。
    public struct ContentMetrics {
        public let fontSize: CGFloat
        public let topGap: CGFloat
        public let bottomGap: CGFloat
        public var isVerticallyBalanced: Bool { abs(topGap - bottomGap) < 0.01 }
    }

    /// 在给定矩形里画电池与内容。
    ///
    /// 形态对齐系统菜单栏电池（像素实测）：**没有描边**，整体就是一根圆角进度条，
    /// 分两层——底层「轨道」用同色低透明度铺满，上层「电量」用实色按比例覆盖；
    /// 数字与闪电从两层里一起镂空，所以始终呈现为菜单栏底色。
    private static func drawBatteryBody(
        percent: Int,
        fill: NSColor,
        showsBolt: Bool,
        in rect: NSRect
    ) {
        // 以 33×18 为基准坐标，按传入矩形缩放，保证任意倍率下比例一致。
        let sx = rect.width / canvasSize.width
        let sy = rect.height / canvasSize.height
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.scaleBy(x: sx, y: sy)

        let body = NSBezierPath(
            roundedRect: bodyRect,
            xRadius: bodyRadius,
            yRadius: bodyRadius
        )
        let cap = NSBezierPath(
            roundedRect: capRect,
            xRadius: capRadius,
            yRadius: capRadius
        )
        fill.setFill()
        cap.fill()

        let clamped = min(max(percent, 0), 100)
        let fraction = CGFloat(clamped) / 100

        // 底层轨道：同一个形状压到 50% 透明度，视觉上就是「没充到的部分」。
        // 这个值按系统图标实测反推：(0.78 − 0.58) / (0.98 − 0.58) ≈ 0.5。
        fill.withAlphaComponent(0.5).setFill()
        body.fill()

        // 上层电量：同色实心，按比例裁切。左端跟随圆角，右端平口；满格时保留圆角。
        if fraction > 0 {
            let width = min(bodyRect.width, max(2, bodyRect.width * fraction))
            let fillRect = NSRect(
                x: bodyRect.minX,
                y: bodyRect.minY,
                width: width,
                height: bodyRect.height
            )
            context.saveGState()
            if width < bodyRect.width - 0.01 {
                NSBezierPath(rect: fillRect).addClip()
            }
            fill.setFill()
            body.fill()
            context.restoreGState()
        }

        // 数字与闪电从两层里一起打孔：与系统一致，读数呈现为菜单栏底色。
        context.saveGState()
        context.setBlendMode(.destinationOut)
        drawContent(percent: clamped, showsBolt: showsBolt, context: context)
        context.restoreGState()

        context.restoreGState()
    }

    /// 计算「数字 + 闪电」的位置。
    ///
    /// 垂直方向按**字形墨迹框**居中：墨迹上沿到电池顶边、下沿到底边的距离由同一份
    /// 计算得出，因此两者恒等，不再靠手调偏移量去「看起来居中」。
    private static func layoutContent(percent: Int, showsBolt: Bool) -> ContentLayout {
        let text = "\(percent)"
        func makeLine(size: CGFloat) -> CTLine {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size, weight: .semibold)
            ]
            return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        }

        var size = numberFontSize
        // 不画闪电时，数字可以占满整个内腔，不必为闪电预留宽度。
        let boltWidth = showsBolt ? min(boltSize.width, size * 0.40) : 0
        let boltGap = showsBolt ? contentGap : 0
        let maxTextWidth = bodyRect.width - boltWidth - boltGap - 3.4

        var line = makeLine(size: size)
        var ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        if ink.width > maxTextWidth {
            size = max(7, size * maxTextWidth / ink.width)
            line = makeLine(size: size)
            ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        }

        let boltHeight = min(boltSize.height, size * 0.66)
        let finalBoltWidth = showsBolt ? min(boltSize.width, size * 0.40) : 0
        let groupWidth = ink.width + boltGap + finalBoltWidth
        let startX = bodyRect.midX - groupWidth / 2

        // 数字墨迹框的中心对准电池中线；基线由此反推，顶隙与底隙因此严格相等。
        let baselineY = bodyRect.midY - ink.midY

        return ContentLayout(
            line: line,
            fontSize: size,
            ink: ink,
            baselineY: baselineY,
            textX: startX - ink.minX,
            boltRect: showsBolt
                ? NSRect(
                    x: startX + ink.width + contentGap,
                    y: bodyRect.midY - boltHeight / 2,
                    width: finalBoltWidth,
                    height: boltHeight
                )
                : .zero
        )
    }

    /// 用法：`MenuBarIconFactory.contentMetrics(percent:)`，返回顶隙与底隙。
    public static func contentMetrics(percent: Int, showsBolt: Bool = true) -> ContentMetrics {
        let layout = layoutContent(percent: min(max(percent, 0), 100), showsBolt: showsBolt)
        return ContentMetrics(
            fontSize: layout.fontSize,
            topGap: bodyRect.maxY - (layout.baselineY + layout.ink.maxY),
            bottomGap: (layout.baselineY + layout.ink.minY) - bodyRect.minY
        )
    }

    /// 把数字与闪电画到电池中间。
    private static func drawContent(percent: Int, showsBolt: Bool, context: CGContext) {
        let layout = layoutContent(percent: percent, showsBolt: showsBolt)
        context.textPosition = CGPoint(x: layout.textX, y: layout.baselineY)
        CTLineDraw(layout.line, context)
        if showsBolt {
            drawBolt(in: layout.boltRect)
        }
    }

    /// 画闪电。
    ///
    /// 用矢量路径而不是 `NSImage.draw`：贴图绘制会把混合模式重置成 normal，
    /// 没法参与「从进度条里镂空」，最后会变成一块黑色实心。路径只是坐标，随缩放走。
    private static func drawBolt(in rect: NSRect) {
        // 归一化坐标（0…1），y 向上；整体按目标矩形缩放。
        let points: [(CGFloat, CGFloat)] = [
            (0.60, 1.00),  // 顶点
            (0.00, 0.44),  // 左下
            (0.36, 0.44),
            (0.28, 0.00),  // 下端尖角
            (1.00, 0.60),  // 右上
            (0.60, 0.60),
        ]
        let path = NSBezierPath()
        for (index, point) in points.enumerated() {
            let scaled = CGPoint(
                x: rect.minX + point.0 * rect.width,
                y: rect.minY + point.1 * rect.height
            )
            if index == 0 { path.move(to: scaled) } else { path.line(to: scaled) }
        }
        path.close()
        NSColor.black.setFill()
        path.fill()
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

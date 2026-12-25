import SwiftUI

/// 电量曲线的时间窗。
public enum ChargeWindow: String, CaseIterable, Identifiable {
    case hour = "1 小时"
    case sixHours = "6 小时"
    case day = "24 小时"

    public var id: String { rawValue }

    public var seconds: TimeInterval {
        switch self {
        case .hour: return 3600
        case .sixHours: return 6 * 3600
        case .day: return 24 * 3600
        }
    }
}

/// 主页的「电量变化」卡片：一条随时间变化的电量曲线，一眼看出最近在充还是在掉。
public struct ChargeHistoryCard: View {
    public let currentPercent: Int
    @ObservedObject private var history = ChargeHistoryStore.shared
    @State private var window: ChargeWindow = .day

    public init(currentPercent: Int) {
        self.currentPercent = currentPercent
    }

    public var body: some View {
        let now = Date().timeIntervalSince1970
        let series = ChargeHistory.series(
            history.samples,
            window: window.seconds,
            now: now,
            currentPercent: currentPercent
        )
        // 历史还不满一个窗口时，从最早的数据开始画（自适应左边界），
        // 否则新装用户看到的是一条挤在最右边的小尾巴。
        let start = max(now - window.seconds, series.first?.time ?? now)
        let span = now - start
        let hasCurve = series.count >= 2 && span >= 60
        let bounds = ChargeHistory.yBounds(series)
        let delta = ChargeHistory.delta(series)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("电量变化")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if hasCurve, let delta {
                    deltaBadge(delta)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    ForEach(ChargeWindow.allCases) { option in
                        windowButton(option)
                    }
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.secondary.opacity(0.06))

                if hasCurve {
                    Canvas { context, size in
                        drawChart(
                            context: &context,
                            size: size,
                            series: series,
                            bounds: bounds,
                            start: start,
                            end: now
                        )
                    }
                } else {
                    Text("正在记录电量变化…")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(height: 70)

            if hasCurve {
                HStack(spacing: 0) {
                    Text(ChargeHistory.spanLabel(span))
                    Spacer(minLength: 4)
                    Text("现在")
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(hasCurve: hasCurve, span: span, bounds: bounds, delta: delta))
    }

    private func accessibilityText(
        hasCurve: Bool,
        span: TimeInterval,
        bounds: (low: Int, high: Int),
        delta: Int?
    ) -> String {
        guard hasCurve, let delta else { return "电量变化，正在记录" }
        let trend: String
        if delta > 0 { trend = "升高 \(delta) 个百分点" }
        else if delta < 0 { trend = "下降 \(-delta) 个百分点" }
        else { trend = "持平" }
        return "电量变化，近 \(ChargeHistory.spanLabel(span)) 至今\(trend)，当前 \(currentPercent)%"
    }

    // MARK: - 头部控件

    private func deltaBadge(_ delta: Int) -> some View {
        let text: String
        let color: Color
        if delta > 0 {
            text = "↑ \(delta)%"
            color = PowerPalette.mint
        } else if delta < 0 {
            text = "↓ \(-delta)%"
            color = .secondary
        } else {
            text = "持平"
            color = .secondary
        }
        return Text(text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private func windowButton(_ option: ChargeWindow) -> some View {
        let selected = window == option
        return Text(option.rawValue)
            .font(.caption2.weight(.medium))
            .foregroundStyle(selected ? Color.white : PowerPalette.mint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .modifier(GlassPill(tint: selected ? PowerPalette.mint : nil))
            .contentShape(Rectangle())
            .onTapGesture { window = option }
    }

    // MARK: - 曲线

    private func drawChart(
        context: inout GraphicsContext,
        size: CGSize,
        series: [ChargeHistorySample],
        bounds: (low: Int, high: Int),
        start: TimeInterval,
        end: TimeInterval
    ) {
        let leftInset: CGFloat = 32
        let verticalInset: CGFloat = 8
        // 右侧留 8pt：末端圆点的柔光半径 6.5pt，贴边时不会被画布裁掉。
        let plot = CGRect(
            x: leftInset,
            y: verticalInset,
            width: max(1, size.width - leftInset - 8),
            height: max(1, size.height - verticalInset * 2)
        )

        // 横向参考线：顶 / 中（虚线）/ 底，压得很淡，只做读数参照。
        for (index, fraction) in [0.0, 0.5, 1.0].enumerated() {
            var grid = Path()
            let y = plot.minY + plot.height * fraction
            grid.move(to: CGPoint(x: plot.minX, y: y))
            grid.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(
                grid,
                with: .color(Color.secondary.opacity(index == 1 ? 0.12 : 0.16)),
                style: StrokeStyle(lineWidth: 0.5, dash: index == 1 ? [2, 3] : [])
            )
        }

        // 纵轴上下限刻度
        let labelColor = Color.secondary.opacity(0.95)
        let topLabel = context.resolve(
            Text("\(bounds.high)%")
                .font(.system(size: 9, weight: .medium))
                .monospacedDigit()
                .foregroundColor(labelColor)
        )
        context.draw(topLabel, at: CGPoint(x: plot.minX - 6, y: plot.minY), anchor: .trailing)

        let bottomLabel = context.resolve(
            Text("\(bounds.low)%")
                .font(.system(size: 9, weight: .medium))
                .monospacedDigit()
                .foregroundColor(labelColor)
        )
        context.draw(bottomLabel, at: CGPoint(x: plot.minX - 6, y: plot.maxY), anchor: .trailing)

        let timeSpan = max(end - start, 0.001)
        let low = Double(bounds.low)
        let valueRange = Double(max(bounds.high - bounds.low, 1))
        let points: [CGPoint] = series.map { sample in
            let x = plot.minX + CGFloat((sample.time - start) / timeSpan) * plot.width
            let ratio = (Double(sample.percent) - low) / valueRange
            let y = plot.maxY - CGFloat(ratio) * plot.height
            return CGPoint(x: x, y: y)
        }
        guard let first = points.first, let last = points.last else { return }

        let line = smoothPath(points)

        // 只做横向裁剪：锚点可能在窗口左边界之外；圆点贴右边时不能被裁掉。
        context.clip(to: Path(CGRect(
            x: plot.minX,
            y: 0,
            width: size.width - plot.minX,
            height: size.height
        )))

        if points.count >= 2 {
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
            area.addLine(to: CGPoint(x: first.x, y: plot.maxY))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [
                        PowerPalette.mint.opacity(0.30),
                        PowerPalette.mint.opacity(0.02)
                    ]),
                    startPoint: CGPoint(x: 0, y: plot.minY),
                    endPoint: CGPoint(x: 0, y: plot.maxY)
                )
            )
            context.stroke(
                line,
                with: .color(PowerPalette.mint),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }

        // 当前点：外圈柔光 + 实心圆点
        let halo = CGRect(x: last.x - 6.5, y: last.y - 6.5, width: 13, height: 13)
        context.fill(Path(ellipseIn: halo), with: .color(PowerPalette.mint.opacity(0.20)))
        let dot = CGRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)
        context.fill(Path(ellipseIn: dot), with: .color(PowerPalette.mint))
    }

    /// 用中点二次贝塞尔把折线抹圆：每个原始采样点作为控制点，
    /// 曲线经过相邻两点的中点，拐点处不会出现生硬的折角。
    private func smoothPath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            for point in points.dropFirst() { path.addLine(to: point) }
            return path
        }
        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let mid = CGPoint(x: (current.x + next.x) / 2, y: (current.y + next.y) / 2)
            path.addQuadCurve(to: mid, control: current)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}

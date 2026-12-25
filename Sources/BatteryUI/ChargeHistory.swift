import Combine
import Foundation

/// 电量曲线上的一个采样点（时间 + 百分比）。
public struct ChargeHistorySample: Codable, Equatable {
    /// Unix 时间戳（秒）。
    public let time: TimeInterval
    public let percent: Int

    public init(time: TimeInterval, percent: Int) {
        self.time = time
        self.percent = percent
    }
}

/// 电量曲线的纯计算逻辑：采样合并、取窗、纵轴范围与变化量。
///
/// 全部是纯函数、不碰存储和界面，方便用 `BatteryPreview --history-cases` 固定住，
/// 避免改了一处把取窗边界或纵轴弄错而没人发现。
public enum ChargeHistory {
    /// 采样点保留时长。面板最长看 24 小时，多留一点，保证窗口左端能找到锚点。
    public static let retention: TimeInterval = 26 * 3600
    /// 电量不变时，最长隔多久补一个心跳点。
    public static let heartbeat: TimeInterval = 5 * 60
    /// 存储上限，防止异常数据把 UserDefaults 撑爆。
    public static let maxSamples = 4000

    /// 合并一次新读数：
    /// - 首个点一定记；
    /// - 百分比变了立刻记（拐点要准）；
    /// - 百分比没变但距上一个点已到 `heartbeat`，补一个点；
    /// - 时间回退（校时）不追加，避免曲线打结；
    /// - 追加后顺手裁掉超过保留期的旧点。
    public static func updated(
        _ samples: [ChargeHistorySample],
        percent: Int,
        at time: TimeInterval
    ) -> [ChargeHistorySample] {
        let value = min(max(percent, 0), 100)
        var result = samples
        if let last = result.last {
            guard time >= last.time else { return result }
            if last.percent == value, time - last.time < heartbeat {
                return result
            }
        }
        result.append(ChargeHistorySample(time: time, percent: value))
        let cutoff = time - retention
        if let firstKept = result.firstIndex(where: { $0.time >= cutoff }), firstKept > 0 {
            result.removeFirst(firstKept)
        }
        if result.count > maxSamples {
            result.removeFirst(result.count - maxSamples)
        }
        return result
    }

    /// 取某个时间窗内要画的点：
    /// - 窗口开始前最近的一个点作为锚点带上，窗口起点处的连线方向才正确；
    /// - 窗口内没有任何采样时返回空（界面显示「正在记录」）；
    /// - 末尾补上「现在」的当前电量，曲线一直连到右边。
    public static func series(
        _ samples: [ChargeHistorySample],
        window: TimeInterval,
        now: TimeInterval,
        currentPercent: Int
    ) -> [ChargeHistorySample] {
        let value = min(max(currentPercent, 0), 100)
        guard !samples.isEmpty else { return [] }
        let sorted = samples.sorted { $0.time < $1.time }
        let cutoff = now - window
        let inside = sorted.filter { $0.time >= cutoff && $0.time <= now }
        guard !inside.isEmpty else { return [] }

        var result: [ChargeHistorySample] = []
        if let anchor = sorted.last(where: { $0.time < cutoff }),
           let first = inside.first,
           anchor.time < first.time {
            result.append(anchor)
        }
        result.append(contentsOf: inside)
        if let last = result.last, now - last.time < 0.5 {
            result[result.count - 1] = ChargeHistorySample(time: now, percent: value)
        } else {
            result.append(ChargeHistorySample(time: now, percent: value))
        }
        return result
    }

    /// 纵轴范围：贴合数据上下留余量，限制在 0…100；
    /// 数据完全平坦时也留出至少 4 个百分点的带，曲线不会贴在边线上。
    public static func yBounds(_ samples: [ChargeHistorySample]) -> (low: Int, high: Int) {
        guard let minP = samples.map({ $0.percent }).min(),
              let maxP = samples.map({ $0.percent }).max() else {
            return (0, 100)
        }
        let pad = max(2.0, (Double(maxP - minP) * 0.18).rounded(.up))
        var low = max(0, Int((Double(minP) - pad).rounded(.down)))
        var high = min(100, Int((Double(maxP) + pad).rounded(.up)))
        if high - low < 4 {
            let mid = (low + high) / 2
            low = max(0, mid - 2)
            high = min(100, low + 4)
            low = max(0, high - 4)
        }
        return (low, high)
    }

    /// 窗口首尾变化量（末 − 首）。少于两个点时无从谈起。
    public static func delta(_ series: [ChargeHistorySample]) -> Int? {
        guard series.count >= 2, let first = series.first, let last = series.last else {
            return nil
        }
        return last.percent - first.percent
    }

    /// 时间跨度文案：例如「24 小时前」「42 分钟前」「刚刚」。
    /// 接近整点的小时/分钟要向上进位，避免出现「60 分钟前」「24 小时前」写错成 23。
    public static func spanLabel(_ seconds: TimeInterval) -> String {
        if seconds >= 3570 {
            let hours = max(1, Int((seconds / 3600).rounded()))
            return "\(hours) 小时前"
        }
        if seconds >= 30 {
            let minutes = max(1, Int((seconds / 60).rounded()))
            return "\(minutes) 分钟前"
        }
        return "刚刚"
    }
}

/// 电量历史的持久化与发布。App 常驻运行，所以记录的是真实时间线而不是会话内数据。
@MainActor
public final class ChargeHistoryStore: ObservableObject {
    public static let shared = ChargeHistoryStore()

    @Published public private(set) var samples: [ChargeHistorySample] = []

    private static let storageKey = "BatteryPower.percentHistory"
    private let defaults: UserDefaults

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    /// 记录一次当前电量。绝大多数调用只是比较一下末尾采样，不会落盘。
    public func record(percent: Int, at date: Date = Date()) {
        let time = date.timeIntervalSince1970
        let updated = ChargeHistory.updated(samples, percent: percent, at: time)
        guard updated != samples else { return }
        samples = updated
        save()
    }

    /// 仅供 BatteryPreview 注入演示数据，不写盘。
    public func applyPreview(_ samples: [ChargeHistorySample]) {
        self.samples = samples
    }

    private func load() {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([ChargeHistorySample].self, from: data) else {
            return
        }
        samples = decoded
            .filter { (0...100).contains($0.percent) }
            .sorted { $0.time < $1.time }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(samples) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

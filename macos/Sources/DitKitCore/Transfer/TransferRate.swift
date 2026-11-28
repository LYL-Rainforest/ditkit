import Foundation

/// 传输速率采样：滑动窗口内计算瞬时字节速率。
///
/// 值类型 + 显式时间参数，便于确定性地单元测试。窗口内保留最近若干
/// 「累计字节 / 时间」样本，速率取窗口首尾的字节差 ÷ 时间差。
public struct RateSampler: Sendable {
    private let window: TimeInterval
    private var samples: [(at: Date, bytes: Int64)] = []

    /// - parameter window: 采样窗口秒数；小于 0.5 秒按 0.5 秒处理。
    public init(window: TimeInterval = 5) {
        self.window = max(0.5, window)
    }

    /// 停顿阈值：距上个样本超过这个时长（暂停/切任务），重建窗口。
    private var stall: TimeInterval { max(2, window * 0.6) }

    /// 记录一个累计字节样本，返回当前瞬时速率（字节/秒）。
    @discardableResult
    public mutating func add(_ bytes: Int64, at now: Date = Date()) -> Double {
        if let last = samples.last, now.timeIntervalSince(last.at) > stall {
            samples.removeAll()
        }
        samples.append((now, bytes))
        prune(before: now)
        return rate(at: now)
    }

    /// 当前瞬时速率（字节/秒），不写入新样本。
    /// 样本不足、倒退、或距最后样本超过停顿阈值时返回 0。
    public func rate(at now: Date = Date()) -> Double {
        guard samples.count >= 2,
              let first = samples.first, let last = samples.last,
              now.timeIntervalSince(last.at) <= stall else { return 0 }
        let dt = last.at.timeIntervalSince(first.at)
        guard dt > 0 else { return 0 }
        let delta = last.bytes - first.bytes
        guard delta > 0 else { return 0 }
        return Double(delta) / dt
    }

    /// 严格淘汰窗口外的旧样本：瞬时速率只反映窗口内的字节增量，
    /// 若保留窗口外的样本当基准，速率会被全程平均值稀释。
    private mutating func prune(before now: Date) {
        let cutoff = now.addingTimeInterval(-window)
        samples.removeAll { $0.at < cutoff }
    }

    public mutating func reset() { samples.removeAll() }
}

/// 用时与剩余时间的显示格式。
public enum TransferTimeFormat {
    /// 秒 → `00:35` / `1:02:35`；nil、负数或非有限值显示 `—`。
    public static func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }
}

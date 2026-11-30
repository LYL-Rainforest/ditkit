import Foundation
import Observation

// MARK: - 任务

public enum JobStatus: String, Sendable, Equatable, CaseIterable {
    case waiting
    case running
    case paused
    case done
    case failed
    case stopped

    public var displayName: String {
        switch self {
        case .waiting: return "待执行"
        case .running: return "执行中"
        case .paused: return "已暂停"
        case .done: return "完成"
        case .failed: return "失败"
        case .stopped: return "已取消"
        }
    }

    /// 已结束：不会再被调度，只能重试或移除。
    public var isFinished: Bool {
        self == .done || self == .failed || self == .stopped
    }

    /// 占用执行位（正在跑或暂停中）。
    public var isOccupyingRunner: Bool {
        self == .running || self == .paused
    }
}

/// 队列里的一个传输任务：启动瞬间把配置整份快照下来，
/// 之后无论界面上怎么改源/目标，本任务都按快照执行。
public struct TransferJob: Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let config: TransferConfig
    public let createdAt: Date
    public var status: JobStatus
    /// 一行说明：等待时为配置摘要，完成后为计数，失败时为原因。
    public var note: String
    public var progress: TransferProgress
    /// 配置摘要的原始文本，重试时用来还原 `note`。
    public let configSummary: String

    public init(id: UUID = UUID(), title: String, config: TransferConfig,
                createdAt: Date = Date(), status: JobStatus = .waiting,
                note: String = "", progress: TransferProgress = TransferProgress(),
                configSummary: String = "") {
        self.id = id
        self.title = title
        self.config = config
        self.createdAt = createdAt
        self.status = status
        self.note = note
        self.progress = progress
        self.configSummary = configSummary.isEmpty ? note : configSummary
    }

    public static func make(config: TransferConfig, at date: Date = Date()) -> TransferJob {
        let note = config.mode == .copy
            ? "\(config.sources.count) 个来源 · \(config.targets.count) 个目标 · \(config.algorithm.label) 校验"
            : "同步 · \(config.targets.count) 个目标 · \(config.algorithm.label) 校验"
        return TransferJob(title: title(for: config), config: config,
                           createdAt: date, note: note, configSummary: note)
    }

    /// 回到待执行：清空进度与结果说明，配置快照保持不变。
    mutating func resetForRetry() {
        status = .waiting
        progress = TransferProgress()
        note = configSummary
    }

    /// 标题只用于列表识别：来源名 + 目标名，太长时由界面截断。
    public static func title(for config: TransferConfig) -> String {
        let targetNames = config.targets.prefix(3)
            .map { $0.lastPathComponent }
            .joined(separator: "、")
        switch config.mode {
        case .copy:
            let head = config.sources.count == 1
                ? (config.sources.first?.lastPathComponent ?? "来源")
                : "\(config.sources.count) 项"
            return "复制 \(head) → \(targetNames)"
        case .sync:
            return "同步 \(config.sources.first?.lastPathComponent ?? "来源") → \(targetNames)"
        }
    }

    /// 完成后的计数摘要（与单次传输页的口径一致）。
    public static func summary(of result: TransferResult) -> String {
        var parts = ["复制 \(result.copied)", "更新 \(result.updated)"]
        if result.skipped > 0 { parts.append("跳过 \(result.skipped)") }
        if result.deleted > 0 { parts.append("删除 \(result.deleted)") }
        if result.partial > 0 { parts.append("断点 \(result.partial)") }
        if result.failed > 0 { parts.append("失败 \(result.failed)") }
        parts.append("校验通过 \(result.verifiedOK)")
        return parts.joined(separator: " · ")
    }
}

// MARK: - 队列

/// 串行任务队列：加入即排队，当前任务结束后自动跑下一个；单个任务失败只标记、不中断整队。
///
/// 任务执行直接复用 `TransferEngine`，不经过 `TransferController`——控制器只负责编辑当前配置，
/// 队列持有自己的配置快照，两边互不影响。
@MainActor
@Observable
public final class TransferQueueStore {
    public private(set) var jobs: [TransferJob] = []
    public private(set) var isRunning = false
    /// 整队暂停（暂停后不再启动后续任务）。
    public private(set) var isPaused = false
    /// 被单独暂停的那一项；整队暂停与单项暂停互斥。
    public private(set) var pausedJobID: UUID?
    public private(set) var currentJobID: UUID?
    public private(set) var message = "队列为空"
    /// 当前任务进度，供队列区显示细粒度进度。
    public private(set) var currentProgress = TransferProgress()

    @ObservationIgnored private var runControl: RunControl?
    @ObservationIgnored private var pumpTask: Task<Void, Never>?
    @ObservationIgnored private var stopRequested = false
    /// 正在被单项取消的任务，用于把结果说明写成「已取消」。
    @ObservationIgnored private var cancelRequestedID: UUID?
    /// 停止过程中有人点了开始，等本轮 drain 收尾后再启动。
    @ObservationIgnored private var restartPending = false

    public init() {}

    public var waitingCount: Int { jobs.filter { $0.status == .waiting }.count }
    public var finishedCount: Int { jobs.filter { $0.status.isFinished }.count }
    public var failedCount: Int { jobs.filter { $0.status == .failed }.count }

    public var summaryText: String {
        guard !jobs.isEmpty else { return "空" }
        var parts = ["\(jobs.count) 个任务"]
        if waitingCount > 0 { parts.append("待执行 \(waitingCount)") }
        if finishedCount > 0 { parts.append("已结束 \(finishedCount)") }
        if failedCount > 0 { parts.append("失败 \(failedCount)") }
        return parts.joined(separator: " · ")
    }

    public func job(_ id: UUID?) -> TransferJob? {
        guard let id else { return nil }
        return jobs.first { $0.id == id }
    }

    /// 加入队尾并自动开跑（若队列空闲）。
    @discardableResult
    public func enqueue(config: TransferConfig) -> TransferJob {
        let job = TransferJob.make(config: config)
        jobs.append(job)
        message = "已加入队列：\(job.title)"
        startIfNeeded()
        return job
    }

    public func remove(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        // 正在执行或暂停中的任务要先取消，不能直接从列表里拿掉。
        guard !jobs[index].status.isOccupyingRunner else { return }
        jobs.remove(at: index)
        if !isRunning { message = summaryText }
    }

    public func clearFinished() {
        jobs.removeAll { $0.status.isFinished }
        if !isRunning { message = summaryText }
    }

    /// 停止整队并清空列表（正在跑的任务会被停在文件边界）。
    public func clearAll() {
        if isRunning { stopRequested = true; runControl?.stop() }
        jobs.removeAll()
        isPaused = false
        pausedJobID = nil
        cancelRequestedID = nil
        restartPending = false
        message = "队列已清空"
    }

    // MARK: - 单项控制

    /// 单项「开始」：等待中的插到队首优先执行；已结束的按原配置重跑。
    public func startJob(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].status {
        case .running:
            return
        case .paused:
            resumeJob(id)
            return
        case .done, .failed, .stopped:
            jobs[index].resetForRetry()
        case .waiting:
            break
        }
        // 队首优先：放到第一个待执行任务的位置；队列空闲就立即开跑。
        prioritize(id)
        message = "已置顶：\(jobs.first(where: { $0.id == id })?.title ?? "")"
        startIfNeeded()
    }

    /// 单项暂停：只停这一项，队列里的后续任务仍会按顺序继续。
    public func pauseJob(_ id: UUID) {
        guard !isPaused, id == currentJobID, runControl != nil else { return }
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .running else { return }
        jobs[index].status = .paused
        jobs[index].note = "已暂停 · 当前文件处理完后停住"
        pausedJobID = id
        runControl?.pause()
        message = "已暂停：\(jobs[index].title)"
    }

    public func resumeJob(_ id: UUID) {
        guard pausedJobID == id else { return }
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        pausedJobID = nil
        isPaused = false
        jobs[index].status = .running
        jobs[index].note = "继续中…"
        runControl?.resume()
        message = "已继续：\(jobs[index].title)"
    }

    /// 单项取消：正在跑的停在文件边界并继续下一个；还没开始的直接作废。
    public func cancelJob(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].status {
        case .waiting:
            jobs[index].status = .stopped
            jobs[index].note = "已取消"
            message = "已取消：\(jobs[index].title)"
        case .running, .paused:
            guard id == currentJobID else { return }
            cancelRequestedID = id
            if pausedJobID == id { pausedJobID = nil }
            jobs[index].note = "正在取消…"
            runControl?.stop()
            message = "正在取消：\(jobs[index].title)"
        case .done, .failed, .stopped:
            return
        }
    }

    /// 整队暂停 / 继续；若当前只是单项暂停，这里也一并恢复。
    public func pauseOrResume() {
        guard isRunning else { return }
        if isPaused || pausedJobID != nil {
            isPaused = false
            pausedJobID = nil
            markCurrentAsRunning()
            runControl?.resume()
            message = "队列已继续"
        } else {
            isPaused = true
            pausedJobID = currentJobID
            markCurrentAsPaused()
            runControl?.pause()
            message = "队列已暂停（当前文件处理完后停住）"
        }
    }

    public func stopQueue() {
        guard isRunning else { return }
        stopRequested = true
        isPaused = false
        pausedJobID = nil
        runControl?.stop()
        message = "正在停止队列（等待当前文件完成）…"
    }

    // MARK: - 串行调度

    private func prioritize(_ id: UUID) {
        guard let from = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs.remove(at: from)
        let target = jobs.firstIndex(where: { $0.status == .waiting }) ?? jobs.count
        jobs.insert(job, at: target)
    }

    private func markCurrentAsPaused() {
        guard let id = currentJobID,
              let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .running else { return }
        jobs[index].status = .paused
        jobs[index].note = "已暂停 · 当前文件处理完后停住"
    }

    private func markCurrentAsRunning() {
        guard let id = currentJobID,
              let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].status == .paused else { return }
        jobs[index].status = .running
        jobs[index].note = "继续中…"
    }

    private func startIfNeeded() {
        guard !isRunning else { return }
        guard !stopRequested else { restartPending = true; return }
        guard jobs.contains(where: { $0.status == .waiting }) else { return }
        isRunning = true
        pumpTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while true {
            while isPaused && !stopRequested {
                try? await Task.sleep(for: .milliseconds(150))
            }
            if stopRequested { break }
            guard let index = jobs.firstIndex(where: { $0.status == .waiting }) else { break }

            let job = jobs[index]
            let jobID = job.id
            jobs[index].status = .running
            jobs[index].note = "准备中…"
            currentJobID = jobID
            currentProgress = TransferProgress()
            message = "正在执行：\(job.title)"

            // 空间预检：不足时直接判该任务失败并跳到下一个，不与用户交互（队列无人值守）。
            let estimate = await Task.detached(priority: .utility) {
                TransferEngine.estimateSpace(config: job.config)
            }.value
            if estimate.hasShortfall {
                finish(jobID, status: .failed,
                       note: "目标空间不足：" + (estimate.shortfallLines.first ?? "可用空间不够"))
                continue
            }

            let control = RunControl()
            runControl = control
            let result = await TransferEngine.execute(
                config: job.config,
                onProgress: { [weak self] progress in
                    guard let self, self.currentJobID == jobID else { return }
                    self.currentProgress = progress
                    if let i = self.jobs.firstIndex(where: { $0.id == jobID }) {
                        self.jobs[i].progress = progress
                    }
                },
                control: control,
                spaceEstimate: estimate
            )
            runControl = nil
            currentJobID = nil
            currentProgress = TransferProgress()

            if let error = result.errorMessage {
                finish(jobID, status: .failed, note: error)
            } else if result.stopped {
                let cancelled = cancelRequestedID == jobID
                finish(jobID, status: .stopped,
                       note: cancelled ? "已取消" : TransferJob.summary(of: result))
            } else {
                finish(jobID, status: .done, note: TransferJob.summary(of: result))
            }
            if cancelRequestedID == jobID { cancelRequestedID = nil }
            if pausedJobID == jobID { pausedJobID = nil }

            if stopRequested { break }
        }

        isRunning = false
        isPaused = false
        pausedJobID = nil
        currentJobID = nil
        runControl = nil
        pumpTask = nil
        stopRequested = false
        message = finalMessage()

        // 停止过程中有人点了「开始」，收尾后接着跑。
        if restartPending {
            restartPending = false
            startIfNeeded()
        }
    }

    private func finish(_ id: UUID, status: JobStatus, note: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].status = status
        jobs[index].note = note
        jobs[index].progress.phase = status.displayName
    }

    private func finalMessage() -> String {
        guard !jobs.isEmpty else { return "队列为空" }
        let done = jobs.filter { $0.status == .done }.count
        let failed = jobs.filter { $0.status == .failed }.count
        let stopped = jobs.filter { $0.status == .stopped }.count
        var parts = ["队列结束：完成 \(done)"]
        if failed > 0 { parts.append("失败 \(failed)") }
        if stopped > 0 { parts.append("停止 \(stopped)") }
        return parts.joined(separator: " · ")
    }
}

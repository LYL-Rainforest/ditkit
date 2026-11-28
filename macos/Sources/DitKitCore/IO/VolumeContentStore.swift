import Foundation
import Observation

/// 「内容分析」区的扫描状态。
///
/// 整卷扫描是重操作（百万级文件、数分钟），因此**只在用户点「开始扫描」时才发起**，
/// 不随页面出现而自动跑。切换卷或重新扫描时用 generation 丢弃过期结果，
/// 中途停止则保留已统计到的部分结果。
@MainActor
@Observable
public final class VolumeContentStore {
    /// 大文件排行保留条数。
    public var topLimit = 50
    public var result: VolumeContent?
    public var isScanning = false
    public var isStopping = false
    public var progress = ScanProgress()
    public var status = "尚未扫描"
    /// 大文件列表的类别筛选；nil 表示不筛选。
    public var selectedCategory: FileCategory?

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    public init() {}

    /// 当前应展示的大文件（已按类别筛选）。
    public var files: [FileRecord] {
        guard let result else { return [] }
        guard let category = selectedCategory else { return result.topFiles }
        return result.topFiles.filter { $0.category == category }
    }

    /// 有文件的类别，按占用降序。
    public var stats: [CategoryStat] {
        (result?.categories ?? []).filter { $0.fileCount > 0 }
    }

    /// 开始扫描某卷的全部文件。
    public func start(volume: VolumeInfo) async {
        cancelCurrent()
        generation += 1
        let gen = generation

        result = nil
        selectedCategory = nil
        progress = ScanProgress()
        isScanning = true
        isStopping = false
        status = "正在扫描 \(volume.name) 的全部文件…"

        let url = volume.url
        let limit = topLimit
        let task = Task.detached(priority: .utility) { [weak self] in
            let content = VolumeContentScanner.scan(
                root: url,
                topLimit: limit,
                isCancelled: { Task.isCancelled },
                onProgress: { snapshot in
                    Task { @MainActor [weak self] in
                        guard let self, gen == self.generation else { return }
                        self.progress = snapshot
                        self.status = "已扫描 \(snapshot.fileCount.formatted()) 个文件 · 累计 \(IOFormat.capacity(snapshot.totalBytes))"
                    }
                }
            )
            await self?.apply(content, gen: gen)
        }
        scanTask = task
    }

    /// 停止扫描：取消后扫描会尽快收尾，并把已统计的部分结果交回来。
    public func stop() {
        guard isScanning, !isStopping else { return }
        isStopping = true
        status = "正在停止…"
        scanTask?.cancel()
    }

    /// 清空结果（切换卷、刷新卷列表时调用）。
    public func reset() {
        cancelCurrent()
        generation += 1
        result = nil
        selectedCategory = nil
        progress = ScanProgress()
        isScanning = false
        isStopping = false
        status = "尚未扫描"
    }

    // MARK: - 内部

    private func cancelCurrent() {
        scanTask?.cancel()
        scanTask = nil
    }

    private func apply(_ content: VolumeContent, gen: Int) {
        guard gen == generation else { return }
        result = content
        isScanning = false
        isStopping = false
        scanTask = nil

        let seconds = String(format: "%.1f", content.elapsedSeconds)
        var parts = ["\(content.fileCount.formatted()) 个文件",
                     IOFormat.capacity(content.totalBytes),
                     "用时 \(seconds) 秒"]
        if content.skippedDirectories > 0 {
            parts.append("跳过 \(content.skippedDirectories) 个无权限目录")
        }
        let summary = parts.joined(separator: " · ")
        status = content.wasCancelled ? "已停止：\(summary)" : "扫描完成：\(summary)"
    }
}

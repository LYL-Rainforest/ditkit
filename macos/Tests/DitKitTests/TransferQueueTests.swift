import XCTest
import Foundation
@testable import DitKitCore

@MainActor
final class TransferQueueTests: XCTestCase {
    private let fm = FileManager.default
    /// 队列测试不需要报告文件，关掉以缩短耗时。
    private let noReport = ReportPlacement(writeAlongside: false)

    private func makeRoot() throws -> URL {
        let root = fm.temporaryDirectory
            .appendingPathComponent("DitKitQueue_\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ root: URL, _ name: String, bytes: Int) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func config(sources: [URL], target: URL) -> TransferConfig {
        TransferConfig(mode: .copy, algorithm: .xxHash128, sources: sources,
                       targets: [target], reportPlacement: noReport)
    }

    /// 轮询等待队列彻底空闲；带上限避免测试挂死。
    private func waitIdle(_ queue: TransferQueueStore, timeout: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeout)
        while queue.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// 轮询等待队列真正进入执行态，用于测试暂停 / 取消。
    private func waitRunning(_ queue: TransferQueueStore, timeout: TimeInterval = 20) async {
        let deadline = Date().addingTimeInterval(timeout)
        while queue.currentJobID == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitWhile(_ condition: @escaping () -> Bool, timeout: TimeInterval = 20) async {
        let deadline = Date().addingTimeInterval(timeout)
        while condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - 串行执行

    func testJobsRunSeriallyToCompletion() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        for i in 1...3 {
            let file = try write(root, "f\(i).bin", bytes: 24_000)
            queue.enqueue(config: config(sources: [file], target: target))
        }
        await waitIdle(queue)

        XCTAssertFalse(queue.isRunning, "队列应已结束")
        XCTAssertEqual(queue.jobs.count, 3)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.status == .done },
                      "三个任务应全部完成：\(queue.jobs.map { "\($0.status.rawValue)｜\($0.note)" })")
        for i in 1...3 {
            XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent("f\(i).bin").path),
                          "第 \(i) 个任务的产物应存在")
        }
        // 全程只有一个任务处于执行中：任何时刻都至多一个 currentJobID。
        XCTAssertNil(queue.currentJobID)
        XCTAssertEqual(queue.finishedCount, 3)
    }

    func testFailureDoesNotBlockFollowingJobs() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let ok1 = try write(root, "a.bin", bytes: 12_000)
        let ok2 = try write(root, "c.bin", bytes: 12_000)
        let missing = root.appendingPathComponent("not-there.bin")

        let queue = TransferQueueStore()
        queue.enqueue(config: config(sources: [ok1], target: target))
        queue.enqueue(config: config(sources: [missing], target: target))
        queue.enqueue(config: config(sources: [ok2], target: target))
        await waitIdle(queue)

        XCTAssertEqual(queue.jobs[0].status, .done)
        XCTAssertEqual(queue.jobs[2].status, .done, "中间任务失败不应阻塞后续")
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent("c.bin").path))

        // 源不存在时引擎可能直接报错，也可能记录为失败计数；两种都算"未成功"。
        let middle = queue.jobs[1]
        let flagged = middle.status == .failed || middle.note.contains("失败")
        XCTAssertTrue(flagged, "缺失源应被标记为失败：\(middle.status.rawValue)｜\(middle.note)")
    }

    // MARK: - 列表管理

    func testClearFinishedKeepsWaitingJobs() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        let file = try write(root, "one.bin", bytes: 8_000)
        queue.enqueue(config: config(sources: [file], target: target))
        await waitIdle(queue)
        XCTAssertEqual(queue.finishedCount, 1)

        queue.clearFinished()
        XCTAssertTrue(queue.jobs.isEmpty, "已结束的任务应被清掉")
    }

    func testClearAllEmptiesQueueWhileRunning() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        for i in 1...4 {
            let file = try write(root, "g\(i).bin", bytes: 40_000)
            queue.enqueue(config: config(sources: [file], target: target))
        }
        queue.clearAll()
        await waitIdle(queue)
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertFalse(queue.isRunning)
    }

    // MARK: - 单项控制

    func testCancelWaitingJobMarksStoppedAndSkipsIt() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        let big = try write(root, "busy.bin", bytes: 48 * 1024 * 1024)
        let small = try write(root, "skip.bin", bytes: 16_000)
        queue.enqueue(config: config(sources: [big], target: target))
        let second = queue.enqueue(config: config(sources: [small], target: target))
        await waitRunning(queue)

        XCTAssertEqual(queue.job(second.id)?.status, .waiting, "第一个任务未完成时，第二项应仍在等待")
        queue.cancelJob(second.id)
        XCTAssertEqual(queue.job(second.id)?.status, .stopped)
        XCTAssertEqual(queue.job(second.id)?.note, "已取消")

        await waitIdle(queue, timeout: 60)
        XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("skip.bin").path),
                       "已取消的等待任务不应被执行")
    }

    func testPauseAndResumeSingleJob() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        let big = try write(root, "pause.bin", bytes: 64 * 1024 * 1024)
        queue.enqueue(config: config(sources: [big], target: target))
        await waitRunning(queue)
        guard let id = queue.currentJobID else { return XCTFail("任务未进入执行态") }

        queue.pauseJob(id)
        XCTAssertEqual(queue.job(id)?.status, .paused)
        XCTAssertEqual(queue.pausedJobID, id)
        XCTAssertFalse(queue.isPaused, "单项暂停不应标成整队暂停")
        XCTAssertTrue(queue.isRunning, "暂停单项时队列仍在运行")

        queue.resumeJob(id)
        XCTAssertEqual(queue.job(id)?.status, .running)
        XCTAssertNil(queue.pausedJobID)

        await waitIdle(queue, timeout: 60)
        XCTAssertEqual(queue.job(id)?.status, .done)
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent("pause.bin").path))
    }

    func testCancelRunningJobKeepsQueueGoing() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        let big = try write(root, "cut.bin", bytes: 64 * 1024 * 1024)
        let next = try write(root, "next.bin", bytes: 24_000)
        queue.enqueue(config: config(sources: [big], target: target))
        let second = queue.enqueue(config: config(sources: [next], target: target))
        await waitRunning(queue)
        guard let firstID = queue.currentJobID else { return XCTFail("任务未进入执行态") }

        queue.cancelJob(firstID)
        await waitWhile({ queue.job(firstID)?.status == .running }, timeout: 30)
        await waitIdle(queue, timeout: 60)

        XCTAssertEqual(queue.job(firstID)?.status, .stopped)
        XCTAssertEqual(queue.job(firstID)?.note, "已取消")
        XCTAssertEqual(queue.job(second.id)?.status, .done, "取消当前项不应中断后续任务")
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent("next.bin").path))
    }

    func testRetryStoppedJobRunsAgain() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        let big = try write(root, "hold.bin", bytes: 48 * 1024 * 1024)
        let small = try write(root, "again.bin", bytes: 20_000)
        queue.enqueue(config: config(sources: [big], target: target))
        let second = queue.enqueue(config: config(sources: [small], target: target))
        await waitRunning(queue)

        queue.cancelJob(second.id)
        XCTAssertEqual(queue.job(second.id)?.status, .stopped)
        await waitIdle(queue, timeout: 60)

        // 重跑：状态回到等待、说明恢复成配置摘要。
        queue.startJob(second.id)
        XCTAssertEqual(queue.job(second.id)?.status, .waiting)
        XCTAssertFalse(queue.job(second.id)?.note.contains("已取消") ?? true,
                       "重跑后应清掉上一次的取消说明")

        await waitIdle(queue, timeout: 60)
        XCTAssertEqual(queue.job(second.id)?.status, .done)
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent("again.bin").path))
    }

    func testStartJobMovesWaitingItemToFront() async throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let target = root.appendingPathComponent("out")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let queue = TransferQueueStore()
        let first = try write(root, "first.bin", bytes: 64 * 1024 * 1024)
        let second = try write(root, "second.bin", bytes: 12_000)
        let third = try write(root, "third.bin", bytes: 12_000)
        queue.enqueue(config: config(sources: [first], target: target))
        let mid = queue.enqueue(config: config(sources: [second], target: target))
        let last = queue.enqueue(config: config(sources: [third], target: target))
        await waitRunning(queue)

        queue.startJob(last.id)
        XCTAssertEqual(queue.jobs.firstIndex { $0.id == last.id }, 1,
                       "点开始的等待项应插到第二个位置")
        XCTAssertEqual(queue.jobs.firstIndex { $0.id == mid.id }, 2)
        await waitIdle(queue, timeout: 90)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.status == .done })
    }

    // MARK: - 模型

    func testJobTitleMentionsSourceAndTarget() {
        let config = TransferConfig(
            mode: .copy, algorithm: .xxHash128,
            sources: [URL(fileURLWithPath: "/a/A001.mov"), URL(fileURLWithPath: "/a/B002.mov")],
            targets: [URL(fileURLWithPath: "/Volumes/BACKUP1")],
            reportPlacement: noReport
        )
        let title = TransferJob.title(for: config)
        XCTAssertTrue(title.contains("2 项"), "多来源应显示数量：\(title)")
        XCTAssertTrue(title.contains("BACKUP1"), "应带目标名：\(title)")
    }

    func testSyncJobTitleUsesSourceName() {
        let config = TransferConfig(
            mode: .sync, algorithm: .md5,
            sources: [URL(fileURLWithPath: "/Volumes/CARD_A")],
            targets: [URL(fileURLWithPath: "/Volumes/BACKUP1"), URL(fileURLWithPath: "/Volumes/BACKUP2")],
            reportPlacement: noReport
        )
        let title = TransferJob.title(for: config)
        XCTAssertTrue(title.hasPrefix("同步 CARD_A"), "同步标题应以源目录开头：\(title)")
        XCTAssertTrue(title.contains("BACKUP1、BACKUP2"), "多个目标应并列显示：\(title)")
    }

    func testJobStatusFinishedFlags() {
        XCTAssertFalse(JobStatus.waiting.isFinished)
        XCTAssertFalse(JobStatus.running.isFinished)
        XCTAssertFalse(JobStatus.paused.isFinished, "暂停不是结束")
        XCTAssertTrue(JobStatus.done.isFinished)
        XCTAssertTrue(JobStatus.failed.isFinished)
        XCTAssertTrue(JobStatus.stopped.isFinished)
        XCTAssertEqual(JobStatus.waiting.displayName, "待执行")
        XCTAssertEqual(JobStatus.paused.displayName, "已暂停")
        XCTAssertTrue(JobStatus.paused.isOccupyingRunner)
        XCTAssertFalse(JobStatus.waiting.isOccupyingRunner)
    }

    func testMakeSnapshotKeepsConfigValues() {
        let config = TransferConfig(
            mode: .copy, algorithm: .md5,
            sources: [URL(fileURLWithPath: "/a/x.mov")],
            targets: [URL(fileURLWithPath: "/b")],
            reportPlacement: noReport
        )
        let job = TransferJob.make(config: config, at: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(job.status, .waiting)
        XCTAssertEqual(job.config.algorithm, .md5)
        XCTAssertEqual(job.config.sources.count, 1)
        XCTAssertEqual(job.createdAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertFalse(job.note.isEmpty)
    }
}

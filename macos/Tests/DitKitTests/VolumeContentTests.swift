import XCTest
import Foundation
@testable import DitKitCore

final class VolumeContentTests: XCTestCase {
    private let fm = FileManager.default

    private func makeRoot() throws -> URL {
        let root = fm.temporaryDirectory
            .appendingPathComponent("DitKitContent_\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - 分类

    func testCategoryClassifiesCommonExtensions() {
        XCTAssertEqual(FileCategory(ext: "MOV"), .video)
        XCTAssertEqual(FileCategory(ext: ".braw"), .video)
        XCTAssertEqual(FileCategory(ext: "mxf"), .video)
        XCTAssertEqual(FileCategory(ext: "wav"), .audio)
        XCTAssertEqual(FileCategory(ext: "exr"), .image)
        XCTAssertEqual(FileCategory(ext: "pdf"), .document)
        XCTAssertEqual(FileCategory(ext: "7z"), .archive)
        XCTAssertEqual(FileCategory(ext: "fcpxml"), .project)
        XCTAssertEqual(FileCategory(ext: ""), .other)
        XCTAssertEqual(FileCategory(ext: "xyz"), .other)
    }

    func testCategoryDisplayNamesCoverAllCases() {
        XCTAssertEqual(FileCategory.allCases.count, 7)
        XCTAssertEqual(FileCategory.video.displayName, "视频")
        XCTAssertEqual(FileCategory.other.displayName, "其它")
        XCTAssertTrue(FileCategory.allCases.allSatisfy { !$0.systemImage.isEmpty })
    }

    // MARK: - 扫描

    func testScanRanksFilesAcrossNestedDirectories() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("a/deep"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 300_000).write(to: root.appendingPathComponent("a/deep/big.bin"))
        try Data(repeating: 2, count: 100_000).write(to: root.appendingPathComponent("a/mid.mov"))
        try Data(repeating: 3, count: 20_000).write(to: root.appendingPathComponent("small.wav"))

        let content = VolumeContentScanner.scan(root: root, topLimit: 10)
        XCTAssertEqual(content.fileCount, 3, "跨层级全部计入")
        XCTAssertEqual(content.topFiles.map(\.name), ["big.bin", "mid.mov", "small.wav"], "按字节降序")
        XCTAssertEqual(content.topFiles.map(\.category), [.other, .video, .audio])
        XCTAssertGreaterThanOrEqual(content.totalBytes, 420_000)
        XCTAssertFalse(content.wasCancelled)
        XCTAssertEqual(content.rootPath, root.standardizedFileURL.path)
    }

    func testScanAggregatesCategoriesConsistently() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 1, count: 100_000).write(to: root.appendingPathComponent("a.mov"))
        try Data(repeating: 2, count: 60_000).write(to: root.appendingPathComponent("b.wav"))
        try Data(repeating: 3, count: 30_000).write(to: root.appendingPathComponent("c.pdf"))
        try Data(repeating: 4, count: 10_000).write(to: root.appendingPathComponent("d.dat"))

        let content = VolumeContentScanner.scan(root: root, topLimit: 4)
        XCTAssertEqual(content.category(.video).fileCount, 1)
        XCTAssertGreaterThanOrEqual(content.category(.video).bytes, 100_000)
        XCTAssertEqual(content.category(.audio).fileCount, 1)
        XCTAssertEqual(content.category(.document).fileCount, 1)
        XCTAssertEqual(content.category(.other).fileCount, 1)
        XCTAssertEqual(content.category(.archive).fileCount, 0)

        let sum = content.categories.reduce(Int64(0)) { $0 + $1.bytes }
        XCTAssertEqual(sum, content.totalBytes, "七类之和应等于总量，不重不漏")
        XCTAssertEqual(content.categories.map(\.bytes), content.categories.map(\.bytes).sorted(by: >),
                       "类别按占用降序")
        XCTAssertEqual(content.category(.video).ratio(total: content.totalBytes),
                       Double(content.category(.video).bytes) / Double(content.totalBytes),
                       accuracy: 0.0001)
    }

    func testTopLimitTruncatesButKeepsTotals() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        for i in 1...5 {
            try Data(repeating: UInt8(i), count: i * 50_000)
                .write(to: root.appendingPathComponent("f\(i).bin"))
        }

        let content = VolumeContentScanner.scan(root: root, topLimit: 2)
        XCTAssertEqual(content.topFiles.count, 2, "只保留前 2 大")
        XCTAssertEqual(content.topFiles.map(\.name), ["f5.bin", "f4.bin"])
        XCTAssertEqual(content.fileCount, 5, "总量统计不受 topLimit 影响")
        XCTAssertGreaterThanOrEqual(content.totalBytes, 750_000)
    }

    func testLargestFiltersByCategory() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 1, count: 200_000).write(to: root.appendingPathComponent("a.mov"))
        try Data(repeating: 2, count: 150_000).write(to: root.appendingPathComponent("b.mov"))
        try Data(repeating: 3, count: 100_000).write(to: root.appendingPathComponent("c.wav"))

        let content = VolumeContentScanner.scan(root: root, topLimit: 10)
        XCTAssertEqual(content.largest(.video).map(\.name), ["a.mov", "b.mov"])
        XCTAssertEqual(content.largest(.audio).map(\.name), ["c.wav"])
        XCTAssertTrue(content.largest(.archive).isEmpty)
    }

    func testHardLinkIsCountedOnce() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("original.bin")
        try Data(repeating: 1, count: 200_000).write(to: original)
        try fm.linkItem(at: original, to: root.appendingPathComponent("hardlink.bin"))
        try Data(repeating: 2, count: 1_000).write(to: root.appendingPathComponent("other.txt"))

        let content = VolumeContentScanner.scan(root: root, topLimit: 10)
        XCTAssertEqual(content.fileCount, 2, "硬链接指向同一 inode，只计一次")
        XCTAssertEqual(content.topFiles.filter { $0.bytes >= 200_000 }.count, 1)
        XCTAssertGreaterThanOrEqual(content.totalBytes, 201_000)
        XCTAssertLessThan(content.totalBytes, 401_000, "不应把硬链接算成两份空间")
    }

    func testHiddenFilesAndSymbolicLinksAreSkipped() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 1, count: 50_000).write(to: root.appendingPathComponent("visible.bin"))
        try Data(repeating: 2, count: 80_000).write(to: root.appendingPathComponent(".hidden.bin"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link.bin"),
                                  withDestinationURL: root.appendingPathComponent("visible.bin"))

        let content = VolumeContentScanner.scan(root: root, topLimit: 10)
        XCTAssertEqual(content.fileCount, 1)
        XCTAssertEqual(content.topFiles.map(\.name), ["visible.bin"])
    }

    func testCancellationReturnsPartialResult() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 1, count: 10_000).write(to: root.appendingPathComponent("a.bin"))

        let content = VolumeContentScanner.scan(root: root, isCancelled: { true })
        XCTAssertTrue(content.wasCancelled)
        XCTAssertEqual(content.fileCount, 0)
        XCTAssertTrue(content.topFiles.isEmpty)
    }

    func testProgressReportsInBatches() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        for i in 0..<2_500 {
            try Data([1]).write(to: root.appendingPathComponent("f\(i).bin"))
        }

        var reports: [ScanProgress] = []
        let content = VolumeContentScanner.scan(root: root, topLimit: 5, onProgress: { reports.append($0) })

        XCTAssertEqual(content.fileCount, 2_500)
        XCTAssertFalse(reports.isEmpty, "超过一批数量后应上报进度")
        XCTAssertTrue(reports.allSatisfy { $0.fileCount % VolumeContentScanner.progressInterval == 0 },
                      "只在整批边界上报，避免刷屏")
        XCTAssertLessThanOrEqual(reports.count, 2)
        XCTAssertEqual(reports.last?.fileCount, 2_000)
    }

    func testEmptyDirectoryYieldsEmptyContent() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }

        let content = VolumeContentScanner.scan(root: root, topLimit: 10)
        XCTAssertTrue(content.isEmpty)
        XCTAssertEqual(content.categories.count, 7, "无文件的类别也给出 0 值")
        XCTAssertEqual(content.totalBytes, 0)
    }
}

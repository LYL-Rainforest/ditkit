import XCTest
import Foundation
@testable import DitKitCore

final class TransferTests: XCTestCase {

    // MARK: - xxHash128 官方测试向量（与 `xxhsum -H2` 逐字节一致）

    func testXXH128Empty() async throws {
        let url = try makeFile(bytes: [])
        let (hash, size) = try await FileHasher.hash(fileAt: url, algorithm: .xxHash128)
        XCTAssertEqual(size, 0)
        XCTAssertEqual(hash, "99aa06d3014798d86001c324468d497f")
    }

    func testXXH128OneZeroByte() async throws {
        let url = try makeFile(bytes: [0x00])
        let (hash, size) = try await FileHasher.hash(fileAt: url, algorithm: .xxHash128)
        XCTAssertEqual(size, 1)
        XCTAssertEqual(hash, "a6cd5e9392000f6ac44bdff4074eecdb")
    }

    func testXXH128OneKilobyteZeros() async throws {
        let url = try makeFile(bytes: [UInt8](repeating: 0, count: 1024))
        let (hash, size) = try await FileHasher.hash(fileAt: url, algorithm: .xxHash128)
        XCTAssertEqual(size, 1024)
        XCTAssertEqual(hash, "0717191e67688313de5f15ab6daf7941")
    }

    func testXXH128TenMiBZeros() async throws {
        let url = try makeFile(bytes: [UInt8](repeating: 0, count: 10 * 1024 * 1024))
        let (hash, size) = try await FileHasher.hash(fileAt: url, algorithm: .xxHash128)
        XCTAssertEqual(size, Int64(10 * 1024 * 1024))
        XCTAssertEqual(hash, "c8a31a1122549fd37f74f91cf4508e33")
    }

    // MARK: - MD5 参考向量

    func testMD5Empty() async throws {
        let url = try makeFile(bytes: [])
        let (hash, _) = try await FileHasher.hash(fileAt: url, algorithm: .md5)
        XCTAssertEqual(hash, "d41d8cd98f00b204e9800998ecf8427e")
    }

    func testMD5ABC() async throws {
        let url = try makeFile(bytes: Array("abc".utf8))
        let (hash, _) = try await FileHasher.hash(fileAt: url, algorithm: .md5)
        XCTAssertEqual(hash, "900150983cd24fb0d6963f7d28e17f72")
    }

    // MARK: - 复制模式往返 + ASC MHL 清单

    func testCopyModeRoundTripAndMHL() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitTransferTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        // 源：一个文件 + 一个文件夹（多文件夹整体保留规则用两个文件夹验证）。
        let src = tmp.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let f1 = src.appendingPathComponent("a.txt")
        try "hello".write(to: f1, atomically: true, encoding: .utf8)

        let dirA = src.appendingPathComponent("dirA")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try "x".write(to: dirA.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)

        let dirB = src.appendingPathComponent("dirB")
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try "y".write(to: dirB.appendingPathComponent("y.txt"), atomically: true, encoding: .utf8)

        let target = tmp.appendingPathComponent("target")
        let config = TransferConfig(
            mode: .copy, algorithm: .xxHash128,
            sources: [f1, dirA, dirB],
            targets: [target]
        )
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(result.errorMessage, result.errorMessage ?? "")
        // a.txt 复制；dirA、dirB 作为多文件夹整体保留。
        XCTAssertEqual(result.copied, 3, "应为：a.txt、dirA/x.txt、dirB/y.txt")
        XCTAssertEqual(result.verifiedOK, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("a.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("dirA/x.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("dirB/y.txt").path))
        XCTAssertEqual(result.reportURLs.count, 2, "每个目标根一组报告：manifest + PDF")
        let reportURL = result.reportURLs[0]
        XCTAssertTrue(reportURL.pathExtension == "mhl")
        XCTAssertEqual(reportURL.deletingLastPathComponent().lastPathComponent, "ascmhl",
                       "manifest 必须落在 <目标>/ascmhl/")
        for url in result.reportURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        let mhl = try String(contentsOf: reportURL, encoding: .utf8)
        XCTAssertTrue(mhl.contains("<hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\">"))
        XCTAssertTrue(mhl.contains("<process>transfer</process>"))
        XCTAssertTrue(mhl.contains("<xxh128>"))
        XCTAssertTrue(mhl.contains("<path"))
        XCTAssertTrue(mhl.contains("<xxh128 action=\"original\">"))
        // PDF 报告与 manifest 同目录（ascmhl/），存在且为合法 PDF 文件头。
        let pdfURL = try XCTUnwrap(result.reportURLs.first { $0.pathExtension == "pdf" })
        XCTAssertEqual(pdfURL.deletingLastPathComponent(), reportURL.deletingLastPathComponent())
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfURL.path))
        let pdfHeader = try Data(contentsOf: pdfURL).prefix(5)
        XCTAssertEqual(String(data: pdfHeader, encoding: .ascii), "%PDF-")

        // 第二次传输：目标已存在 → 哈希校验一致后跳过，跳过记录必须带哈希。
        // ASC MHL 代际累积：新一轮写 0002，旧 manifest 保留，chain 记录两代。
        let second = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(second.errorMessage, second.errorMessage ?? "")
        XCTAssertEqual(second.copied, 0)
        XCTAssertEqual(second.updated, 0)
        XCTAssertEqual(second.skipped, 3)
        XCTAssertEqual(second.reportURLs.count, 2)
        for record in second.records where record.action == .skipped {
            XCTAssertFalse(record.sourceHash.isEmpty, "跳过记录应带源哈希")
            XCTAssertFalse(record.targetHash.isEmpty, "跳过记录应带目标哈希")
            XCTAssertEqual(record.sourceHash, record.targetHash, "哈希一致才允许跳过")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportURL.path),
                      "代际累积：上一代 manifest 绝不能被删除")
        let secondMHL = try XCTUnwrap(second.reportURLs.first { $0.pathExtension == "mhl" })
        XCTAssertTrue(secondMHL.lastPathComponent.hasPrefix("0002_"),
                      "第二轮应新增 0002 代: \(secondMHL.lastPathComponent)")
        XCTAssertEqual(MHLReader.readChain(inRoot: target).count, 2, "chain 应记录两代")
    }

    // MARK: - 同步模式（多目标，多删少补）+ ASC MHL 清单

    func testSyncModeMultiTargetAndMHL() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitSyncTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        // 源目录：a.txt + sub/b.txt。
        let src = tmp.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "hello".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "world".write(to: src.appendingPathComponent("sub/b.txt"), atomically: true, encoding: .utf8)

        // 目标 1：预置多余文件 stale.txt 与多余目录 extra/junk.txt（验证「多删」）。
        let t1 = tmp.appendingPathComponent("t1")
        try FileManager.default.createDirectory(at: t1.appendingPathComponent("extra"), withIntermediateDirectories: true)
        try "old".write(to: t1.appendingPathComponent("stale.txt"), atomically: true, encoding: .utf8)
        try "junk".write(to: t1.appendingPathComponent("extra/junk.txt"), atomically: true, encoding: .utf8)

        // 目标 2：空目录（验证「少补」）。
        let t2 = tmp.appendingPathComponent("t2")
        try FileManager.default.createDirectory(at: t2, withIntermediateDirectories: true)

        let config = TransferConfig(
            mode: .sync, algorithm: .xxHash128,
            sources: [src],
            targets: [t1, t2]
        )
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(result.errorMessage, result.errorMessage ?? "")

        let fm = FileManager.default
        // 两个目标都应与源完全对齐。
        for t in [t1, t2] {
            XCTAssertTrue(fm.fileExists(atPath: t.appendingPathComponent("a.txt").path))
            XCTAssertTrue(fm.fileExists(atPath: t.appendingPathComponent("sub/b.txt").path))
        }
        // 目标 1 的多余项应被删除。
        XCTAssertFalse(fm.fileExists(atPath: t1.appendingPathComponent("stale.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: t1.appendingPathComponent("extra").path))
        // 统计：每个目标复制 2 个文件 → copied=4；多删 stale.txt + extra 目录 → deleted=2。
        XCTAssertEqual(result.copied, 4)
        XCTAssertEqual(result.deleted, 2)
        XCTAssertEqual(result.verifiedOK, 4)
        // 每个目标根各一组报告：ASC MHL 清单 + PDF 明细表。
        XCTAssertEqual(result.reportURLs.count, 4)
        let mhlCount = result.reportURLs.filter { $0.pathExtension == "mhl" }.count
        let pdfCount = result.reportURLs.filter { $0.pathExtension == "pdf" }.count
        XCTAssertEqual(mhlCount, 2)
        XCTAssertEqual(pdfCount, 2)
        for url in result.reportURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            if url.pathExtension == "pdf" {
                let header = try Data(contentsOf: url).prefix(5)
                XCTAssertEqual(String(data: header, encoding: .ascii), "%PDF-")
            }
        }

        // 标准 `<hashes>`：删除项（stale.txt）不进清单；完整明细改由同目录 PDF 承载。
        let t1Prefix = t1.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let t1MHL = try XCTUnwrap(result.reportURLs.first {
            $0.pathExtension == "mhl" && $0.resolvingSymlinksInPath().path.hasPrefix(t1Prefix)
        })
        XCTAssertEqual(t1MHL.deletingLastPathComponent().lastPathComponent, "ascmhl")
        let firstXML = try String(contentsOf: t1MHL, encoding: .utf8)
        XCTAssertFalse(firstXML.contains("dk:report"), "新版清单不含自定义扩展段")
        let firstHashes = firstXML.components(separatedBy: "</hashes>").first ?? ""
        XCTAssertFalse(firstHashes.contains("stale.txt"), "已删除文件不应进标准哈希清单")
        XCTAssertTrue(firstHashes.contains("a.txt"))
        XCTAssertTrue(firstHashes.contains("<xxh128 action=\"original\">"))

        // 第二次同步：全部跳过，且跳过记录带哈希校验（源=目标才允许跳过）。
        let second = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(second.errorMessage, second.errorMessage ?? "")
        XCTAssertEqual(second.copied, 0)
        XCTAssertEqual(second.updated, 0)
        XCTAssertEqual(second.skipped, 4)
        XCTAssertEqual(second.deleted, 0)
        for record in second.records where record.action == .skipped {
            XCTAssertFalse(record.sourceHash.isEmpty, "跳过记录应带源哈希")
            XCTAssertFalse(record.targetHash.isEmpty, "跳过记录应带目标哈希")
            XCTAssertEqual(record.sourceHash, record.targetHash, "哈希一致才允许跳过")
        }
        // 跳过项进入标准哈希清单，并按规范记为 verified（哈希与既有记录一致）。
        let secondMHLs = second.reportURLs.filter { $0.pathExtension == "mhl" }
        XCTAssertEqual(secondMHLs.count, 2)
        for url in secondMHLs {
            let xml = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(xml.contains("action=\"verified\""), "跳过项应以 verified 语义记录")
            let hashes = xml.components(separatedBy: "</hashes>").first ?? ""
            XCTAssertTrue(hashes.contains("a.txt"))
        }
    }

    // MARK: - 暂停 / 停止（文件边界 + 部分报告）

    func testCopyStopWritesPartialReport() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitCopyStopTest_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try "a".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "b".write(to: src.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let target = tmp.appendingPathComponent("target")
        let config = TransferConfig(mode: .copy, algorithm: .xxHash128, sources: [src], targets: [target])
        let control = RunControl()
        let result = await TransferEngine.execute(config: config, onProgress: { p in
            if p.filesDone == 1 { control.stop() }
        }, control: control)
        XCTAssertNil(result.errorMessage, result.errorMessage ?? "")
        XCTAssertTrue(result.stopped)
        XCTAssertEqual(result.copied, 1)
        XCTAssertEqual(result.records.count, 1)
        XCTAssertEqual(result.reportURLs.count, 2, "停止后仍生成 MHL + PDF")
        let mhl = try XCTUnwrap(result.reportURLs.first { $0.pathExtension == "mhl" })
        let xml = try String(contentsOf: mhl, encoding: .utf8)
        XCTAssertEqual(xml.components(separatedBy: "<hash>").count - 1, 1, "部分清单只含已完成项")
        let pdf = try XCTUnwrap(result.reportURLs.first { $0.pathExtension == "pdf" })
        XCTAssertTrue(fm.fileExists(atPath: pdf.path))
        let copiedNames = try fm.contentsOfDirectory(atPath: target.path).filter { name in
            // 目标根现在只有媒体文件 + ascmhl/ 目录。
            name != "ascmhl"
        }
        XCTAssertEqual(copiedNames.count, 1, "停止后第二个文件不应被复制")
    }

    func testCopyPauseAndResumeCompletes() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitCopyPauseTest_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try "a".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "b".write(to: src.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let target = tmp.appendingPathComponent("target")
        let config = TransferConfig(mode: .copy, algorithm: .xxHash128, sources: [src], targets: [target])
        let control = RunControl()
        let resumeTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            control.resume()
        }
        let result = await TransferEngine.execute(config: config, onProgress: { p in
            if p.filesDone == 1 { control.pause() }
        }, control: control)
        await resumeTask.value
        XCTAssertFalse(result.stopped)
        XCTAssertEqual(result.copied, 2, "恢复后应继续把剩余文件传完")
    }

    func testSyncStopSkipsCleanup() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitSyncStopTest_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try "hello".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let target = tmp.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try "old".write(to: target.appendingPathComponent("stale.txt"), atomically: true, encoding: .utf8)
        let config = TransferConfig(mode: .sync, algorithm: .xxHash128, sources: [src], targets: [target])
        let control = RunControl()
        let result = await TransferEngine.execute(config: config, onProgress: { p in
            if p.filesDone == 1 { control.stop() }
        }, control: control)
        XCTAssertTrue(result.stopped)
        XCTAssertEqual(result.copied, 1)
        XCTAssertEqual(result.deleted, 0, "停止后不应再进入清理多余项阶段")
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent("stale.txt").path))
    }

    /// 第二个目标目录无法创建（父路径是普通文件）导致中途抛错时，
    /// 第一个目标已完成的记录必须保留，报告不能变成空清单。
    func testMidwayErrorKeepsCompletedRecords() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitMidError_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let source = tmp.appendingPathComponent("a.txt")
        try "hello".write(to: source, atomically: true, encoding: .utf8)
        let target1 = tmp.appendingPathComponent("target1")
        // blocker 是文件，blocker/sub 无法作为目录创建 → 处理第二个目标时抛错。
        let blocker = tmp.appendingPathComponent("blocker")
        try "not a dir".write(to: blocker, atomically: true, encoding: .utf8)
        let target2 = blocker.appendingPathComponent("sub")

        let config = TransferConfig(
            mode: .copy, algorithm: .xxHash128,
            sources: [source], targets: [target1, target2]
        )
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })

        XCTAssertNotNil(result.errorMessage, "应上报第二个目标目录创建失败")
        XCTAssertEqual(result.records.count, 1, "第一个目标已完成的记录必须保留")
        XCTAssertEqual(result.records.first?.relativePath, "a.txt")
        XCTAssertTrue(result.errorMessage?.contains("已完成 1 项") == true,
                      "错误提示应说明已保留部分结果")
    }

    /// 大文件同大小但内容不同 → 更新时复用比对阶段的源哈希（跳过二次哈希），
    /// 结果里的 sourceHash 仍必须正确，且目标内容确实被替换、校验通过。
    func testLargeUpdateReusesComparedHashCorrectly() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitHashReuse_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let srcDir = tmp.appendingPathComponent("src")
        let dstDir = tmp.appendingPathComponent("dst")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

        let big = 5 * 1024 * 1024  // ≥ 4 MiB，走直传+哈希复用路径
        let srcFile = srcDir.appendingPathComponent("big.bin")
        let dstFile = dstDir.appendingPathComponent("big.bin")
        try Data(repeating: 0xAB, count: big).write(to: srcFile)
        try Data(repeating: 0xCD, count: big).write(to: dstFile)  // 同大小、不同内容
        let expectedHash = try await FileHasher.hash(fileAt: srcFile, algorithm: .xxHash128).value

        let config = TransferConfig(mode: .copy, algorithm: .xxHash128,
                                    sources: [srcFile], targets: [dstDir])
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })

        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(result.records.count, 1)
        XCTAssertEqual(result.records.first?.action, .updated)
        XCTAssertEqual(result.records.first?.sourceHash, expectedHash, "复用哈希必须等于真实源哈希")
        XCTAssertTrue(result.records.first?.verified == true, "更新后源与目标应校验一致")
        let dstHash = try await FileHasher.hash(fileAt: dstFile, algorithm: .xxHash128).value
        XCTAssertEqual(dstHash, expectedHash, "目标内容应被替换成源内容")
    }

    /// 符号链接（无论指向文件还是目录）都不参与传输，避免跟随到目录树外或哈希目录出错。
    func testWalkFilesSkipsSymlinks() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitSymlink_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        try "real".write(to: tmp.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: tmp.appendingPathComponent("link.txt"),
                                  withDestinationURL: tmp.appendingPathComponent("a.txt"))
        try fm.createSymbolicLink(at: tmp.appendingPathComponent("linkdir"),
                                  withDestinationURL: tmp)

        let files = TransferEngine.walkFiles(in: tmp, base: tmp)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.rel, "a.txt")

        let all = TransferEngine.walkAll(in: tmp, base: tmp)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.rel, "a.txt")
    }

    /// 公开入口传入空 sources 不应崩溃（同步模式旧实现会强解包 first!）。
    func testEstimateTotalEmptySourcesDoesNotCrash() {
        let config = TransferConfig(mode: .sync, algorithm: .xxHash128, sources: [], targets: [])
        XCTAssertEqual(TransferEngine.estimateTotal(config: config), 1)
    }

    func testLargeFileStopAndResumePreservesHash() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitResumeTest_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let srcDir = tmp.appendingPathComponent("src")
        let dstDir = tmp.appendingPathComponent("dst")
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        let source = srcDir.appendingPathComponent("large.bin")
        let destination = dstDir.appendingPathComponent("large.bin")
        let data = Data(repeating: 0xA5, count: 9 * 1024 * 1024)
        try data.write(to: source)
        let expectedHash = try await FileHasher.hash(fileAt: source, algorithm: .xxHash128).value

        let control = RunControl()
        let first = try await FileCopier.copyAndHashSourceWithResume(
            source, to: destination, algorithm: .xxHash128, control: control,
            onBlock: { written in
                if written >= 2 * FileCopier.blockSize { control.stop() }
            }
        )
        XCTAssertFalse(first.completed, "中途停止应留下部分文件")
        XCTAssertEqual(first.partialBytes, Int64(2 * FileCopier.blockSize))
        XCTAssertFalse(fm.fileExists(atPath: destination.path), "未完成时不应出现正式目标文件")
        XCTAssertTrue(FileCopier.hasResumableCopy(source: source, destination: destination,
                                                  algorithm: .xxHash128))

        let second = try await FileCopier.copyAndHashSourceWithResume(
            source, to: destination, algorithm: .xxHash128
        )
        XCTAssertTrue(second.completed)
        XCTAssertTrue(second.resumed, "第二次应识别到断点")
        XCTAssertEqual(second.sourceHash, expectedHash)
        let dstHash = try await FileHasher.hash(fileAt: destination, algorithm: .xxHash128).value
        XCTAssertEqual(dstHash, expectedHash, "续传结果必须与源文件逐字节一致")
        XCTAssertFalse(FileCopier.hasResumableCopy(source: source, destination: destination,
                                                   algorithm: .xxHash128), "完成后应清理断点状态")
    }

    func testChangedSourceInvalidatesResumeState() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitResumeStale_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let source = tmp.appendingPathComponent("src.bin")
        let destination = tmp.appendingPathComponent("dst.bin")
        try Data(repeating: 1, count: 6 * 1024 * 1024).write(to: source)

        let control = RunControl()
        _ = try await FileCopier.copyAndHashSourceWithResume(
            source, to: destination, algorithm: .md5, control: control,
            onBlock: { written in
                if written >= FileCopier.blockSize { control.stop() }
            }
        )
        XCTAssertTrue(FileCopier.hasResumableCopy(source: source, destination: destination,
                                                  algorithm: .md5))

        // 源在中断后变大：旧部分数据必须作废，重新完整复制。
        try Data(repeating: 2, count: 7 * 1024 * 1024).write(to: source)
        XCTAssertFalse(FileCopier.hasResumableCopy(source: source, destination: destination,
                                                   algorithm: .md5))
        let outcome = try await FileCopier.copyAndHashSourceWithResume(
            source, to: destination, algorithm: .md5
        )
        XCTAssertTrue(outcome.completed)
        XCTAssertFalse(outcome.resumed)
        let expected = try await FileHasher.hash(fileAt: source, algorithm: .md5).value
        XCTAssertEqual(outcome.sourceHash, expected)
    }

    func testSpaceEstimateCountsCopyAndSyncBytes() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitSpaceTest_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1_000).write(to: src.appendingPathComponent("a.bin"))
        try Data(repeating: 2, count: 2_000).write(to: src.appendingPathComponent("b.bin"))
        let target = tmp.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let copy = TransferConfig(mode: .copy, algorithm: .xxHash128,
                                  sources: [src], targets: [target])
        XCTAssertEqual(TransferEngine.estimateRequiredBytes(config: copy, target: target), 3_000)

        // 同步：已有同大小文件算 0，缺文件算全量，尺寸变小算差值。
        try Data(repeating: 1, count: 1_000).write(to: target.appendingPathComponent("a.bin"))
        try Data(repeating: 2, count: 500).write(to: target.appendingPathComponent("b.bin"))
        let sync = TransferConfig(mode: .sync, algorithm: .xxHash128,
                                  sources: [src], targets: [target])
        XCTAssertEqual(TransferEngine.estimateRequiredBytes(config: sync, target: target), 1_500)

        let estimate = TransferEngine.estimateSpace(config: sync)
        XCTAssertEqual(estimate.targets.count, 1)
        XCTAssertEqual(estimate.targets.first?.requiredBytes, 1_500)
        XCTAssertGreaterThan(estimate.targets.first?.freeBytes ?? -1, 0)
    }

    func testSpaceShortfallUsesApproximationOnlyWhenKnown() {
        let short = TransferSpaceTarget(path: "/vol", requiredBytes: 2_000, freeBytes: 500)
        XCTAssertEqual(short.shortfall, 1_500)
        XCTAssertTrue(TransferSpaceEstimate(targets: [short]).hasShortfall)
        XCTAssertEqual(TransferSpaceEstimate(targets: [short]).shortfallLines.first?.contains("KiB"), true)

        let unknown = TransferSpaceTarget(path: "/vol", requiredBytes: 2_000, freeBytes: -1)
        XCTAssertEqual(unknown.shortfall, 0, "无法读取可用空间时不应误报缺口")
        XCTAssertFalse(TransferSpaceEstimate(targets: [unknown]).hasShortfall)
    }

    // MARK: - 报告布局（ASC MHL history）

    func testReportsUseASCMHLHistoryLayout() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitNameFmt_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let (src, target) = try makeTransferFixture(tmp)

        let result = await TransferEngine.execute(
            config: TransferConfig(mode: .copy, algorithm: .xxHash128, sources: [src], targets: [target]),
            onProgress: { _ in }
        )
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(result.reportURLs.count, 2)

        let historyFolder = target.appendingPathComponent("ascmhl").standardizedFileURL
        let mhl = try XCTUnwrap(result.reportURLs.first { $0.pathExtension == "mhl" })
        XCTAssertEqual(mhl.deletingLastPathComponent().standardizedFileURL, historyFolder,
                       "manifest 必须落在 ascmhl/ 里")
        XCTAssertTrue(mhl.lastPathComponent.hasPrefix("0001_"), "首代序号为 0001: \(mhl.lastPathComponent)")

        let pdf = try XCTUnwrap(result.reportURLs.first { $0.pathExtension == "pdf" })
        XCTAssertEqual(pdf.deletingLastPathComponent().standardizedFileURL, historyFolder,
                       "PDF 与 manifest 同处 ascmhl/")
        XCTAssertTrue(pdf.lastPathComponent.contains("DitKit_传输报告"))

        // 自定义扩展段已移除，MHL 只保留标准内容。
        let xml = try String(contentsOf: mhl, encoding: .utf8)
        XCTAssertFalse(xml.contains("dk:report"), "标准清单不应再有扩展段")

        // chain 存在且指向这一代。
        let chain = MHLReader.readChain(inRoot: target)
        XCTAssertEqual(chain.count, 1)
        XCTAssertEqual(chain[0].path, mhl.lastPathComponent)
    }

    func testSyncCleanupKeepsNewFormatReportFiles() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitSyncKeepReport_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let src = tmp.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "hello".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let target = tmp.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // 预置一份报告 history（源里没有），同步的多删阶段必须整体保留 ascmhl/。
        let history = target.appendingPathComponent("ascmhl")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let reportURL = history.appendingPathComponent("0001_target_2026-11-20_105208.mhl")
        try "legacy report".write(to: reportURL, atomically: true, encoding: .utf8)

        let config = TransferConfig(mode: .sync, algorithm: .xxHash128, sources: [src], targets: [target])
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(result.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportURL.path),
                      "同步多删不应删除 ascmhl/ 里的清单")
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.path),
                      "ascmhl 目录本身不能被当作多余目录删除")
    }

    // MARK: - 进度：字节 / 速度 / 用时

    /// 线程安全地收集进度快照（`onProgress` 在 MainActor，块回调可能从后台发起）。
    private final class SnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var values: [TransferProgress] = []
        func append(_ p: TransferProgress) { lock.lock(); values.append(p); lock.unlock() }
    }

    func testProgressCarriesBytesSpeedAndElapsed() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitProgress_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let src = tmp.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        // 一个 5 MiB 文件，越过 4 MiB 阈值，确保走块回调路径。
        let big = src.appendingPathComponent("big.bin")
        try Data(repeating: 7, count: 5 * 1024 * 1024).write(to: big)
        let target = tmp.appendingPathComponent("target")

        let box = SnapshotBox()
        let result = await TransferEngine.execute(
            config: TransferConfig(mode: .copy, algorithm: .xxHash128, sources: [src], targets: [target]),
            onProgress: { p in box.append(p) }
        )
        XCTAssertNil(result.errorMessage)
        XCTAssertFalse(box.values.isEmpty, "应至少产生一次进度快照")

        let last = box.values.last!
        XCTAssertEqual(last.bytesTotal, 5 * 1024 * 1024, "字节总量应为源文件大小")
        XCTAssertEqual(last.bytesDone, 5 * 1024 * 1024, "完成后已传字节应等于总量")
        XCTAssertGreaterThan(last.elapsedSeconds, 0, "用时应大于 0")
        // 块回调路径会产生瞬时速率（机械/SSD 均 >0；若调度极快未采样到则允许为 0）。
        XCTAssertTrue(box.values.contains { $0.speedBytesPerSec > 0 },
                      "大文件复制应至少采样到一次正速率")
    }

    func testProgressBytesTotalMultipliedByTargets() {
        let cfg = TransferConfig(mode: .copy, algorithm: .xxHash128,
                                 sources: [], targets: [URL(fileURLWithPath: "/a"),
                                                        URL(fileURLWithPath: "/b")])
        XCTAssertEqual(TransferEngine.estimateBytesTotal(config: cfg), 0)
    }

    // MARK: - 报告存放位置

    private func makeTransferFixture(_ tmp: URL) throws -> (source: URL, target: URL) {
        let src = tmp.appendingPathComponent("src")
        let target = tmp.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "payload".write(to: src.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        return (src, target)
    }

    func testReportPlacementNoneWritesNoReportFiles() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitPlaceNone_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let (src, target) = try makeTransferFixture(tmp)

        let placement = ReportPlacement(writeAlongside: false, customDirectory: "")
        let config = TransferConfig(mode: .copy, algorithm: .xxHash128,
                                    sources: [src], targets: [target], reportPlacement: placement)
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(result.copied, 1, "传输本身不受报告开关影响")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("a.txt").path))
        XCTAssertTrue(result.reportURLs.isEmpty, "都不选时不应写任何报告")
        XCTAssertTrue(result.reportErrors.isEmpty)
        let mhls = (try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "mhl" } ?? []
        XCTAssertTrue(mhls.isEmpty, "目标目录不应残留报告")
    }

    func testReportPlacementCustomOnlyWritesToCustomDir() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitPlaceCustom_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let (src, target) = try makeTransferFixture(tmp)
        let custom = tmp.appendingPathComponent("reports")

        let placement = ReportPlacement(writeAlongside: false, customDirectory: custom.path)
        let config = TransferConfig(mode: .copy, algorithm: .xxHash128,
                                    sources: [src], targets: [target], reportPlacement: placement)
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(result.reportURLs.count, 2, "只写自定义目录：一组 MHL+PDF")
        let customPrefix = custom.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        for url in result.reportURLs {
            // 自定义目录下按来源建子目录，报告放在其 ascmhl/ 里。
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "ascmhl")
            XCTAssertTrue(url.resolvingSymlinksInPath().path.hasPrefix(customPrefix),
                          "报告应落在自定义目录内: \(url.path)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        let targetReports = (try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "mhl" || $0.pathExtension == "pdf" } ?? []
        XCTAssertTrue(targetReports.isEmpty, "只选自定义时目标目录不应有报告")
    }

    func testReportPlacementBothWritesToBothDirsWithDistinctNames() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitPlaceBoth_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let (src, target) = try makeTransferFixture(tmp)
        let custom = tmp.appendingPathComponent("reports")

        let placement = ReportPlacement(writeAlongside: true, customDirectory: custom.path)
        let config = TransferConfig(mode: .copy, algorithm: .xxHash128,
                                    sources: [src], targets: [target], reportPlacement: placement)
        let result = await TransferEngine.execute(config: config, onProgress: { _ in })
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(result.reportURLs.count, 4, "两者都选：目标根一组 + 自定义目录一组")
        let targetPrefix = target.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let customPrefix = custom.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        func isUnder(_ url: URL, _ prefix: String) -> Bool {
            url.resolvingSymlinksInPath().path.hasPrefix(prefix)
        }
        let inTarget = result.reportURLs.filter { isUnder($0, targetPrefix) }
        let inCustom = result.reportURLs.filter { isUnder($0, customPrefix) }
        XCTAssertEqual(inTarget.count, 2)
        XCTAssertEqual(inCustom.count, 2)
        let targetMHL = try XCTUnwrap(inTarget.first { $0.pathExtension == "mhl" })
        let customMHL = try XCTUnwrap(inCustom.first { $0.pathExtension == "mhl" })
        // 自定义目录下按来源标识建子目录，两处的 history 互不干扰。
        XCTAssertEqual(targetMHL.deletingLastPathComponent().lastPathComponent, "ascmhl")
        XCTAssertEqual(customMHL.deletingLastPathComponent().lastPathComponent, "ascmhl")
        XCTAssertNotEqual(customMHL.deletingLastPathComponent().deletingLastPathComponent(),
                          targetMHL.deletingLastPathComponent().deletingLastPathComponent())
    }

    // MARK: - 工具

    private func makeFile(bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitHashTest_\(UUID().uuidString).bin")
        if bytes.isEmpty {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        } else {
            try Data(bytes).write(to: url)
        }
        return url
    }
}

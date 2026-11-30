import XCTest
import Foundation
@testable import DitKitCore

final class MHLReportTests: XCTestCase {

    // MARK: - MHLReport 基础（ASC MHL v2.0 XML 结构）

    func testMHLReportXMLStructure() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitMHLTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let entries: [MHLReport.Entry] = [
            .init(path: "dirA/x.txt", size: 123, lastModificationDate: Date(timeIntervalSince1970: 0),
                  algorithm: "xxh128", hashValue: "0717191e67688313de5f15ab6daf7941"),
            .init(path: "new name & <file>.jpg", size: 456, lastModificationDate: nil,
                  algorithm: "md5", hashValue: "d41d8cd98f00b204e9800998ecf8427e",
                  previousPath: "old name.jpg"),
        ]
        let url = try MHLReport.write(
            entries: entries, process: "transfer", root: tmp,
            startedAt: Date(), finishedAt: Date()
        )
        // 报告落在 <root>/ascmhl/，文件名以四位代际序号开头。
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "ascmhl")
        XCTAssertEqual(url.pathExtension, "mhl")
        XCTAssertTrue(url.lastPathComponent.hasPrefix("0001_"),
                      "代际序号应为 0001: \(url.lastPathComponent)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let xml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(xml.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"))
        XCTAssertTrue(xml.contains("<hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\">"))
        XCTAssertTrue(xml.contains("<creatorinfo>"))
        XCTAssertTrue(xml.contains("<tool version=\"0.4.1\">DitKit</tool>"))
        XCTAssertTrue(xml.contains("<process>transfer</process>"))
        XCTAssertTrue(xml.contains("<path size=\"123\""))
        XCTAssertTrue(xml.contains("<hash>"))
        XCTAssertTrue(xml.contains("<xxh128 action=\"original\">0717191e67688313de5f15ab6daf7941</xxh128>"))
        XCTAssertTrue(xml.contains("<md5 action=\"original\">d41d8cd98f00b204e9800998ecf8427e</md5>"))
        XCTAssertTrue(xml.contains("<previousPath>old name.jpg</previousPath>"))
        // XML 转义
        XCTAssertTrue(xml.contains("new name &amp; &lt;file&gt;.jpg"))
        // lastmodificationdate 属性为 ISO8601 dateTime
        XCTAssertTrue(xml.contains("lastmodificationdate=\"1970-01-01T"))
        XCTAssertTrue(xml.contains("</hashlist>"))
    }

    // MARK: - 标准内容（不再塞自定义扩展段）

    /// 新版清单只保留 ASC 标准内容：全部条目都在 `<hashes>` 里并带 action 语义，
    /// 不再有 `dk:report` 扩展段——完整明细交给同目录的 PDF。
    func testMHLReportStaysStandardWithoutExtensionSegment() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitMHLDetailTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let url = try MHLReport.write(
            entries: [
                .init(path: "a.txt", size: 3, algorithm: "xxh128", hashValue: "aa"),
                .init(path: "b.txt", size: 4, algorithm: "xxh128", hashValue: "bb",
                      action: "verified"),
            ],
            process: "transfer", root: tmp,
            startedAt: Date(), finishedAt: Date()
        )
        let xml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(xml.contains("dk:report"), "标准 MHL 不应包含自定义扩展段")
        XCTAssertFalse(xml.contains("urn:ditkit"), "不应出现自定义命名空间")
        XCTAssertTrue(xml.contains("<xxh128 action=\"original\">"))
        XCTAssertTrue(xml.contains("<xxh128 action=\"verified\">"))
        XCTAssertTrue(xml.hasSuffix("</hashlist>\n"))

        // 读回：条目齐全，解析结果里没有明细段。
        let document = try MHLReader.read(url)
        XCTAssertEqual(document.entries.count, 2)
        XCTAssertNil(document.detail, "新版清单没有明细段")
    }

    // MARK: - chain 与代际累积

    /// 每次写都新增一代：manifest 编号递增、旧的永不删除、chain 逐条记录且 C4 非空。
    func testHistoryAccumulatesGenerationsAndChain() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("DitKitHistory_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let first = try MHLReport.write(
            entries: [.init(path: "a.txt", algorithm: "xxh128", hashValue: "aa")],
            process: "transfer", root: root, startedAt: Date(), finishedAt: Date()
        )
        let second = try MHLReport.write(
            entries: [.init(path: "a.txt", algorithm: "xxh128", hashValue: "aa")],
            process: "transfer", root: root, startedAt: Date(), finishedAt: Date()
        )

        XCTAssertTrue(first.lastPathComponent.hasPrefix("0001_"))
        XCTAssertTrue(second.lastPathComponent.hasPrefix("0002_"))
        XCTAssertTrue(fm.fileExists(atPath: first.path), "旧代 manifest 绝不能被删除")

        let chain = MHLReader.readChain(inRoot: root)
        XCTAssertEqual(chain.count, 2, "chain 应记录两代")
        XCTAssertEqual(chain.map(\.sequence), [1, 2], "sequencenr 必须从 1 连续递增")
        XCTAssertEqual(chain[1].path, second.lastPathComponent)
        XCTAssertEqual(chain[0].c4.count, 90, "官方 C4ID 固定 90 字符")
        XCTAssertTrue(chain[0].c4.hasPrefix("c4"), "官方 C4ID 以 c4 开头")

        // chain 文件本身落在 ascmhl/ 下且根元素正确。
        let chainURL = MHLHistory.folder(inRoot: root).appendingPathComponent("ascmhl_chain.xml")
        let chainXML = try String(contentsOf: chainURL, encoding: .utf8)
        XCTAssertTrue(chainXML.contains("urn:ASC:MHL:DIRECTORY:v2.0"))
        XCTAssertTrue(chainXML.contains("sequencenr=\"1\""))

        // 最新一代可被读回，且 root 解析为 ascmhl 的父目录。
        let latest = try MHLReader.readLatest(inRoot: root)
        XCTAssertEqual(latest.url.resolvingSymlinksInPath(), second.resolvingSymlinksInPath())
        XCTAssertEqual(latest.root.resolvingSymlinksInPath().path,
                       root.resolvingSymlinksInPath().path)
    }

    /// 官方 C4ID：SHA-512 → Base58 → 90 字符 c4 前缀。
    /// 期望值由官方参考实现 ascmitc/mhl 的 C4.string_digest() 独立算出。
    func testC4IsOfficialC4ID() {
        let c4 = MHLHistory.c4(of: Data("hello".utf8))
        XCTAssertEqual(c4, "c447Fm3BJZQ62765jMZJH4m28hrDM7Szbj9CUmj4F4gnvyDYXYz4WfnK2nYRhFvRgYEectEXYBYWLDpLo6XGNAfKdt")
        XCTAssertEqual(MHLHistory.c4(of: Data()),
                       "c459dsjfscH38cYeXXYogktxf4Cd9ibshE3BHUo6a58hBXmRQdZrAkZzsWcbWtDg5oQstpDuni4Hirj75GEmTc1sFT")
        XCTAssertEqual(c4.count, 90)
        XCTAssertTrue(c4.hasPrefix("c4"))
        XCTAssertEqual(c4, MHLHistory.c4(of: Data("hello".utf8)), "同内容必须得到同一 C4")
        XCTAssertNotEqual(c4, MHLHistory.c4(of: Data("hello2".utf8)))
    }

    /// 官方算法复算：sub/a.txt="a"、b.txt="b"，期望值由 ascmitc/mhl 的
    /// DirectoryHashContext 规则用独立 Python 算出（见 test 注释），逐位锁定。
    func testDirectoryHashMatchesOfficialAlgorithm() {
        let result = MHLDirectoryHash.compute(
            entries: [
                (path: "sub/a.txt", hashValue: "0cc175b9c0f1b6a831c399e269772661"),
                (path: "b.txt", hashValue: "92eb5ffee6ae2fec3ad71c777531578f"),
            ],
            algorithm: "md5"
        )
        let root = try? XCTUnwrap(result.root)
        XCTAssertEqual(root?.content, "13b501bbb281dd3071ae94c67b35bc96")
        XCTAssertEqual(root?.structure, "492788ca66e618f7b280ac2b463d3f12")
        XCTAssertEqual(result.directories.map(\.path), ["sub"])
        XCTAssertEqual(result.directories.first?.digest.content, "b6ff9a06b7e20bcb2858c5b8ff744aea")
        XCTAssertEqual(result.directories.first?.digest.structure, "048f683510b398eb061b109744a5dcc2")

        // 条目顺序变化不应影响结果（hash-of-hash-list 内部字典序排序）。
        let shuffled = MHLDirectoryHash.compute(
            entries: [
                (path: "b.txt", hashValue: "92eb5ffee6ae2fec3ad71c777531578f"),
                (path: "sub/a.txt", hashValue: "0cc175b9c0f1b6a831c399e269772661"),
            ],
            algorithm: "md5"
        )
        XCTAssertEqual(result.root?.content, shuffled.root?.content)
        XCTAssertEqual(result.root?.structure, shuffled.root?.structure)
    }

    /// 官方 C4 目录哈希写入：content/structure 元素在 roothash 与 directoryhash 中都存在。
    func testManifestContainsRootAndDirectoryHashes() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitDirHashTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let url = try MHLReport.write(
            entries: [
                .init(path: "sub/a.txt", size: 1, algorithm: "md5",
                      hashValue: "0cc175b9c0f1b6a831c399e269772661"),
            ],
            process: "transfer", root: tmp, startedAt: Date(), finishedAt: Date()
        )
        let xml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(xml.contains("<roothash>"))
        XCTAssertTrue(xml.contains("<directoryhash>"))
        XCTAssertTrue(xml.contains("<path>sub</path>"))
        // XSD 要求的顺序：process → roothash，hashes 里 hash → directoryhash。
        XCTAssertLessThan(xml.range(of: "<roothash>")!.lowerBound,
                          xml.range(of: "<hashes>")!.lowerBound)
        XCTAssertLessThan(xml.range(of: "<hash>")!.lowerBound,
                          xml.range(of: "<directoryhash>")!.lowerBound)
    }

    /// manifest 文件名必须使用 UTC 并在秒后带 Z。
    func testManifestNameUsesUTCSuffix() {
        let date = Date(timeIntervalSince1970: 0) // 1970-01-01T00:00:00Z
        let name = MHLHistory.manifestName(sequence: 1, rootName: "CARD", at: date)
        XCTAssertTrue(name.hasSuffix("_1970-01-01_000000Z.mhl"), "命名必须是 UTC+Z: \(name)")
    }

    // MARK: - RenameMHL（in-place 流程，previousPath 记录原文件名）

    func testRenameMHLPerDirectoryAndSkipAllUnchanged() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitRenameMHLTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let dirA = tmp.appendingPathComponent("dirA")
        let dirB = tmp.appendingPathComponent("dirB")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        // dirA：一个已重命名（新文件真实存在）、一个无需改动（新文件真实存在）、一个失败（文件不存在）。
        try Data([0x61]).write(to: dirA.appendingPathComponent("20261110_120000_123.jpg"))
        try Data([0x62]).write(to: dirA.appendingPathComponent("20261110_120000_123-1.jpg"))
        // dirB：全部无需改动。
        try Data([0x63]).write(to: dirB.appendingPathComponent("c.jpg"))

        func item(_ dir: URL, original: String, proposed: String, state: RenameItemState) -> RenameItem {
            var it = RenameItem(
                url: dir.appendingPathComponent(original),
                capture: nil,
                captureDateText: "20261110_120000 · 文件时间",
                millisecond: "123",
                millisecondSource: .exif,
                proposedName: proposed
            )
            it.state = state
            return it
        }

        let items = [
            item(dirA, original: "old1.jpg", proposed: "20261110_120000_123.jpg", state: .renamed),
            item(dirA, original: "old2.jpg", proposed: "20261110_120000_123-1.jpg", state: .unchanged),
            item(dirA, original: "old3.jpg", proposed: "old3.jpg", state: .failed("目标文件已存在")),
            item(dirB, original: "c.jpg", proposed: "c.jpg", state: .unchanged),
        ]

        let urls = try await RenameMHL.write(items: items, startedAt: Date(), finishedAt: Date())
        // dirA 有重命名 → 写一组（manifest + PDF，都在 dirA/ascmhl）；dirB 全部无需改动 → 不写。
        XCTAssertEqual(urls.count, 2)
        let mhlURL = urls.first { $0.pathExtension == "mhl" }
        let pdfURL = urls.first { $0.pathExtension == "pdf" }
        XCTAssertNotNil(mhlURL)
        XCTAssertNotNil(pdfURL)
        let historyFolder = dirA.appendingPathComponent("ascmhl").standardizedFileURL.path
        XCTAssertEqual(mhlURL!.deletingLastPathComponent().standardizedFileURL.path, historyFolder)
        XCTAssertEqual(pdfURL!.deletingLastPathComponent().standardizedFileURL.path, historyFolder)

        let xml = try String(contentsOf: mhlURL!, encoding: .utf8)
        XCTAssertTrue(xml.contains("<process>in-place</process>"))
        XCTAssertTrue(xml.contains("<xxh128>"))
        XCTAssertTrue(xml.contains("<previousPath>old1.jpg</previousPath>"))
        // 失败项（old3）没有有效目标文件，不进 <hashes>；它的明细只在同目录 PDF 里。
        let hashesBlock = xml.components(separatedBy: "</hashes>").first ?? ""
        XCTAssertFalse(hashesBlock.contains("old3"))
        XCTAssertFalse(xml.contains("old3.jpg"), "失败的旧文件名不应出现在标准清单里")
        // 哈希值为 32 位十六进制（XXH128：128 bit = 16 字节 = 32 hex，大端）。
        if let start = xml.range(of: "<xxh128>")?.upperBound,
           let end = xml.range(of: "</xxh128>")?.lowerBound {
            let hash = String(xml[start..<end])
            XCTAssertEqual(hash.count, 32)
            XCTAssertTrue(hash.allSatisfy { $0.isHexDigit })
        } else {
            XCTFail("缺少 xxh128 元素")
        }

        // PDF：合法文件头，且包含失败项明细。
        let pdfData = try Data(contentsOf: pdfURL!)
        XCTAssertEqual(String(data: pdfData.prefix(5), encoding: .ascii), "%PDF-")
        XCTAssertGreaterThan(pdfData.count, 500)
    }

    // MARK: - 停止后的重命名部分报告

    func testStoppedRenameReportOnlyContainsCompleted() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("DitKitStoppedRenameReport_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("dir")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([0x61]).write(to: dir.appendingPathComponent("20261110_120000_123.jpg"))

        func item(_ original: String, _ proposed: String, _ state: RenameItemState) -> RenameItem {
            var it = RenameItem(
                url: dir.appendingPathComponent(original),
                capture: nil,
                captureDateText: "20261110_120000 · 文件时间",
                millisecond: "123",
                millisecondSource: .exif,
                proposedName: proposed
            )
            it.state = state
            return it
        }
        let items = [
            item("old1.jpg", "20261110_120000_123.jpg", .renamed),
            item("old2.jpg", "20261110_120000_999.jpg", .pending),
        ]
        let urls = try await RenameMHL.write(
            items: items, startedAt: Date(), finishedAt: Date(),
            onlyCompleted: true, statusNote: "已停止（部分报告）", allowEmpty: true
        )
        XCTAssertEqual(urls.count, 2)
        let mhl = try XCTUnwrap(urls.first { $0.pathExtension == "mhl" })
        let xml = try String(contentsOf: mhl, encoding: .utf8)
        XCTAssertEqual(xml.components(separatedBy: "<hash>").count - 1, 1, "清单只含已完成项")
        XCTAssertTrue(xml.contains("20261110_120000_123.jpg"))
        XCTAssertFalse(xml.contains("20261110_120000_999.jpg"), "未处理项不应进清单")
        XCTAssertTrue(xml.contains("<previousPath>old1.jpg</previousPath>"))
        let pdf = try XCTUnwrap(urls.first { $0.pathExtension == "pdf" })
        XCTAssertEqual(String(data: try Data(contentsOf: pdf).prefix(5), encoding: .ascii), "%PDF-")
    }

    // MARK: - PDFReport（纯生成器）

    func testPDFReportGeneratorProducesValidPDF() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("DitKitPDFTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let url = tmp.appendingPathComponent("DitKit_测试报告.pdf")
        try PDFReport.write(
            title: "DitKit 测试报告",
            meta: ["模式：复制", "校验算法：xxHash128", "目标目录：\(tmp.path)"],
            summary: ["复制 2 · 更新 0 · 跳过 1 · 删除 0 · 失败 0 · 校验通过 2"],
            columns: [
                .init(name: "操作", width: 48),
                .init(name: "相对路径", width: 0),
                .init(name: "哈希", width: 138, monospace: true),
            ],
            rows: [
                .init(["复制", "dirA/x.txt", "0717191e67688313de5f15ab6daf7941"], color: .good),
                .init(["跳过", "很长很长的相对路径目录名/很长很长的子目录名/另一个子目录名/文件名.jpg", "—"], color: .muted),
                .init(["复制", "失败文件路径<特殊>&字符.txt", "d41d8cd98f00b204e9800998ecf8427e"], color: .bad),
            ],
            to: url
        )
        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(data: data.prefix(5), encoding: .ascii), "%PDF-")
        XCTAssertTrue(data.count > 500)
    }
}

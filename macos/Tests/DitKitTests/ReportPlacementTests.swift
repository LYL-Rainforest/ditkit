import XCTest
import Foundation
@testable import DitKitCore

final class ReportPlacementTests: XCTestCase {

    func testDefaultWritesAlongsideOnly() {
        let p = ReportPlacement.default
        XCTAssertTrue(p.writeAlongside)
        XCTAssertNil(p.customURL)
        XCTAssertTrue(p.producesReports)
        let roots = p.roots(natural: URL(fileURLWithPath: "/tmp/target"))
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots[0].path, "/tmp/target")
    }

    func testNothingSelectedProducesNoReports() {
        let p = ReportPlacement(writeAlongside: false, customDirectory: "")
        XCTAssertFalse(p.producesReports)
        XCTAssertNil(p.customURL)
        XCTAssertTrue(p.roots(natural: URL(fileURLWithPath: "/tmp/target")).isEmpty)
    }

    func testWhitespaceCustomPathCountsAsNotSelected() {
        let p = ReportPlacement(writeAlongside: false, customDirectory: "   \n  ")
        XCTAssertNil(p.customURL)
        XCTAssertFalse(p.producesReports)
    }

    func testBothSelectedProducesTwoRoots() {
        let p = ReportPlacement(writeAlongside: true, customDirectory: "/tmp/reports")
        let roots = p.roots(natural: URL(fileURLWithPath: "/tmp/target"))
        XCTAssertEqual(roots.count, 2)
        XCTAssertEqual(roots[0].path, "/tmp/target")
        // 自定义目录下按来源标识建子目录：ASC MHL 的 ascmhl 目录名固定，不能平铺到一起。
        XCTAssertEqual(roots[1].deletingLastPathComponent().path, "/tmp/reports")
        XCTAssertTrue(roots[1].lastPathComponent.hasPrefix("target_"))
    }

    func testCustomOnly() {
        let p = ReportPlacement(writeAlongside: false, customDirectory: "/tmp/reports")
        let roots = p.roots(natural: URL(fileURLWithPath: "/tmp/target"))
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots[0].deletingLastPathComponent().path, "/tmp/reports")
    }

    func testTildeExpansion() {
        let p = ReportPlacement(writeAlongside: false, customDirectory: "~/reports")
        let url = p.customURL
        XCTAssertNotNil(url)
        XCTAssertFalse(url!.path.contains("~"))
        XCTAssertTrue(url!.path.hasSuffix("/reports"))
    }

    func testCustomToggleIsIndependentOfPath() {
        // 勾选但路径为空：不生效（UI 勾选时会自动填默认路径，这里验证底层防御）。
        let checkedEmpty = ReportPlacement(writeAlongside: false, customDirectory: "", useCustomDirectory: true)
        XCTAssertTrue(checkedEmpty.useCustomDirectory)
        XCTAssertNil(checkedEmpty.customURL)
        XCTAssertFalse(checkedEmpty.producesReports)

        // 有路径但未勾选：不生效。
        let uncheckedPath = ReportPlacement(writeAlongside: false, customDirectory: "/tmp/reports",
                                            useCustomDirectory: false)
        XCTAssertFalse(uncheckedPath.useCustomDirectory)
        XCTAssertNil(uncheckedPath.customURL)
        XCTAssertFalse(uncheckedPath.producesReports)

        // 勾选 + 有路径：生效。
        let both = ReportPlacement(writeAlongside: false, customDirectory: "/tmp/reports",
                                   useCustomDirectory: true)
        XCTAssertNotNil(both.customURL)
        XCTAssertTrue(both.producesReports)
    }

    func testLegacyConstructorInfersToggleFromPath() {
        // 旧调用只传路径：非空路径应自动视为勾选，保证既有测试与调用兼容。
        let legacy = ReportPlacement(writeAlongside: false, customDirectory: "/tmp/reports")
        XCTAssertTrue(legacy.useCustomDirectory)
        XCTAssertNotNil(legacy.customURL)

        let empty = ReportPlacement(writeAlongside: true, customDirectory: "")
        XCTAssertFalse(empty.useCustomDirectory)
    }

    func testSourceTokenStableAndDistinct() {
        let a = URL(fileURLWithPath: "/tmp/photo")
        let b = URL(fileURLWithPath: "/tmp/photo")
        XCTAssertEqual(ReportPlacement.sourceToken(for: a), ReportPlacement.sourceToken(for: b),
                       "同一路径跨构造必须得到相同标识")

        let other = URL(fileURLWithPath: "/other/photo")
        XCTAssertNotEqual(ReportPlacement.sourceToken(for: a), ReportPlacement.sourceToken(for: other),
                          "同名不同路径不能得到相同标识")
    }

    func testSourceTokenIsFilenameSafe() {
        let url = URL(fileURLWithPath: "/tmp/我的 照片/2026:11")
        let token = ReportPlacement.sourceToken(for: url)
        XCTAssertFalse(token.contains("/"))
        XCTAssertFalse(token.contains(":"))
        XCTAssertFalse(token.contains(" "))
        XCTAssertTrue(token.contains("2026_11"))
    }

    func testDistinctSourcesGetDistinctCustomRoots() {
        let p = ReportPlacement(writeAlongside: false, customDirectory: "/tmp/reports")
        let one = p.roots(natural: URL(fileURLWithPath: "/vol/a/target"))
        let two = p.roots(natural: URL(fileURLWithPath: "/vol/b/target"))
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(two.count, 1)
        XCTAssertNotEqual(one[0].lastPathComponent, two[0].lastPathComponent,
                          "同一自定义目录下，不同来源必须落到不同子目录，避免 history 互相污染")
    }
}

import XCTest
import Foundation
@testable import DitKitCore

final class TransferRateTests: XCTestCase {

    /// 固定时基：从基准时刻起按秒推进，避免真实时间抖动。
    private func at(_ base: Date, _ seconds: Double) -> Date {
        base.addingTimeInterval(seconds)
    }

    func testRateIsZeroUntilTwoSamples() {
        let base = Date()
        var sampler = RateSampler(window: 5)
        XCTAssertEqual(sampler.add(0, at: base), 0)
        XCTAssertEqual(sampler.add(4 * 1024 * 1024, at: at(base, 1)), 4 * 1024 * 1024, accuracy: 1)
    }

    func testRateUsesWindowDeltaNotTotalAverage() {
        let base = Date()
        var sampler = RateSampler(window: 2)
        // 第 0 秒 0 字节，第 1 秒 100 MiB（初期快），第 2、3 秒各 +10 MiB（后期慢）。
        _ = sampler.add(0, at: base)
        _ = sampler.add(100 * 1024 * 1024, at: at(base, 1))
        _ = sampler.add(110 * 1024 * 1024, at: at(base, 2))
        let rate = sampler.add(120 * 1024 * 1024, at: at(base, 3))
        // 窗口 2 秒，只取 2s→3s 的 10 MiB/秒，而非全程 40 MiB/秒。
        XCTAssertEqual(rate, 10 * 1024 * 1024, accuracy: 1024)
    }

    func testRateDropsToZeroOnStall() {
        let base = Date()
        var sampler = RateSampler(window: 5)
        _ = sampler.add(0, at: base)
        _ = sampler.add(50 * 1024 * 1024, at: at(base, 1))
        // 停顿 10 秒（超过 stall 阈值）后再采样：窗口重建，速率归零。
        XCTAssertEqual(sampler.add(60 * 1024 * 1024, at: at(base, 11)), 0)
    }

    func testRateZeroOnByteRegression() {
        let base = Date()
        var sampler = RateSampler(window: 5)
        _ = sampler.add(100, at: base)
        XCTAssertEqual(sampler.add(50, at: at(base, 1)), 0)
    }

    func testDurationFormat() {
        XCTAssertEqual(TransferTimeFormat.duration(nil), "—")
        XCTAssertEqual(TransferTimeFormat.duration(-1), "—")
        XCTAssertEqual(TransferTimeFormat.duration(0), "00:00")
        XCTAssertEqual(TransferTimeFormat.duration(5.6), "00:06")
        XCTAssertEqual(TransferTimeFormat.duration(65), "01:05")
        XCTAssertEqual(TransferTimeFormat.duration(3661), "1:01:01")
    }

    func testProgressDefaultsCarryNoRateOrTime() {
        let p = TransferProgress()
        XCTAssertEqual(p.bytesDone, 0)
        XCTAssertEqual(p.bytesTotal, 0)
        XCTAssertEqual(p.elapsedSeconds, 0)
        XCTAssertEqual(p.speedBytesPerSec, 0)
        XCTAssertNil(p.remainingSeconds)
    }
}

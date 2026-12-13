// SPDX-License-Identifier: MPL-2.0

import XCTest
@testable import OXRSysStreaming

final class DisplayRefreshEstimatorTests: XCTestCase {
    private func feed(_ estimator: inout DisplayRefreshEstimator, from start: Int64,
                      interval: Int64, count: Int, missEvery: Int = 0) -> (end: Int64, reports: [Int64]) {
        var time = start
        var reports: [Int64] = []
        for index in 0..<count {
            time += (missEvery > 0 && index % missEvery == 0) ? interval * 2 : interval
            if let reported = estimator.update(presentationNs: time) {
                reports.append(reported)
            }
        }
        return (time, reports)
    }

    func testReportsTheRefreshIntervalDespiteMissedFrames() {
        var estimator = DisplayRefreshEstimator()
        let result = feed(&estimator, from: 1_000_000_000, interval: 11_111_111, count: 40, missEvery: 5)
        XCTAssertEqual(result.reports, [11_111_111])
    }

    func testFollowsARefreshRateChangeAndIgnoresJitter() {
        var estimator = DisplayRefreshEstimator()
        var result = feed(&estimator, from: 1_000_000_000, interval: 11_111_111, count: 40)
        XCTAssertEqual(result.reports, [11_111_111])

        // A 1% change is jitter, not a new rate.
        result = feed(&estimator, from: result.end, interval: 11_000_000, count: 40)
        XCTAssertTrue(result.reports.isEmpty)

        // 120 Hz is reported as soon as it shortens the window minimum.
        result = feed(&estimator, from: result.end, interval: 8_333_333, count: 1)
        XCTAssertEqual(result.reports, [8_333_333])

        // Back to 90 Hz once every interval in the window is the longer one.
        result = feed(&estimator, from: result.end, interval: 11_111_111, count: 40)
        XCTAssertEqual(result.reports, [11_111_111])
    }

    func testIgnoresPausesAndClockGlitches() {
        var estimator = DisplayRefreshEstimator()
        XCTAssertNil(estimator.update(presentationNs: 1_000_000_000))
        XCTAssertNil(estimator.update(presentationNs: 3_000_000_000))
        XCTAssertNil(estimator.update(presentationNs: 3_000_000_001))
        XCTAssertEqual(estimator.intervalNs, 0)
    }
}

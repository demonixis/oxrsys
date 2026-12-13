// SPDX-License-Identifier: MPL-2.0

import simd
import XCTest
@testable import OXRSysStreaming

final class StaleFramePolicyTests: XCTestCase {
    private let ms: Int64 = 1_000_000

    func testFreshFrameUsesFullWarpAtFullBrightness() {
        var policy = StaleFramePolicy()
        let decision = policy.decide(frameAgeNs: 20 * ms, hasFullPose: true, hasExactPose: true)
        XCTAssertEqual(decision, .init(warp: .full, brightness: 1, showsStallIndicator: false))
        XCTAssertEqual(policy.decide(frameAgeNs: 20 * ms, hasFullPose: false, hasExactPose: false).warp, .none)
    }

    func testStaleFrameStaysWorldLockedWithRotationOnly() {
        var policy = StaleFramePolicy()
        let decision = policy.decide(frameAgeNs: 76 * ms, hasFullPose: false, hasExactPose: true)
        XCTAssertEqual(decision.warp, .rotationOnly)
        XCTAssertTrue(policy.isStale)

        // Without its own render pose a stale frame is not warped at all: no fallback pose.
        var unknown = StaleFramePolicy()
        XCTAssertEqual(unknown.decide(frameAgeNs: 500 * ms, hasFullPose: false, hasExactPose: false).warp, .none)
    }

    func testHysteresisPreventsFlappingAroundTheThreshold() {
        var policy = StaleFramePolicy()
        // Frames shown on either side of 75 ms: once stale, a 60-74 ms frame stays rotation-only
        // instead of switching to the full warp on alternate refreshes.
        XCTAssertEqual(policy.decide(frameAgeNs: 74 * ms, hasFullPose: true, hasExactPose: true).warp, .full)
        XCTAssertEqual(policy.decide(frameAgeNs: 80 * ms, hasFullPose: false, hasExactPose: true).warp, .rotationOnly)
        for age in [62, 74, 70, 78, 65] {
            XCTAssertEqual(policy.decide(frameAgeNs: Int64(age) * ms, hasFullPose: age <= 75, hasExactPose: true).warp,
                           .rotationOnly, "age \(age) ms")
        }
        // A clearly fresh frame returns to the full warp.
        XCTAssertEqual(policy.decide(frameAgeNs: 30 * ms, hasFullPose: true, hasExactPose: true).warp, .full)
        XCTAssertFalse(policy.isStale)
    }

    func testStaleFrameFadesToDimAndShowsTheIndicator() {
        var policy = StaleFramePolicy()
        let start = policy.decide(frameAgeNs: StaleFramePolicy.fadeStartNs, hasFullPose: false, hasExactPose: true)
        XCTAssertEqual(start.brightness, 1)
        XCTAssertFalse(start.showsStallIndicator)

        let halfway = policy.decide(frameAgeNs: StaleFramePolicy.fadeStartNs + StaleFramePolicy.fadeDurationNs / 2,
                                    hasFullPose: false, hasExactPose: true)
        XCTAssertEqual(halfway.brightness, (1 + StaleFramePolicy.dimBrightness) / 2, accuracy: 0.001)
        XCTAssertTrue(halfway.showsStallIndicator)

        let long = policy.decide(frameAgeNs: 5_000 * ms, hasFullPose: false, hasExactPose: true)
        XCTAssertEqual(long.brightness, StaleFramePolicy.dimBrightness, accuracy: 0.0001)
        XCTAssertEqual(long.warp, .rotationOnly)
        XCTAssertTrue(long.showsStallIndicator)
    }

    func testNoFrameYetIsPassthrough() {
        var policy = StaleFramePolicy()
        _ = policy.decide(frameAgeNs: 900 * ms, hasFullPose: false, hasExactPose: true)
        XCTAssertEqual(policy.decide(frameAgeNs: nil, hasFullPose: false, hasExactPose: false),
                       .init(warp: .none, brightness: 1, showsStallIndicator: false))
        XCTAssertFalse(policy.isStale)
    }

    func testExactPoseIgnoresAgeAndRecoveryButNeverFallsBack() {
        let reprojector = RenderPoseReprojector()
        let pose = RenderPose(position: .zero, orientation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
        reprojector.reset(enabled: true)
        reprojector.note(presentationTimeNs: 100 * ms, pose: pose)

        XCTAssertNil(reprojector.pose(forPresentationTimeNs: 100 * ms, decodeTimeNs: 100 * ms,
                                      nowNs: 400 * ms, isRecovering: true))
        XCTAssertNotNil(reprojector.exactPose(forPresentationTimeNs: 100 * ms))
        XCTAssertNil(reprojector.exactPose(forPresentationTimeNs: 110 * ms))

        reprojector.reset(enabled: false)
        reprojector.note(presentationTimeNs: 100 * ms, pose: pose)
        XCTAssertNil(reprojector.exactPose(forPresentationTimeNs: 100 * ms))
    }
}

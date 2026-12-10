// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Decides how to present the decoded frame on screen as it ages, for example through a burst of
/// Wi-Fi loss that leaves the last frame on screen for seconds.
///
/// A fresh frame gets the full reprojection (rotation and planar translation). Once the frame is
/// stale it is never shown head-locked if its render pose is known: it stays world-locked through
/// a rotation-only warp, with no translation warp, because translation against an assumed depth
/// plane degrades quickly as the frame ages. A stale frame also fades to a dim level over a few
/// hundred milliseconds, and the renderer shows a small reconnecting indicator.
///
/// Staleness has hysteresis: a frame becomes stale past `staleEnterNs` and the presentation only
/// returns to the full warp once a frame younger than `staleExitNs` is shown, so a stream whose
/// frames arrive close to the threshold does not switch warp modes on alternate refreshes.
public struct StaleFramePolicy {
    public enum Warp: Equatable {
        /// Rotation and translation reprojection against the frame's render pose.
        case full
        /// Rotation only, against the frame's exact render pose.
        case rotationOnly
        /// No reprojection.
        case none
    }

    public struct Decision: Equatable {
        public var warp: Warp
        /// Color multiplier: 1 is unchanged, `dimBrightness` is the floor of the fade.
        public var brightness: Float
        /// The stream has stalled long enough to show the reconnecting indicator.
        public var showsStallIndicator: Bool
    }

    /// Matches RenderPoseReprojector's limit for a full warp.
    public static let staleEnterNs: Int64 = 75_000_000
    public static let staleExitNs: Int64 = 50_000_000
    public static let fadeStartNs: Int64 = 150_000_000
    public static let fadeDurationNs: Int64 = 250_000_000
    public static let dimBrightness: Float = 0.2

    public private(set) var isStale = false

    public init() {}

    /// - Parameters:
    ///   - frameAgeNs: decode-to-present time of the frame being shown, or nil before any frame.
    ///   - hasFullPose: RenderPoseReprojector allows a full warp for this frame.
    ///   - hasExactPose: the frame's own render pose is known.
    public mutating func decide(frameAgeNs: Int64?, hasFullPose: Bool, hasExactPose: Bool) -> Decision {
        guard let age = frameAgeNs else {
            isStale = false
            return Decision(warp: .none, brightness: 1, showsStallIndicator: false)
        }

        if isStale {
            isStale = age >= Self.staleExitNs
        } else {
            isStale = age > Self.staleEnterNs
        }

        let warp: Warp
        if !isStale {
            warp = hasFullPose ? .full : .none
        } else {
            warp = hasExactPose ? .rotationOnly : .none
        }

        guard age > Self.fadeStartNs else {
            return Decision(warp: warp, brightness: 1, showsStallIndicator: false)
        }
        let progress = min(Float(age - Self.fadeStartNs) / Float(Self.fadeDurationNs), 1)
        return Decision(warp: warp,
                        brightness: 1 - progress * (1 - Self.dimBrightness),
                        showsStallIndicator: true)
    }
}

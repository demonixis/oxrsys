// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Measures the display's frame interval from consecutive frame presentation times. visionOS
/// moves between 90, 96, 100 and 120 Hz (and lower) on its own, so a fixed interval drifts out of
/// step with the display. A missed frame only lengthens an interval, so the shortest interval in
/// a recent window is the refresh period.
public struct DisplayRefreshEstimator {
    static let windowSize = 32
    /// Intervals outside 20-250 Hz are clock glitches or pauses, not the refresh period.
    static let minIntervalNs: Int64 = 4_000_000
    static let maxIntervalNs: Int64 = 50_000_000
    /// Report a new interval only when it differs from the reported one by more than this.
    static let changeThreshold = 0.03

    private var lastPresentationNs: Int64 = 0
    private var intervals: [Int64] = []
    public private(set) var intervalNs: Int64 = 0

    public init() {}

    /// Feeds one frame's presentation time. Returns the refresh interval when it is first known
    /// or has changed; nil otherwise.
    public mutating func update(presentationNs: Int64) -> Int64? {
        defer { lastPresentationNs = presentationNs }
        guard lastPresentationNs != 0 else { return nil }
        let delta = presentationNs - lastPresentationNs
        guard delta >= Self.minIntervalNs, delta <= Self.maxIntervalNs else { return nil }

        intervals.append(delta)
        if intervals.count > Self.windowSize {
            intervals.removeFirst()
        }
        guard intervals.count == Self.windowSize, let shortest = intervals.min() else { return nil }

        if intervalNs != 0, abs(Double(shortest - intervalNs)) <= Double(intervalNs) * Self.changeThreshold {
            return nil
        }
        intervalNs = shortest
        return shortest
    }
}

// SPDX-License-Identifier: MPL-2.0

import Foundation

/// Exponential delay between Home's automatic USB setup attempts.
struct HomeRetryBackoff: Equatable {
    let initialDelay: TimeInterval
    let maxDelay: TimeInterval
    private(set) var failureCount = 0
    private(set) var nextAttemptDate = Date.distantPast

    init(initialDelay: TimeInterval, maxDelay: TimeInterval) {
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
    }

    func canAttempt(at now: Date) -> Bool {
        now >= nextAttemptDate
    }

    /// Whole seconds remaining before the next attempt, or nil when ready now.
    func remainingDelaySeconds(at now: Date) -> Int? {
        let remaining = nextAttemptDate.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else {
            return nil
        }
        return max(1, Int(min(remaining, maxDelay).rounded(.up)))
    }

    /// Records a failed attempt and returns the delay before the next one.
    @discardableResult
    mutating func recordFailure(at now: Date) -> TimeInterval {
        let delay = min(initialDelay * pow(2, Double(failureCount)), maxDelay)
        failureCount += 1
        nextAttemptDate = now.addingTimeInterval(delay)
        return delay
    }

    mutating func reset() {
        failureCount = 0
        nextAttemptDate = .distantPast
    }
}

/// Decides when Home restores a USB transport that a cable replug, a headset reboot, or an ADB
/// server restart removed. Only the selected, authorized device is ever touched.
enum HomeUsbAutoSetup {
    /// True when the USB reverse mappings of the selected device are missing and should be restored.
    /// Applies only when `usb_adb` is persisted and selected.
    static func shouldRestoreReverse(
        persistedTransport: StreamingTransportSetting,
        selectedTransport: HomePrimaryTransport,
        selectedSerial: String?,
        devices: [QuestUsbDevice],
        reversePorts: Set<Int>,
        reverseReadFailed: Bool
    ) -> Bool {
        guard selectedTransport == .usbAdb,
              !reverseReadFailed,
              let selectedSerial,
              devices.contains(where: { $0.serial == selectedSerial && $0.isUsable }),
              !Set(QuestUsbBridge.reversePorts).isSubset(of: reversePorts) else {
            return false
        }
        switch persistedTransport {
        case .usbAdb:
            return true
        case .wifi, .usbNcm:
            return false
        }
    }

    /// True when `usb_ncm` is persisted and the selected, authorized headset is back in its default
    /// USB mode, which is how it returns after a cable replug or a reboot.
    static func shouldRestoreUsbNetwork(
        persistedTransport: StreamingTransportSetting,
        selectedTransport: HomePrimaryTransport,
        status: QuestUsbNetworkStatus,
        selectedSerial: String?,
        devices: [QuestUsbDevice]
    ) -> Bool {
        guard persistedTransport == .usbNcm,
              selectedTransport == .usbNetwork,
              !status.isReady,
              status.isHeadsetInDefaultUsbMode,
              let selectedSerial else {
            return false
        }
        return devices.contains { $0.serial == selectedSerial && $0.isUsable }
    }
}

// SPDX-License-Identifier: MPL-2.0

#if os(iOS)
import UIKit

enum SimulatorPlatform {
    @MainActor
    static func setIdleTimerDisabled(_ disabled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = disabled
    }
}
#endif

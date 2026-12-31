// SPDX-License-Identifier: MPL-2.0

import AppKit

@MainActor
final class OXRSysHomeAppDelegate: NSObject, NSApplicationDelegate {
    let model = HomeAppModel()

    func applicationWillTerminate(_ notification: Notification) {
        model.applicationWillTerminate()
    }
}

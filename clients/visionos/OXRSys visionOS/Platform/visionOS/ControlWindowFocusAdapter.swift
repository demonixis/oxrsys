// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import UIKit

/// Requests activation of the existing control window without reopening the immersive space.
struct ControlWindowFocusAdapter: UIViewRepresentable {
    let requestID: Int
    let onFailure: @MainActor () -> Void

    final class HostView: UIView {
        var handledRequestID = 0
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        guard view.handledRequestID != requestID else { return }
        view.handledRequestID = requestID
        Task { @MainActor [weak view] in
            guard let view, view.handledRequestID == requestID else { return }
            guard let session = view.window?.windowScene?.session else {
                onFailure()
                return
            }
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session)) { [weak view] error in
                print("[Window] Could not activate the VR controls: \(error)")
                Task { @MainActor [weak view] in
                    guard view?.handledRequestID == requestID else { return }
                    onFailure()
                }
            }
        }
    }
}

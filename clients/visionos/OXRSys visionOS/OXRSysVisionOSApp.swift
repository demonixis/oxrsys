// SPDX-License-Identifier: MPL-2.0

import CompositorServices
import GameController
import SwiftUI

struct ImmersiveSpaceContent: CompositorContent {
    var appModel: AppModel

    var body: some CompositorContent {
        CompositorLayer(configuration: self) { @MainActor layerRenderer in
            ImmersiveRenderer.startRenderLoop(layerRenderer, appModel: appModel, worldTracking: appModel.sharedWorldTracking)
        }
    }
}

extension ImmersiveSpaceContent: CompositorLayerConfiguration {
    func makeConfiguration(capabilities: LayerRenderer.Capabilities, configuration: inout LayerRenderer.Configuration) {
        let foveationEnabled = capabilities.supportsFoveation
        configuration.isFoveationEnabled = foveationEnabled

        let options: LayerRenderer.Capabilities.SupportedLayoutsOptions = foveationEnabled ? [.foveationEnabled] : []
        let supportedLayouts = capabilities.supportedLayouts(options: options)
        configuration.layout = supportedLayouts.contains(.layered) ? .layered : .dedicated
    }
}

@main
struct Vision_PlayerApp: App {

    @State private var appModel = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Keep controller input arriving while the window is not the focused scene, as when the
        // user looks at the immersive stream. The window's opt-in below is still required.
        GCController.shouldMonitorBackgroundEvents = true
    }

    var body: some SwiftUI.Scene {
        WindowGroup(id: appModel.controlWindowID) {
            ContentView()
                .environment(appModel)
                // Without this opt-in visionOS turns controller buttons into pinch gestures,
                // and GameController reads every button and axis at rest. Delivering the events
                // to the window as well (receivesEventsInView) left the first session after
                // launch without any controller input on device.
                .handlesGameControllerEvents(matching: .gamepad)
        }
        // The window shrinks to its status line while immersed.
        .windowResizability(.contentSize)
        .onChange(of: scenePhase) { _, phase in
            print("[Window] App scene phase \(phase)")
            switch phase {
            case .background:
                appModel.appDidEnterBackground()
            case .active:
                appModel.appDidBecomeActive()
            default:
                break
            }
        }

        ImmersiveSpace(id: appModel.immersiveSpaceID) {
            ImmersiveSpaceContent(appModel: appModel)
        }
        // .mixed by default: the renderer draws the video opaque, so it still looks fully
        // immersive, but mixed immersion lets you walk the whole room (no safe-bubble
        // breakthrough that .full forces). Toggling useFullImmersion transitions live.
        .immersionStyle(
            selection: Binding<any ImmersionStyle>(
                get: { appModel.useFullImmersion ? .full : .mixed },
                set: { appModel.useFullImmersion = $0 is FullImmersionStyle }
            ),
            in: .mixed, .full)
        .upperLimbVisibility(appModel.showHandsInImmersive ? .visible : .hidden)
        // Hide the system indicator over the stream: it reappears with every raised hand and
        // sits on top of the game. On the scene, because a CompositorLayer has no view hierarchy.
        .persistentSystemOverlays(.hidden)
    }
}

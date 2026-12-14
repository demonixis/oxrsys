// SPDX-License-Identifier: MPL-2.0

import CompositorServices
import GameController
import Metal
import SwiftUI

struct ImmersiveSpaceContent: CompositorContent {
    var appModel: AppModel
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some CompositorContent {
        let actions = AppModel.PresentationActions(
            openImmersiveSpace: openImmersiveSpace,
            dismissImmersiveSpace: dismissImmersiveSpace,
            openWindow: openWindow,
            dismissWindow: dismissWindow
        )
        CompositorLayer(configuration: ImmersiveLayerConfiguration()) { @MainActor layerRenderer in
            appModel.registerPresentationActions(actions)
            ImmersiveRenderer.startRenderLoop(
                layerRenderer,
                appModel: appModel,
                worldTracking: appModel.sharedWorldTracking
            )
        }
    }
}

private struct ImmersiveLayerConfiguration: CompositorLayerConfiguration {
    func makeConfiguration(capabilities: LayerRenderer.Capabilities, configuration: inout LayerRenderer.Configuration) {
        let foveationEnabled = capabilities.supportsFoveation
        configuration.isFoveationEnabled = foveationEnabled

        let options: LayerRenderer.Capabilities.SupportedLayoutsOptions = foveationEnabled ? [.foveationEnabled] : []
        let supportedLayouts = capabilities.supportedLayouts(options: options)
        configuration.layout = supportedLayouts.contains(.layered) ? .layered : .dedicated

        // Request a >8-bit color format so 10-bit HEVC Main10 output is not truncated to 8-bit by
        // CompositorServices' default .bgra8Unorm_srgb attachment.
        let supportedColorFormats = capabilities.supportedColorFormats(options: [])
        if supportedColorFormats.contains(.rgba16Float) {
            configuration.colorFormat = .rgba16Float
        } else if supportedColorFormats.contains(.bgra10_xr_srgb) {
            configuration.colorFormat = .bgra10_xr_srgb
        } else if supportedColorFormats.contains(.bgra8Unorm_srgb) {
            configuration.colorFormat = .bgra8Unorm_srgb
        }

        let layoutName = configuration.layout == .layered ? "layered" : "dedicated"
        print("[Immersive] Layer configuration: layout=\(layoutName) "
              + "colorFormat=\(Self.colorFormatName(configuration.colorFormat)) (\(configuration.colorFormat.rawValue)) "
              + "foveation=\(foveationEnabled)")
    }

    private static func colorFormatName(_ format: MTLPixelFormat) -> String {
        switch format {
        case .rgba16Float:
            return "rgba16Float"
        case .bgra10_xr_srgb:
            return "bgra10_xr_srgb"
        case .bgra8Unorm_srgb:
            return "bgra8Unorm_srgb"
        default:
            return "unknown"
        }
    }
}

@main
struct Vision_PlayerApp: App {

    @State private var appModel = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Keep controller input arriving while the window is not the focused scene, as when the
        // user looks at the immersive stream.
        GCController.shouldMonitorBackgroundEvents = true
        // Controller tracking runs for the app's lifetime, independent of streams.
        AccessoryControllerTracking.shared.start()
    }

    var body: some SwiftUI.Scene {
        WindowGroup(id: appModel.controlWindowID) {
            ContentView()
                .environment(appModel)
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
        // breakthrough that .full forces). Changing the mode transitions live.
        .immersionStyle(
            selection: Binding<any ImmersionStyle>(
                get: { appModel.immersionMode == .full ? .full : .mixed },
                set: { appModel.immersionMode = $0 is FullImmersionStyle ? .full : .mixed }
            ),
            in: .mixed, .full)
        .upperLimbVisibility(appModel.showHandsInImmersive ? .visible : .hidden)
        // Hide the system indicator over the stream: it reappears with every raised hand and
        // sits on top of the game. On the scene, because a CompositorLayer has no view hierarchy.
        .persistentSystemOverlays(.hidden)
    }
}

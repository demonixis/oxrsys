// SPDX-License-Identifier: MPL-2.0

import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("OXRSys")
                    .font(.title2)
                    .fontWeight(.semibold)

                Text(appModel.statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 14) {
                    controllerIndicator("L", appModel.leftControllerIndicator)
                    controllerIndicator("R", appModel.rightControllerIndicator)
                }
                .font(.callout)
            }

            // While immersed the window only shows the status: it stays open to keep the app in
            // the foreground, and a button there would sit in view and catch stray presses. The
            // Digital Crown leaves the immersive view and brings the full menu back.
            if appModel.immersiveSpaceState != .open {
                menu
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear {
            print("[Window] Control window open")
            VisionTrackingManager.logLaunchDiagnostics()
        }
        .onDisappear {
            print("[Window] Control window closed")
            // The window holds the app's game-controller opt-in, and a CompositorLayer has no view to
            // carry it, so visionOS delivers no controller buttons while it is closed. Bring it back
            // while streaming, unless the user chose to hide it in the immersive view.
            guard appModel.connectionState == .streaming,
                  appModel.keepControlWindowVisibleInImmersive else { return }
            openWindow(id: appModel.controlWindowID)
        }
        .task {
            // Start looking for a server immediately, like the Android client, so a launch with
            // the runtime already streaming connects and enters the view without any tapping.
            if appModel.connectionState == .disconnected && appModel.discoveredServer == nil {
                appModel.startDiscovery()
            }
            await synchronizePresentationState()
        }
        .onChange(of: appModel.connectionState) { _, _ in
            Task {
                await synchronizePresentationState()
            }
        }
        .onChange(of: appModel.wantsImmersiveSpace) { _, _ in
            Task {
                await synchronizePresentationState()
            }
        }
    }

    /// Gray: not paired. Orange: paired, not tracked yet. Yellow: tracked, no button or axis seen
    /// yet. Green: input arriving.
    private func controllerIndicator(_ label: String, _ state: AppModel.ControllerIndicator) -> some View {
        let color: Color = switch state {
        case .unpaired: .gray
        case .paired: .orange
        case .tracked: .yellow
        case .working: .green
        }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(label)
        }
    }

    @ViewBuilder
    private var menu: some View {
        @Bindable var appModel = appModel

        controls

        Divider()

        Toggle("Auto-enter immersive", isOn: $appModel.autoEnterImmersiveOnConnect)
            .disabled(appModel.connectionState == .streaming)

        Toggle("Show hands", isOn: $appModel.showHandsInImmersive)

        Toggle("Keep window in immersive", isOn: $appModel.keepControlWindowVisibleInImmersive)
            .disabled(appModel.connectionState == .streaming)

        Picker("Immersion", selection: $appModel.immersionMode) {
            Text("Mixed").tag(AppModel.ImmersionMode.mixed)
            Text("Full").tag(AppModel.ImmersionMode.full)
        }
        .pickerStyle(.segmented)

        DisclosureGroup("Developer") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Emulate controllers (hands + gamepad)", isOn: $appModel.emulateControllers)
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch appModel.connectionState {
        case .disconnected:
            if appModel.discoveredServer != nil {
                HStack(spacing: 10) {
                    Button("Connect") {
                        appModel.connect()
                        Task {
                            await synchronizePresentationState()
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Search Again") {
                        appModel.startDiscovery()
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Button("Find Server") {
                        appModel.startDiscovery()
                    }
                    .buttonStyle(.borderedProminent)

                    Text("Or connect directly")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        TextField(
                            "IPv4 address or hostname",
                            text: Binding(
                                get: { appModel.directServerHost },
                                set: { appModel.directServerHost = $0 }
                            )
                        )
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit {
                                appModel.connectDirect()
                            }

                        Button("Connect") {
                            appModel.connectDirect()
                        }
                        .disabled(!appModel.directServerHostIsValid)
                    }
                }
            }

        case .discovering:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)

                Button("Cancel", role: .cancel) {
                    Task {
                        await disconnectAndDismissImmersive()
                    }
                }
            }

        case .connecting:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)

                Button("Cancel", role: .cancel) {
                    Task {
                        await disconnectAndDismissImmersive()
                    }
                }
            }

        case .streaming:
            HStack(spacing: 10) {
                Button("Enter Immersive") {
                    appModel.enterImmersiveSpace()
                }
                .buttonStyle(.borderedProminent)
                .disabled(appModel.immersiveSpaceState != .closed)

                Button("Disconnect", role: .destructive) {
                    Task {
                        await disconnectAndDismissImmersive()
                    }
                }
            }
        }
    }

    private func disconnectAndDismissImmersive() async {
        // Close the space before tearing the session down, and go through the same serialized
        // path as every other transition — dismissing here independently could overlap with a
        // sync already in flight.
        appModel.wantsImmersiveSpace = false
        await synchronizePresentationState()
        appModel.disconnect()
    }

    /// Drives the immersive space from the user's intent (`wantsImmersiveSpace`) rather than the
    /// raw connection state, so exiting via the Digital Crown returns to this menu instead of
    /// auto re-entering. The control window is intentionally left open: `.full` immersion hides
    /// it while immersed, and keeping it alive makes it reappear automatically on exit.
    private func synchronizePresentationState() async {
        // Serialized: a single AppModel change can notify both observers below, and running two
        // of these concurrently means two overlapping openImmersiveSpace/dismissImmersiveSpace
        // calls. That is how a lost connection could leave the app immersed forever with a render
        // loop spinning against a stopped ARKit session. If state changes while a sync is in
        // flight, run once more afterwards so nothing is missed.
        if appModel.isSynchronizingPresentation {
            appModel.presentationSyncPending = true
            return
        }
        appModel.isSynchronizingPresentation = true
        defer { appModel.isSynchronizingPresentation = false }

        repeat {
            appModel.presentationSyncPending = false
            await applyPresentationState()
        } while appModel.presentationSyncPending
    }

    private func applyPresentationState() async {
        let shouldBeImmersed = appModel.connectionState == .streaming && appModel.wantsImmersiveSpace

        if shouldBeImmersed {
            guard appModel.immersiveSpaceState == .closed else { return }
            appModel.immersiveSpaceState = .inTransition
            switch await openImmersiveSpace(id: appModel.immersiveSpaceID) {
            case .opened:
                appModel.immersiveSpaceDidOpen()
                appModel.requestKeyframe()
                hideControlWindowIfNeeded()
            case .userCancelled, .error:
                appModel.immersiveSpaceState = .closed
            @unknown default:
                appModel.immersiveSpaceState = .closed
            }
        } else {
            guard appModel.immersiveSpaceState != .closed else { return }
            appModel.immersiveSpaceState = .inTransition
            // Open the window first: visionOS terminates an app that is left without any scene.
            restoreControlWindowIfNeeded()
            await dismissImmersiveSpace()
            appModel.immersiveSpaceDidClose()
        }
    }

    private func hideControlWindowIfNeeded() {
        guard !appModel.keepControlWindowVisibleInImmersive else { return }
        appModel.shouldRestoreControlWindowOnImmersiveClose = true
        startControlWindowRestoreWatcher()
        dismissWindow(id: appModel.controlWindowID)
    }

    private func restoreControlWindowIfNeeded() {
        guard appModel.shouldRestoreControlWindowOnImmersiveClose else { return }
        appModel.shouldRestoreControlWindowOnImmersiveClose = false
        openWindow(id: appModel.controlWindowID)
    }

    private func startControlWindowRestoreWatcher() {
        let appModel = appModel
        let openWindow = openWindow

        Task { @MainActor in
            while appModel.shouldRestoreControlWindowOnImmersiveClose {
                if appModel.immersiveSpaceState == .closed {
                    appModel.shouldRestoreControlWindowOnImmersiveClose = false
                    openWindow(id: appModel.controlWindowID)
                    return
                }

                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }
}

#Preview(windowStyle: .automatic) {
    ContentView()
        .environment(AppModel())
}

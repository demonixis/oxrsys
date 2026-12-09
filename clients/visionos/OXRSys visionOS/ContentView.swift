// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import Darwin

struct ContentView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.openWindow) private var openWindow
    @State private var networkAddresses: [InterfaceAddress] = []
    @State private var focusRequestID = 0
    @State private var focusRequestedAt: Date?
    @State private var focusRequestFailed = false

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

                if let warning = appModel.routeWarning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 14) {
                    controllerIndicator("L", appModel.leftControllerIndicator)
                    controllerIndicator("R", appModel.rightControllerIndicator)
                }
                .font(.callout)
            }

            // Only keep the focus recovery control beside the status while immersed.
            if appModel.immersiveSpaceState == .open {
                controllerFocusControl
            } else {
                menu
            }
        }
        .padding(20)
        .frame(width: 360)
        .background {
            ControlWindowFocusAdapter(requestID: focusRequestID) {
                if focusRequestedAt != nil {
                    focusRequestFailed = true
                }
            }
            .allowsHitTesting(false)
        }
        .onAppear {
            print("[Window] Control window open")
            VisionTrackingManager.logLaunchDiagnostics()
        }
        .onDisappear {
            print("[Window] Control window closed")
            // Keep the focus recovery control available during streaming unless the user
            // chose to hide the window in the immersive view.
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
            focusRequestedAt = nil
            focusRequestFailed = false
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

    private var controllerFocusControl: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Reclaim VR Focus", systemImage: "gamecontroller") {
                focusRequestedAt = .now
                focusRequestFailed = false
                focusRequestID += 1
            }
            .buttonStyle(.bordered)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let receivedInput = appModel.lastControllerPressAt.map { lastPress in
                    context.date.timeIntervalSince(lastPress) < 3 &&
                        lastPress >= (focusRequestedAt ?? .distantPast)
                } ?? false

                if receivedInput {
                    Label("Controller input received", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if focusRequestFailed {
                    Text("Select the OXRSys window, then press a face button or click a stick.")
                        .foregroundStyle(.secondary)
                } else if focusRequestedAt != nil {
                    Text("Press a face button or click a stick to check focus.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("No recent controller input")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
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
                networkAddressDiagnostics
            }
            .padding(.top, 4)
        }
    }

    private var networkAddressDiagnostics: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Local IPv4 addresses")
                    .font(.headline)

                Spacer()

                Button {
                    refreshNetworkAddresses()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh network addresses")
            }

            if networkAddresses.isEmpty {
                Text("No network addresses found")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(networkAddresses) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(item.interface): \(item.address)")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .onAppear(perform: refreshNetworkAddresses)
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

                    Text("Connect by address")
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
                            .accessibilityLabel("Mac IPv4 address or hostname")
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

        case .discovering, .connecting:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Connecting to OXRSys")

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

    /// Returns the numeric IPv4 addresses assigned to local interfaces.
    private struct InterfaceAddress: Identifiable {
        let id: String
        let interface: String
        let address: String
    }

    private func getAllInterfaceAddresses() -> [InterfaceAddress] {
        var addresses: [InterfaceAddress] = []
        var interfaceList: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&interfaceList) == 0, let firstInterface = interfaceList else {
            return []
        }
        defer {
            freeifaddrs(interfaceList)
        }

        for pointer in sequence(first: firstInterface, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let socketAddress = interface.ifa_addr else { continue }

            let family = socketAddress.pointee.sa_family
            guard family == UInt8(AF_INET) else {
                continue
            }

            let interfaceName = String(cString: interface.ifa_name)

            if (interface.ifa_flags & UInt32(IFF_LOOPBACK)) != 0 {
                continue
            }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                socketAddress,
                socklen_t(socketAddress.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )

            guard result == 0 else { continue }
            let address = String(cString: hostname)
            addresses.append(
                InterfaceAddress(
                    id: "\(interfaceName)-\(address)",
                    interface: interfaceName,
                    address: address
                )
            )
        }

        return addresses.sorted {
            if $0.interface == $1.interface {
                return $0.address < $1.address
            }
            return $0.interface < $1.interface
        }
    }

    private func refreshNetworkAddresses() {
        networkAddresses = getAllInterfaceAddresses()
    }
}

#Preview(windowStyle: .automatic) {
    ContentView()
        .environment(AppModel())
}

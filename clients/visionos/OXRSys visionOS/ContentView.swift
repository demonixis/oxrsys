// SPDX-License-Identifier: MPL-2.0

import Darwin
import Network
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.openWindow) private var openWindow
    @State private var networkAddresses: [InterfaceAddress] = []
    @State private var nonEthernetInterfaces: Set<String>?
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

            // Keep the immersive panel read-only so gameplay presses have no button to target.
            if appModel.immersiveSpaceState == .closed {
                menu
            } else {
                controllerFocusStatus
            }
        }
        .padding(20)
        .frame(width: 360)
        .allowsHitTesting(appModel.immersiveSpaceState == .closed)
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
            appModel.controlWindowDidAppear(actions: presentationActions)
            VisionTrackingManager.logLaunchDiagnostics()
            refreshNetworkAddresses()
        }
        .onDisappear {
            print("[Window] Control window closed")
            appModel.controlWindowDidDisappear()
        }
        .task {
            refreshNetworkAddresses()
            // Start looking for a server immediately, like the Android client, so a launch with
            // the runtime already streaming connects and enters the view without any tapping.
            if appModel.connectionState == .disconnected && appModel.discoveredServer == nil {
                appModel.startDiscovery()
            }
            await appModel.synchronizePresentationState()
        }
        .task {
            await monitorNetworkInterfaces()
        }
        .onChange(of: appModel.connectionState) { _, _ in
            focusRequestedAt = nil
            focusRequestFailed = false
        }
    }

    private var presentationActions: AppModel.PresentationActions {
        AppModel.PresentationActions(
            openImmersiveSpace: openImmersiveSpace,
            dismissImmersiveSpace: dismissImmersiveSpace,
            openWindow: openWindow,
            dismissWindow: dismissWindow
        )
    }

    private var controllerFocusStatus: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let receivedInput = appModel.lastControllerPressAt.map { lastPress in
                context.date.timeIntervalSince(lastPress) < 3 &&
                    lastPress >= (focusRequestedAt ?? .distantPast)
            } ?? false

            if receivedInput {
                Label("Controller input received", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if focusRequestFailed && appModel.immersiveSpaceState == .closed {
                Text("Select the OXRSys window, then press a face button or click a stick.")
                    .foregroundStyle(.secondary)
            } else if focusRequestedAt != nil && appModel.immersiveSpaceState == .closed {
                Text("Enter Immersive, then press a face button or click a stick to check focus.")
                    .foregroundStyle(.secondary)
            } else {
                Text("No recent controller input")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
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

        DisclosureGroup("Advanced") {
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
                Text("Wired / USB-Ethernet IPv4 addresses")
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

            if nonEthernetInterfaces == nil {
                Text("Checking network interfaces…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if networkAddresses.isEmpty {
                Text("No wired or USB-Ethernet addresses found")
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
                        await appModel.disconnectAndDismissImmersive()
                    }
                }
            }

        case .ready, .streaming:
            HStack(spacing: 10) {
                Button("Enter Immersive") {
                    appModel.enterImmersiveSpace()
                }
                .buttonStyle(.borderedProminent)
                .disabled(appModel.connectionState != .ready || appModel.immersiveSpaceState != .closed)

                Button("Disconnect", role: .destructive) {
                    Task {
                        await appModel.disconnectAndDismissImmersive()
                    }
                }
            }

            Button("Reclaim VR Focus", systemImage: "gamecontroller") {
                focusRequestedAt = .now
                focusRequestFailed = false
                focusRequestID += 1
            }
            .buttonStyle(.bordered)
            controllerFocusStatus
        }
    }

    private struct InterfaceAddress: Identifiable {
        let id: String
        let interface: String
        let address: String
    }

    /// Returns active non-loopback, non-wireless IPv4 interface addresses (such as USB-Ethernet).
    private func getAllInterfaceAddresses() -> [InterfaceAddress] {
        guard let nonEthernetInterfaces else {
            return []
        }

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

            let flags = UInt32(interface.ifa_flags)
            let isUpAndRunning = (flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0
            let isPointToPoint = (flags & UInt32(IFF_POINTOPOINT)) != 0
            guard isUpAndRunning, !isLoopback, !isPointToPoint else {
                continue
            }

            let interfaceName = String(cString: interface.ifa_name)

            // Exclude wireless, cellular, and loopback interfaces identified by NWPathMonitor
            // instead of hardcoding interface names such as en0.
            if nonEthernetInterfaces.contains(interfaceName) {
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

    private func monitorNetworkInterfaces() async {
        let stream = AsyncStream<Set<String>> { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let excluded = Set(
                    path.availableInterfaces
                        .filter { $0.type == .wifi || $0.type == .cellular || $0.type == .loopback }
                        .map(\.name)
                )
                continuation.yield(excluded)
            }
            continuation.onTermination = { _ in
                monitor.cancel()
            }
            monitor.start(queue: DispatchQueue(label: "oxr.visionos.network-monitor"))
        }

        for await excluded in stream {
            nonEthernetInterfaces = excluded
            refreshNetworkAddresses()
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

// SPDX-License-Identifier: MPL-2.0

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: HomeAppModel
    @ObservedObject var preferences: HomePreferences
    @Environment(\.openWindow) private var openWindow
    @State private var isErrorAlertPresented = false
    @State private var isAdvancedStreamingExpanded = false
    @State private var customWidthText = ""
    @State private var customHeightText = ""

    private var selectedLogApp: LauncherApp? {
        guard let selectedLogAppID = model.selectedLogAppID else {
            return nil
        }
        return model.launcherApps.first { $0.id == selectedLogAppID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 10)

            runtimeActivitySummary
                .padding(.horizontal, 20)
                .padding(.bottom, 4)

            if let guidance = model.runtimeGuidance {
                RuntimeGuidanceRow(guidance: guidance)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 4)
            }

            if !model.usesLinkEmulation {
                macAddressesRow
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            TabView(selection: $model.selectedTab) {
                appsTab
                    .tag(HomeTab.apps)
                    .tabItem {
                        Label("Apps", systemImage: "square.grid.2x2")
                    }
                settingsTab
                    .tag(HomeTab.settings)
                    .tabItem {
                        Label("Settings", systemImage: "gearshape")
                    }
                streamingTab
                    .tag(HomeTab.streaming)
                    .tabItem {
                        Label("Streaming", systemImage: "antenna.radiowaves.left.and.right")
                    }
                if preferences.developerModeEnabled {
                    developerTab
                        .tag(HomeTab.developer)
                        .tabItem {
                            Label("Developer", systemImage: "hammer")
                        }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(minWidth: 980, minHeight: 700)
        .task {
            model.presentRuntimeSetupGuidanceIfNeeded()
        }
        .onAppear {
            syncCustomDimensionFields()
            isErrorAlertPresented = model.errorMessage != nil
        }
        .onChange(of: model.mainTransportSelection) { _, selection in
            if selection == .avpUsb && model.avpUsbHostAddresses.isEmpty {
                model.refreshMacNetworkAddresses()
            }
        }
        .onChange(of: model.serverConfig.customRenderWidth) { _, _ in
            syncCustomDimensionFields()
        }
        .onChange(of: model.serverConfig.customRenderHeight) { _, _ in
            syncCustomDimensionFields()
        }
        .onChange(of: model.errorMessage) { _, errorMessage in
            isErrorAlertPresented = errorMessage != nil
        }
        .onChange(of: isErrorAlertPresented) { _, isPresented in
            if !isPresented {
                model.errorMessage = nil
            }
        }
        .alert("Error", isPresented: $isErrorAlertPresented) {
            Button("OK", role: .cancel) {
                isErrorAlertPresented = false
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Runtime is not configured", isPresented: Binding(
            get: { model.isRuntimeSetupGuidancePresented },
            set: { newValue in
                if !newValue {
                    model.dismissRuntimeSetupGuidance()
                }
            })
        ) {
            if model.canRegisterSelectedRuntime {
                Button("Register Runtime") {
                    model.registerRuntimeFromGuidance()
                }
            }
            Button("Choose Runtime JSON") {
                model.chooseRuntimeManifestFromGuidance()
            }
            Button("Later", role: .cancel) {
                model.dismissRuntimeSetupGuidance()
            }
        } message: {
            Text(model.runtimeSetupGuidanceMessage)
        }
        .alert(HomeAdbInstallGuidance.title, isPresented: Binding(
            get: { model.isAdbInstallGuidancePresented },
            set: { newValue in
                if !newValue {
                    model.dismissAdbInstallGuidance()
                }
            })
        ) {
            Button("Install adb") {
                model.openAdbInstallHelp()
            }
            Button("OK", role: .cancel) {
                model.dismissAdbInstallGuidance()
            }
        } message: {
            Text(HomeAdbInstallGuidance.message)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("OXRSys Home")
                    .font(.title)
                    .fontWeight(.semibold)
                Text("Launch compatible apps, select a runtime, and tune headset streaming.")
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !model.statusMessage.isEmpty {
                Text(model.statusMessage)
                    .font(.subheadline)
                    .foregroundStyle(.green)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var runtimeActivitySummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                RuntimeStatusItem(
                    title: "State",
                    value: model.runtimeActivity.stateDisplayName,
                    systemImage: model.runtimeActivity.isStreamingVideo ? "dot.radiowaves.left.and.right" : "pause.circle",
                    color: model.runtimeActivity.isStreamingVideo ? .green : .secondary
                )
                Divider()
                    .frame(height: 28)
                RuntimeStatusItem(
                    title: "Device",
                    value: model.runtimeActivity.deviceDisplayName,
                    systemImage: model.runtimeActivity.deviceSymbolName,
                    color: model.runtimeActivity.state == .streaming ? .accentColor : .secondary
                )
                Divider()
                    .frame(height: 28)
                RuntimeStatusItem(
                    title: "Profile App",
                    value: model.currentProfileAppDisplayName,
                    systemImage: "app.badge",
                    color: model.currentProfileAppDisplayName == "None" ? .secondary : .accentColor
                )
                Spacer(minLength: 8)
                connectionPickers
            }

            Divider()

            transportHealthRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.18))
        )
    }

    private func transportPillColor(readiness: HomeTransportReadiness) -> Color {
        switch readiness.tone {
        case .ready:
            return .green
        case .wifiFallback:
            return .blue
        case .configuring:
            return .orange
        case .actionNeeded:
            return .red
        }
    }

    private func avpUsbLinkPillColor(_ phase: AVPUSBConnectionPhase) -> Color {
        switch phase {
        case .linkReachable:
            return .blue
        case .testing:
            return .orange
        case .linkUnreachable:
            return .red
        }
    }

    private var macAddressesRow: some View {
        let isAvpUsb = model.mainTransportSelection == .avpUsb
        let addresses = model.displayedMacNetworkAddresses
        return HStack(spacing: 8) {
            Text(isAvpUsb ? "This Mac (USB / LAN):" : "This Mac:")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if addresses.isEmpty {
                        Text(isAvpUsb
                             ? "No network or USB-Ethernet IPv4 found. Connect the Vision Pro Developer Strap or network."
                             : "No network address. Connect to Wi-Fi or Ethernet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(addresses) { address in
                            Button {
                                model.copyMacNetworkAddress(address)
                            } label: {
                                Label(
                                    "\(address.address) (\(address.displayLabel(forAvpUsb: isAvpUsb)))",
                                    systemImage: "doc.on.doc"
                                )
                                .font(.caption)
                                .monospacedDigit()
                            }
                            .buttonStyle(.borderless)
                            .help("Copy \(address.address) (\(address.interfaceName)) to type into a headset's manual connect field.")
                        }
                        if isAvpUsb && !model.hasAvpUsbEthernetAddress {
                            Text("No USB-Ethernet IPv4 yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if isAvpUsb {
                Button {
                    model.refreshMacNetworkAddresses()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Refresh Mac network and USB-Ethernet addresses.")
                .accessibilityLabel("Refresh network addresses")
            }
        }
    }

    private var connectionPickers: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Picker("Protocol", selection: Binding(
                get: { model.serverConfig.streamingProtocol },
                set: { setting in
                    deferModelUpdate { model.setStreamingProtocol(setting) }
                }
            )) {
                Text("OXRSys").tag(StreamingProtocolSetting.oxrsys)
                Text("Link Emulation").tag(StreamingProtocolSetting.linkEmulation)
            }
            .help("Link Emulation uses the built-in Quest Link client over USB. Video has been verified on Quest 1 only.")

            if !model.usesLinkEmulation {
                transportSelectionPicker
            } else if model.usesLinkHome {
                linkHomeControl
            }
        }
        .pickerStyle(.segmented)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var linkHomeControl: some View {
        HStack(spacing: 8) {
            Text(model.isLinkHomeStopping ? "Stopping…" : model.isLinkHomeRunning ? "Home running" : "Home stopped")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                if model.isLinkHomeRunning {
                    model.stopLinkHome()
                } else {
                    model.startLinkHome()
                }
            } label: {
                Label(model.isLinkHomeRunning ? "Stop Link Home" : "Start Link Home",
                      systemImage: model.isLinkHomeRunning ? "stop.fill" : "house")
            }
            .disabled(model.isLinkHomeStopping || model.linkHomeBusy)
            .help(model.linkHomeBusy ? "Close the Link app before changing the Home session." :
                    "Start or stop the USB waiting environment on this Mac.")
        }
    }

    private var transportSelectionPicker: some View {
        Picker("Transport", selection: Binding(
            get: { model.mainTransportSelection },
            set: { selection in
                guard selection != model.mainTransportSelection else {
                    return
                }
                Task { @MainActor in
                    await Task.yield()
                    model.setMainTransportSelection(selection)
                }
            }
        )) {
            ForEach(model.allowedMainTransports) { transport in
                Text(transport.displayName).tag(transport)
            }
        }
        .help("Select streaming transport. USB modes include built-in Wi-Fi fallback and automatic USB reconnection.")
    }

    private var transportHealthRow: some View {
        let readiness = model.mainTransportReadiness
        let isAvpUsb = !model.usesLinkEmulation && model.mainTransportSelection == .avpUsb
        return HStack(spacing: 8) {
            if isAvpUsb {
                avpUsbStatusPills(readiness: readiness)
            } else {
                StatusPill(
                    title: readiness.pillTitle ?? (readiness.isReady ? "Ready" : "Action needed"),
                    color: transportPillColor(readiness: readiness)
                )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(readiness.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                if let secondaryCaption = readiness.secondaryCaption {
                    Text(secondaryCaption)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if isAvpUsb {
                TextField("Vision Pro IP", text: Binding(
                    get: { model.avpUsbLink.hostAddress },
                    set: { model.setAvpUsbHostAddress($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)
                .help("IPv4 address of the Vision Pro on USB Ethernet")

                Button("Test") {
                    model.testAvpUsbConnection()
                }
                .disabled(model.avpUsbLink.isTesting)
            }

            if readiness.canConfigureUsb {
                Button {
                    model.configurePreferredUsbTransport()
                } label: {
                    Label("Configure", systemImage: "cable.connector")
                }
                .disabled(model.isUsbSetupInProgress || model.isUsbNetworkSetupInProgress)
            }
        }
    }

    /// Vision Pro streaming status, shown separately from USB link health and calm Wi-Fi fallback.
    private func avpUsbStatusPills(readiness: HomeTransportReadiness) -> some View {
        let status = model.avpUsbStatus
        return HStack(spacing: 8) {
            if let streamingTitle = status.streamingPillTitle {
                StatusPill(title: streamingTitle, color: .green)
            }
            if readiness.tone == .wifiFallback {
                StatusPill(title: readiness.pillTitle ?? "Wi-Fi fallback", color: .blue)
            } else if model.isAvpUsbInterfaceDetected && status.linkPhase == .linkUnreachable {
                StatusPill(title: "USB detected", color: .green)
            } else {
                StatusPill(title: status.linkPhase.pillTitle, color: avpUsbLinkPillColor(status.linkPhase))
            }
        }
    }

    private var appsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Apps")
                        .font(.headline)
                    Text("\(model.launcherApps.count) compatible app\(model.launcherApps.count == 1 ? "" : "s")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.reloadLauncherApps()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                Button {
                    model.chooseLauncherApp()
                } label: {
                    Label("Add App", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }

            appDropArea

            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 260, maximum: 340), spacing: 14)],
                    alignment: .leading,
                    spacing: 14
                ) {
                    ForEach(model.launcherApps) { app in
                        LauncherAppCard(app: app, model: model)
                    }
                }
                .padding(.vertical, 2)
            }

            logsSection
        }
        .padding(.top, 14)
    }

    private var appDropArea: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.app")
                .font(.title3)
                .foregroundStyle(model.isDropTargeted ? Color.accentColor : Color.secondary)
            Text("Drop a .app bundle here to add it to the launcher.")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(model.isDropTargeted ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(model.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.2))
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $model.isDropTargeted) { providers in
            model.handleAppDrop(providers)
        }
    }

    private var logsSection: some View {
        DisclosureGroup(
            isExpanded: Binding(
                get: { model.isLogPanelVisible },
                set: { model.setLogPanelVisible($0) }
            )
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let selectedLogApp {
                        Picker("App", selection: Binding(
                            get: { model.selectedLogAppID ?? selectedLogApp.id },
                            set: { model.selectedLogAppID = $0 }
                        )) {
                            ForEach(model.launcherApps) { app in
                                Text(app.name).tag(app.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)

                        Button {
                            model.clearLog(for: selectedLogApp)
                        } label: {
                            Label("Clear", systemImage: "trash")
                        }
                        .disabled((model.appLogs[selectedLogApp.id] ?? "").isEmpty)
                    } else {
                        Text("No app selected.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                ScrollView {
                    Text(selectedLogApp.map { model.appLogs[$0.id] ?? "" } ?? "")
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(minHeight: 150, maxHeight: 190)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.25))
                )
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Text("Logs")
                    .font(.headline)
                if let selectedLogApp {
                    Text(selectedLogApp.name)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.top, 2)
    }

    private var settingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Global Settings")
                        .font(.headline)
                    Text("Host-wide OpenXR runtime registration, logging and diagnostics.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                openXRRuntimeSection
                if model.usesLinkEmulation {
                    linkSessionSection
                }
                loggingDiagnosticsSection
                if !model.usesLinkEmulation {
                    usbAdbHostToolsSection
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 14)
        }
    }

    private var linkSessionSection: some View {
        GroupBox("Link Emulation") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Session", selection: Binding(
                    get: { model.linkLaunchMode },
                    set: { mode in deferModelUpdate { model.setLinkLaunchMode(mode) } }
                )) {
                    Text("Direct").tag(LinkLaunchMode.direct)
                    Text("Home").tag(LinkLaunchMode.home)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Text(model.usesLinkHome
                     ? "Keep a USB session open between apps. Link Home starts with OXRSys Home or when you launch an app. Only one Link app can run at a time."
                     : "Each app opens its own USB session. Closing the app ends the session.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if model.usesLinkHome {
                    linkHomeControl
                    Text("To launch in Terminal, stop Link Home first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("USB video has been verified on Quest 1 only. Passthrough is unavailable in Link Emulation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private var openXRRuntimeSection: some View {
        GroupBox("OpenXR Runtime") {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Runtime enabled", isOn: globalBinding(\.runtimeEnabled))
                    Text("Disable to return XR_ERROR_RUNTIME_UNAVAILABLE without unregistering the manifest.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    TextField("Path to OXRSys runtime JSON", text: $model.runtimeManifestPath)
                        .textFieldStyle(.roundedBorder)
                    Button("Browse") {
                        model.chooseRuntimeManifest()
                    }
                    Button("Reveal") {
                        revealInFinder(model.runtimeManifestPath)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Registration file", value: model.activeRuntimePath)
                    LabeledContent("Current target", value: model.runtimeStatus.activeRuntimeTarget ?? "Not registered")
                    LabeledContent("Selected target active", value: model.isSelectedRuntimeRegistered ? "Yes" : "No")
                    LabeledContent("Launch target", value: model.activeLaunchRuntimeManifestPath)
                    LabeledContent("LaunchAgent", value: HomePaths.launchAgentPath)
                }

                HStack {
                    Button("Refresh") {
                        model.refreshRuntimeStatus()
                    }
                    Spacer()
                    Button(model.registrationButtonTitle) {
                        model.toggleRuntimeRegistration()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.top, 8)
        }
    }

    private var loggingDiagnosticsSection: some View {
        GroupBox("Logging & Diagnostics") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Write server log file", isOn: globalBinding(\.fileLogging))
                if !model.usesLinkEmulation {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Capture Quest logcat", isOn: globalBinding(\.questLogcat))
                        Text("Requires adb in PATH and a connected Android/Quest headset.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                Toggle("Developer Mode", isOn: $preferences.developerModeEnabled)

                HStack {
                    Button("Reveal Runtime Logs") {
                        model.revealRuntimeLogsDirectory()
                    }
                    Button("Reveal Config") {
                        model.revealConfigFile()
                    }
                    Spacer()
                }

                if preferences.developerModeEnabled {
                    Divider()
                    unavailableFeaturesPreview
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private var usbAdbHostToolsSection: some View {
        GroupBox("USB & ADB Host Tools") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Host-level ADB backend and USB tools shared across connected Android headsets.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("ADB mode", selection: Binding(
                    get: { model.adbMode },
                    set: { mode in
                        deferModelUpdate {
                            model.setAdbMode(mode)
                        }
                    }
                )) {
                    ForEach(HomeAdbMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)

                if model.adbMode == .custom {
                    HStack {
                        TextField("Path to adb", text: Binding(
                            get: { model.customAdbPath },
                            set: { path in
                                deferModelUpdate {
                                    model.setCustomAdbPathText(path)
                                }
                            }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            model.commitCustomAdbPath()
                        }

                        Button("Browse") {
                            model.chooseCustomAdbExecutable()
                        }
                        Button("Auto Detect") {
                            model.prefillCustomAdbPathFromDetectedExecutable()
                        }
                    }
                }

                if model.questUsbDevices.isEmpty {
                    Text("No USB debugging device found.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Detected USB device", selection: Binding(
                        get: { model.selectedQuestUsbSerial ?? "" },
                        set: { serial in
                            deferModelUpdate {
                                model.setSelectedQuestUsbSerial(serial.isEmpty ? nil : serial)
                            }
                        }
                    )) {
                        Text("Select a device").tag("")
                        ForEach(model.questUsbDevices) { device in
                            Text(device.displayName).tag(device.serial)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.adbStatus.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if model.adbMode == .custom,
                       !model.customAdbPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Custom ADB: \(model.customAdbPath)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                Text(model.questUsbStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Button("Refresh Devices") {
                        model.refreshQuestUsbDevices()
                    }
                    Button("Configure USB Reverse") {
                        model.configureQuestUsbReverse()
                    }
                    .disabled(model.selectedQuestUsbSerial == nil ||
                              !model.questUsbDevices.contains(where: {
                                  $0.serial == model.selectedQuestUsbSerial && $0.isUsable
                              }) ||
                              model.isUsbSetupInProgress)
                    Button("Restore USB Mode") {
                        model.restoreQuestUsbMode()
                    }
                    .help("Switch the headset from its USB network mode back to its default USB mode.")
                    .disabled(!model.canRestoreQuestUsbMode)
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private var streamingTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headsetProfileCard
                if !model.usesLinkEmulation {
                    headsetSimpleSection
                    headsetAdvancedSection
                }

                HStack {
                    Button("Reload From Disk") {
                        model.resetToDisk()
                    }
                    Spacer()
                    Button("Reveal Config") {
                        model.revealConfigFile()
                    }
                    Button("Reveal Runtime Logs") {
                        model.revealRuntimeLogsDirectory()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 14)
        }
    }

    private var headsetProfileCard: some View {
        let eye = model.serverConfig.effectiveEyeResolution
        return GroupBox("Headset Profile") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    Picker(model.usesLinkEmulation ? "Render preset" : "Headset", selection: Binding(
                        get: { model.activeHeadset },
                        set: { headset in
                            guard headset != model.activeHeadset else { return }
                            deferModelUpdate {
                                model.selectHeadset(headset)
                            }
                        }
                    )) {
                        ForEach(RenderDeviceSetting.allCases) { device in
                            Text(device.displayName).tag(device)
                        }
                    }

                    if !model.usesLinkEmulation {
                        headsetDetectionBadges
                    }
                }

                if model.activeHeadset == .custom {
                    customResolutionControls
                } else {
                    Text("Per-eye app render resolution: \(eye.width)×\(eye.height) — applies on next app launch.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                if model.usesLinkEmulation {
                    Label("On supported Quest Link versions, USB streaming uses 72 Hz and 8-bit video up to 32 Mbps. The runtime adjusts the encoded size automatically.", systemImage: "cable.connector")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 10) {
                        Label(model.activeProfileSummary, systemImage: "slider.horizontal.3")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset Profile") {
                            model.resetActiveHeadsetProfile()
                        }
                        .disabled(!model.isActiveProfileCustomized)
                        .help("Reset only the active headset and transport profile to its built-in preset.")
                    }
                }

                if let mismatch = model.streamingHeadsetMismatch {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Streaming to \(mismatch.shortName), while active profile is \(model.activeHeadset.shortName).")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("Switch to \(mismatch.compactName) (applies on next launch)") {
                            model.selectHeadset(mismatch)
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.orange.opacity(0.35))
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var headsetDetectionBadges: some View {
        if model.activeHeadset == .custom {
            StatusPill(title: "Manual custom resolution", color: .indigo)
            if let detected = model.detectedUsbHeadset {
                StatusPill(title: "USB: \(detected.headset.compactName)", color: .secondary)
            }
        } else if let detected = model.detectedUsbHeadset {
            if detected.headset == model.activeHeadset {
                StatusPill(title: "Detected via USB", color: .green)
            } else {
                StatusPill(title: "USB: \(detected.headset.compactName)", color: .orange)
                Button("Use") {
                    model.selectHeadset(detected.headset)
                }
                .controlSize(.small)
            }
        }
    }

    private var customResolutionControls: some View {
        let eye = model.serverConfig.effectiveEyeResolution
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Width")
                        .font(.subheadline)
                    TextField("1512", text: $customWidthText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 78)
                        .monospacedDigit()
                        .onSubmit {
                            commitCustomDimensions()
                        }
                    Stepper("", value: Binding(
                        get: { model.serverConfig.customRenderWidth },
                        set: { newValue in
                            model.updateCustomRenderDimensions(
                                width: newValue,
                                height: model.serverConfig.customRenderHeight
                            )
                        }
                    ), in: OXRSysServerConfig.minCustomRenderDimension...OXRSysServerConfig.maxCustomRenderDimension, step: 8)
                    .labelsHidden()
                }

                Text("×")
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Text("Height")
                        .font(.subheadline)
                    TextField("1680", text: $customHeightText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 78)
                        .monospacedDigit()
                        .onSubmit {
                            commitCustomDimensions()
                        }
                    Stepper("", value: Binding(
                        get: { model.serverConfig.customRenderHeight },
                        set: { newValue in
                            model.updateCustomRenderDimensions(
                                width: model.serverConfig.customRenderWidth,
                                height: newValue
                            )
                        }
                    ), in: OXRSysServerConfig.minCustomRenderDimension...OXRSysServerConfig.maxCustomRenderDimension, step: 8)
                    .labelsHidden()
                }

                Button("Apply") {
                    commitCustomDimensions()
                }
                .controlSize(.small)

                Spacer()

                Text("\(eye.width)×\(eye.height) / eye")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Text("Custom per-eye render resolution (\(OXRSysServerConfig.minCustomRenderDimension)–\(OXRSysServerConfig.maxCustomRenderDimension), aligned to 8 px) — applies on next app launch.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var headsetSimpleSection: some View {
        let headset = model.activeHeadset
        return GroupBox("Streaming") {
            VStack(alignment: .leading, spacing: 16) {
                LabeledSlider(
                    title: model.serverConfig.abrMode == .off ? "Bitrate" : "Max Bitrate",
                    value: Binding(
                        get: { Double(model.serverConfig.bitrateMbps) },
                        set: { value in
                            deferModelUpdate {
                                model.updateStreamingConfig {
                                    $0.bitrateMbps = Int(value.rounded())
                                }
                            }
                        }
                    ),
                    range: Double(OXRSysServerConfig.minBitrateMbps)...Double(OXRSysServerConfig.maxBitrateMbps),
                    step: 1,
                    displayValue: "\(model.serverConfig.bitrateMbps) Mbps",
                    caption: model.isQuestWifiBitrateCapApplicable
                        ? "Quest caps Wi-Fi streams at 100 Mbps (up to 200 Mbps over USB)."
                        : nil
                )

                if headset.supportedRefreshRates.count == 1, let fixedRate = headset.supportedRefreshRates.first {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Refresh rate", value: "\(fixedRate) Hz")
                        Text("Fixed display refresh rate for \(headset.shortName).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Picker("Refresh rate", selection: streamingBinding(\.refreshRateHz)) {
                        ForEach(headset.supportedRefreshRates, id: \.self) { rate in
                            Text("\(rate) Hz").tag(rate)
                        }
                    }
                }

                Picker("Foveated encoding", selection: streamingBinding(\.foveatedEncodingPreset)) {
                    ForEach(FoveationPresetSetting.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }

                if model.serverConfig.foveatedEncodingPreset != .off && model.serverConfig.resolutionScale < 1.0 {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Foveated encoding requires 100% encode resolution scale.")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("Set to 100%") {
                            model.updateStreamingConfig {
                                $0.resolutionScale = 1.0
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.orange.opacity(0.35))
                    )
                }

                if headset.supportsTenBitHEVC {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("10-bit HEVC (SDR)", isOn: streamingBinding(\.encoder10Bit))
                            .disabled(model.serverConfig.videoCodec == .h264)
                        Text("Reduces dark-scene banding over H.265 (BT.709 SDR, not HDR).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if headset == .avp {
                    LabeledSlider(
                        title: "Vision Pro sharpening",
                        value: streamingBinding(\.clientSharpening),
                        range: 0.0...1.0,
                        step: 0.05,
                        displayValue: model.serverConfig.clientSharpening <= 0.0
                            ? "Off"
                            : String(format: "%.2f", model.serverConfig.clientSharpening)
                    )
                }

                if headset.supportsQuestPassthrough {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Passthrough", isOn: Binding(
                            get: { model.serverConfig.passthroughEnabled },
                            set: { enabled in
                                deferModelUpdate {
                                    model.updateStreamingConfig {
                                        $0.passthroughEnabled = enabled
                                        $0.appAlphaBlendPassthrough = enabled
                                    }
                                }
                            }
                        ))
                        Text("Enables Quest passthrough and OpenXR alpha-blend modes (restart the app to apply).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private var headsetAdvancedSection: some View {
        let headset = model.activeHeadset
        let upperScale = max(0.25, model.serverConfig.resolutionScale)
        return GroupBox {
            DisclosureGroup(isExpanded: $isAdvancedStreamingExpanded) {
                VStack(alignment: .leading, spacing: 16) {
                    LabeledSlider(
                        title: "Encode Resolution Scale",
                        value: streamingBinding(\.resolutionScale),
                        range: 0.25...1.0,
                        step: 0.05,
                        displayValue: model.serverConfig.formattedScaleReadout(
                            model.serverConfig.resolutionScale
                        )
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Adaptive Quality", selection: streamingBinding(\.abrMode)) {
                            ForEach(headset.availableAbrModes) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        Text(model.serverConfig.abrMode.descriptionText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if model.serverConfig.abrMode == .full
                        && model.isUsbAdbApplicableForDynamicResolution {
                        if upperScale > 0.25 {
                            LabeledSlider(
                                title: "Dynamic Resolution Floor",
                                value: Binding(
                                    get: { min(model.serverConfig.dynamicResolutionMinScale, upperScale) },
                                    set: { value in
                                        deferModelUpdate {
                                            model.updateStreamingConfig {
                                                $0.dynamicResolutionMinScale = min(value, $0.resolutionScale)
                                            }
                                        }
                                    }
                                ),
                                range: 0.25...upperScale,
                                step: (upperScale - 0.25) >= 0.05 ? 0.05 : nil,
                                displayValue: model.serverConfig.formattedScaleReadout(
                                    min(model.serverConfig.dynamicResolutionMinScale, upperScale)
                                ),
                                caption: "Lowest encode scale Adaptive Quality may step down to over USB ADB."
                            )
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Dynamic Resolution Floor")
                                    Spacer()
                                    Text(model.serverConfig.formattedScaleReadout(0.25))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                Text("Encode resolution scale is already at the 25% minimum.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Divider()

                    Picker("Video codec", selection: streamingBinding(\.videoCodec)) {
                        ForEach(VideoCodecSetting.allCases) { codec in
                            Text(codec.displayName).tag(codec)
                        }
                    }

                    Picker("Encoder preset", selection: streamingBinding(\.encoderPreset)) {
                        ForEach(EncoderPreset.allCases) { preset in
                            Text(preset.rawValue.capitalized).tag(preset)
                        }
                    }

                    LabeledSlider(
                        title: "Keyframe Interval",
                        value: Binding(
                            get: { Double(model.serverConfig.keyframeIntervalSec) },
                            set: { value in
                                deferModelUpdate {
                                    model.updateStreamingConfig {
                                        $0.keyframeIntervalSec = Int(value.rounded())
                                    }
                                }
                            }
                        ),
                        range: 1...10,
                        step: 1,
                        displayValue: "\(model.serverConfig.keyframeIntervalSec) s"
                    )

                    Divider()

                    VStack(alignment: .leading, spacing: 12) {
                        Text("UDP Send Pacing")
                            .font(.subheadline)
                            .fontWeight(.semibold)

                        LabeledSlider(
                            title: "Frame pacing window",
                            value: streamingBinding(\.sendPacingMs),
                            range: 0.0...10.0,
                            step: 0.5,
                            displayValue: model.serverConfig.sendPacingMs <= 0.0
                                ? "Off (burst)"
                                : String(format: "%.1f ms", model.serverConfig.sendPacingMs),
                            caption: "Spreads UDP video packets across the window to reduce Wi-Fi AP tail drops."
                        )

                        LabeledSlider(
                            title: "Keyframe pacing window",
                            value: streamingBinding(\.sendPacingKeyframeMs),
                            range: 0.0...20.0,
                            step: 0.5,
                            displayValue: model.serverConfig.sendPacingKeyframeMs <= 0.0
                                ? "Auto (2×)"
                                : String(format: "%.1f ms", model.serverConfig.sendPacingKeyframeMs)
                        )
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Realtime pacing thread", selection: streamingBinding(\.pacingThread)) {
                            ForEach(PacingThreadSetting.allCases) { policy in
                                Text(policy.displayName).tag(policy)
                            }
                        }
                        Text("Uses Mach time-constraint scheduling for the app thread waiting in xrWaitFrame.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    LabeledSlider(
                        title: "Floor Height Offset",
                        value: streamingBinding(\.stageHeightOffsetM),
                        range: -1.0...1.0,
                        step: 0.05,
                        displayValue: String(format: "%+.2f m", model.serverConfig.stageHeightOffsetM),
                        caption: "Manual floor adjustment for STAGE and LOCAL_FLOOR reference spaces."
                    )

                    Divider()

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Headset Processing")
                            .font(.subheadline)
                            .fontWeight(.semibold)

                        if headset.supportsClientFoveation {
                            Picker(
                                headset == .pico4 ? "Client foveation" : "Quest client foveation",
                                selection: streamingBinding(\.clientFoveationPreset)
                            ) {
                                ForEach(ClientFoveationPresetSetting.allCases) { preset in
                                    Text(preset.displayName).tag(preset)
                                }
                            }
                        }

                        if headset.supportsClientUpscaling {
                            Toggle(
                                headset == .pico4 ? "Shader upscaling" : "Quest shader upscaling",
                                isOn: streamingBinding(\.clientUpscaling)
                            )
                        }

                        if headset == .custom {
                            LabeledSlider(
                                title: "Vision Pro sharpening",
                                value: streamingBinding(\.clientSharpening),
                                range: 0.0...1.0,
                                step: 0.05,
                                displayValue: model.serverConfig.clientSharpening <= 0.0
                                    ? "Off"
                                    : String(format: "%.2f", model.serverConfig.clientSharpening)
                            )
                        }

                        if headset == .avp {
                            Picker("Reprojection", selection: Binding(
                                get: { model.serverConfig.clientReprojection != .off },
                                set: { enabled in
                                    deferModelUpdate {
                                        model.updateStreamingConfig {
                                            $0.clientReprojection = enabled ? .pose : .off
                                        }
                                    }
                                }
                            )) {
                                Text("Off").tag(false)
                                Text("On").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 220)
                        } else {
                            Picker("Client reprojection", selection: streamingBinding(\.clientReprojection)) {
                                ForEach(ClientReprojectionSetting.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12)
            } label: {
                HStack {
                    Text("Advanced")
                        .font(.headline)
                    Spacer()
                    Text("\(headset.compactName) · \(model.effectiveTransport.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var developerTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Simulator") {
                    HStack(spacing: 12) {
                        Image(systemName: "display")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("OXRSys Simulator")
                                .font(.headline)
                            Text("Local streaming client")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            openWindow(id: HomeWindowID.simulator)
                        } label: {
                            Label("Open Simulator", systemImage: "play.rectangle")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.top, 8)
                }

                runtimeStatsSection
            }
            .padding(.top, 14)
        }
    }

    private var unavailableFeaturesPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Unavailable Runtime Features (Developer Preview)")
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            Picker("Occlusion (unavailable)", selection: globalBinding(\.occlusionMode)) {
                ForEach(OcclusionModeSetting.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .disabled(true)
            .help("Depth and scene mesh occlusion are not implemented.")

            Group {
                Toggle("Spatial features (unavailable)", isOn: globalBinding(\.spatialEnabled))
                Toggle("Spatial anchors (unavailable)", isOn: globalBinding(\.spatialAnchors))
                Toggle("Scene scan (unavailable)", isOn: globalBinding(\.spatialScene))
                Toggle("Spatial persistence (unavailable)", isOn: globalBinding(\.spatialPersistence))
            }
            .disabled(true)
            .help("Spatial data exchange and persistence are not implemented.")

            Toggle("Headset audio (unavailable)", isOn: globalBinding(\.headsetAudio))
                .disabled(true)
                .help("Audio capture and playback are not implemented.")
        }
    }

    private var runtimeStatsSection: some View {
        GroupBox("Runtime Stats") {
            if let latest = model.latestRuntimeStats {
                VStack(alignment: .leading, spacing: 14) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(minimum: 128), spacing: 10), count: 4),
                        alignment: .leading,
                        spacing: 10
                    ) {
                        RuntimeStatsMetric(
                            title: "Refresh",
                            value: latest.refreshRateHz > 0 ? "\(latest.refreshRateHz) Hz" : "Unknown",
                            subtitle: "Display target",
                            systemImage: "speedometer",
                            color: .accentColor
                        )
                        RuntimeStatsMetric(
                            title: "Bitrate",
                            value: "\(latest.currentBitrateMbps) / \(latest.maxBitrateMbps) Mbps",
                            subtitle: bitrateSubtitle(latest),
                            systemImage: "gauge.with.dots.needle.67percent",
                            color: .green
                        )
                        RuntimeStatsMetric(
                            title: "Render",
                            value: dimensions(width: latest.renderWidth, height: latest.renderHeight),
                            subtitle: "Stereo source",
                            systemImage: "rectangle.3.group",
                            color: .blue
                        )
                        RuntimeStatsMetric(
                            title: "Encoded",
                            value: dimensions(width: latest.encodedWidth, height: latest.encodedHeight),
                            subtitle: encodedSubtitle(latest),
                            systemImage: "rectangle.compress.vertical",
                            color: .purple
                        )
                        RuntimeStatsMetric(
                            title: "Scale",
                            value: String(format: "%.2f", latest.resolutionScale),
                            subtitle: latest.streamReconfigure ? "Dynamic ready" : "Static",
                            systemImage: "arrow.down.right.and.arrow.up.left",
                            color: latest.streamReconfigure ? .green : .gray
                        )
                        RuntimeStatsMetric(
                            title: "Passthrough",
                            value: !latest.passthroughEnabled
                                ? "Off"
                                : (latest.passthroughReady ? "Ready" : "Unsupported"),
                            subtitle: latest.passthroughEnabled && !latest.passthroughSupported
                                ? "Headset unavailable"
                                : (latest.occlusionMode.isEmpty ? "Occlusion off" : latest.occlusionMode),
                            systemImage: "camera.filters",
                            color: !latest.passthroughEnabled
                                ? .gray
                                : (latest.passthroughReady ? .teal : .orange)
                        )
                        RuntimeStatsMetric(
                            title: "Spatial",
                            value: latest.spatialEnabled ? "On" : "Off",
                            subtitle: latest.streamConfigSequence > 0 ? "Config #\(latest.streamConfigSequence)" : "No reconfig",
                            systemImage: "cube.transparent",
                            color: latest.spatialEnabled ? .indigo : .gray
                        )
                        RuntimeStatsMetric(
                            title: "Server",
                            value: formatMilliseconds(latest.latency.serverPipelineMs),
                            subtitle: "Pipeline",
                            systemImage: "desktopcomputer",
                            color: .orange
                        )
                        RuntimeStatsMetric(
                            title: "Client",
                            value: formatMilliseconds(latest.latency.clientPipelineMs),
                            subtitle: "Pipeline",
                            systemImage: model.runtimeActivity.deviceSymbolName,
                            color: .teal
                        )
                        RuntimeStatsMetric(
                            title: "Horizon",
                            value: formatMilliseconds(latest.latency.predictionHorizonMs),
                            subtitle: "Prediction",
                            systemImage: "scope",
                            color: .indigo
                        )
                        RuntimeStatsMetric(
                            title: "Frame Age",
                            value: formatMilliseconds(latest.latency.displayedFrameAgeMs),
                            subtitle: "Displayed",
                            systemImage: "clock.arrow.circlepath",
                            color: latest.latency.displayedFrameAgeMs > 55 ? .red : .cyan
                        )
                        RuntimeStatsMetric(
                            title: "ABR",
                            value: latest.abrState.isEmpty ? "Off" : latest.abrState.capitalized,
                            subtitle: latest.abrProfile.isEmpty ? latest.abrMode : latest.abrProfile,
                            systemImage: "arrow.up.arrow.down.circle",
                            color: latest.abrState == "recovery" ? .red : .green
                        )
                        RuntimeStatsMetric(
                            title: "Reprojection",
                            value: "\(latest.counters.reprojectedFramesDelta)",
                            subtitle: "\(latest.counters.staleFrameReusesDelta) stale",
                            systemImage: "rectangle.on.rectangle.angled",
                            color: latest.counters.staleFrameReusesDelta > 0 ? .orange : .green
                        )
                        RuntimeStatsMetric(
                            title: "Drops",
                            value: "\(latest.counters.encoderDroppedFramesTotal)",
                            subtitle: "Encoder total",
                            systemImage: latest.counters.encoderDroppedFramesTotal > 0 ?
                                "exclamationmark.triangle" : "checkmark.circle",
                            color: latest.counters.encoderDroppedFramesTotal > 0 ? .red : .green
                        )
                    }

                    HStack(alignment: .top, spacing: 12) {
                        RuntimeStatsChart(
                            title: "Pipeline Latency",
                            unit: "ms",
                            samples: model.runtimeStatsHistory,
                            series: [
                                RuntimeStatsSeries(name: "Server", color: .orange) {
                                    $0.latency.serverPipelineMs
                                },
                                RuntimeStatsSeries(name: "Client", color: .teal) {
                                    $0.latency.clientPipelineMs
                                },
                                RuntimeStatsSeries(name: "Horizon", color: .indigo) {
                                    $0.latency.predictionHorizonMs
                                },
                            ]
                        )
                        RuntimeStatsChart(
                            title: "Encode Latency",
                            unit: "ms",
                            samples: model.runtimeStatsHistory,
                            series: [
                                RuntimeStatsSeries(name: "Total p95", color: .red) {
                                    $0.encode.totalP95Ms
                                },
                                RuntimeStatsSeries(name: "Queue p95", color: .blue) {
                                    $0.encode.queueP95Ms
                                },
                            ]
                        )
                    }
                }
                .padding(.top, 8)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: model.runtimeActivity.state == .streaming ? "clock" : "pause.circle")
                        .foregroundStyle(.secondary)
                    Text(model.runtimeActivity.state == .streaming ?
                         "Waiting for the first telemetry sample." : "Runtime is idle.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
        }
    }

    private func dimensions(width: Int, height: Int) -> String {
        guard width > 0 && height > 0 else {
            return "Unknown"
        }
        return "\(width) x \(height)"
    }

    private func bitrateSubtitle(_ stats: HomeRuntimeStreamingStats) -> String {
        if stats.configuredBitrateMbps > 0,
           stats.maxBitrateMbps > 0,
           stats.configuredBitrateMbps != stats.maxBitrateMbps {
            return "Configured \(stats.configuredBitrateMbps) Mbps"
        }
        return "Current / effective max"
    }

    private func encodedSubtitle(_ stats: HomeRuntimeStreamingStats) -> String {
        let codec = stats.codecDisplayName
        let requested = stats.foveatedEncodingRequestedPreset.isEmpty
            ? stats.foveatedEncodingPreset
            : stats.foveatedEncodingRequestedPreset
        guard requested != "off", !requested.isEmpty else {
            return codec
        }
        let ffeLabel: String?
        switch stats.foveatedEncodingStatus {
        case "active":
            ffeLabel = "FFE \(requested)"
        case "inactive_resolution_scale":
            ffeLabel = "FFE off: scale < 1"
        case "client_unsupported":
            ffeLabel = "FFE unsupported"
        case "unavailable":
            ffeLabel = "FFE unavailable"
        default:
            ffeLabel = stats.foveatedEncodingActive ? "FFE \(requested)" : nil
        }
        guard let ffeLabel else {
            return codec
        }
        if stats.encoder10BitActive != nil {
            return "\(codec) · \(ffeLabel)"
        }
        return ffeLabel
    }

    private func formatMilliseconds(_ value: Double) -> String {
        if value >= 100 {
            return String(format: "%.0f ms", value)
        }
        return String(format: "%.1f ms", value)
    }

    private func syncCustomDimensionFields() {
        customWidthText = "\(model.serverConfig.customRenderWidth)"
        customHeightText = "\(model.serverConfig.customRenderHeight)"
    }

    private func commitCustomDimensions() {
        let parsedWidth = Int(customWidthText.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? model.serverConfig.customRenderWidth
        let parsedHeight = Int(customHeightText.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? model.serverConfig.customRenderHeight
        model.updateCustomRenderDimensions(width: parsedWidth, height: parsedHeight)
        syncCustomDimensionFields()
    }

    private func globalBinding<Value>(_ keyPath: WritableKeyPath<OXRSysServerConfig, Value>) -> Binding<Value> {
        Binding(
            get: { model.serverConfig[keyPath: keyPath] },
            set: { value in
                deferModelUpdate {
                    model.updateGlobalConfig {
                        $0[keyPath: keyPath] = value
                    }
                }
            }
        )
    }

    private func streamingBinding<Value>(_ keyPath: WritableKeyPath<OXRSysServerConfig, Value>) -> Binding<Value> {
        Binding(
            get: { model.serverConfig[keyPath: keyPath] },
            set: { value in
                deferModelUpdate {
                    model.updateStreamingConfig {
                        $0[keyPath: keyPath] = value
                    }
                }
            }
        )
    }

    private func deferModelUpdate(_ update: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            await Task.yield()
            update()
        }
    }
}

private struct LauncherAppCard: View {
    let app: LauncherApp
    @ObservedObject var model: HomeAppModel
    @State private var isEditingLaunchArguments = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                MacPlatform.applicationIcon(for: app.bundlePath)
                    .resizable()
                    .frame(width: 48, height: 48)

                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        StatusPill(title: app.kind.displayName, color: .accentColor)
                        StatusPill(title: app.source.displayName, color: .secondary)
                    }
                    Text(app.bundlePath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                Button {
                    isEditingLaunchArguments = true
                } label: {
                    Label("Launch Arguments", systemImage: "slider.horizontal.3")
                        .labelStyle(.iconOnly)
                }
                .help("Edit launch arguments")
            }

            HStack(spacing: 8) {
                Button {
                    model.launchApp(app)
                } label: {
                    Label("Launch", systemImage: "play.fill")
                }
                .disabled(model.isAppRunning(app) || model.linkLaunchBlocked)
                .help(model.linkLaunchBlocked ? "Wait for the current Link session to close." : "Launch")

                Button {
                    model.stopApp(app)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(!model.isAppRunning(app))

                Button {
                    model.runAppInTerminal(app)
                } label: {
                    Label("Terminal", systemImage: "terminal")
                }
                .disabled(model.terminalLaunchBlocked)
                .help(model.usesLinkHome || model.isLinkHomeRunning || model.isLinkHomeStopping
                      ? "Terminal uses Direct mode. Close the Link app and stop Link Home first."
                      : model.terminalLaunchBlocked
                      ? "Close the current Link app before opening another in Terminal."
                      : "Open in Terminal")

                Spacer()

                Button {
                    model.showLogs(for: app)
                } label: {
                    Image(systemName: "doc.text")
                }
                .help("Show logs")

                Button {
                    revealInFinder(app.bundlePath)
                } label: {
                    Image(systemName: "finder")
                }
                .help("Reveal in Finder")

                Button(role: .destructive) {
                    model.removeLauncherApp(app)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .help("Remove")
            }
            .labelStyle(.iconOnly)
        }
        .padding(12)
        .frame(minHeight: 154)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(model.isAppRunning(app) ? Color.green.opacity(0.6) : Color.secondary.opacity(0.18))
        )
        .sheet(isPresented: $isEditingLaunchArguments) {
            LauncherArgumentsEditor(app: app, model: model)
        }
    }
}

private struct LauncherArgumentsEditor: View {
    let app: LauncherApp
    let model: HomeAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var arguments: String
    @State private var errorMessage: String?

    init(app: LauncherApp, model: HomeAppModel) {
        self.app = app
        self.model = model
        _arguments = State(initialValue: model.launchArguments(for: app))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Launch Arguments for \(app.name)")
                .font(.headline)
            TextField("Launch arguments", text: $arguments, prompt: Text(#"--vr --profile "My Profile""#))
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
            Text("Use quotes around values with spaces. Leave blank to clear the arguments.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        try model.saveLaunchArguments(arguments, for: app)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}

private struct StatusPill: View {
    let title: String
    let color: Color

    var body: some View {
        Text(title)
            .font(.caption)
            .fontWeight(.medium)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

private struct RuntimeGuidanceRow: View {
    let guidance: HomeRuntimeGuidance

    private var systemImage: String {
        switch guidance.severity {
        case .info:
            return "info.circle"
        case .warning:
            return "exclamationmark.triangle"
        case .error:
            return "xmark.octagon"
        }
    }

    private var color: Color {
        switch guidance.severity {
        case .info:
            return .secondary
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }

    var body: some View {
        Label(guidance.message, systemImage: systemImage)
            .font(.callout)
            .foregroundStyle(color)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RuntimeStatusItem: View {
    let title: String
    let value: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .frame(minWidth: 110, alignment: .leading)
    }
}

private struct RuntimeStatsMetric: View {
    let title: String
    let value: String
    let subtitle: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.16))
        )
    }
}

private struct RuntimeStatsSeries {
    let name: String
    let color: Color
    let value: (HomeRuntimeStreamingStats) -> Double
}

private struct RuntimeStatsChart: View {
    let title: String
    let unit: String
    let samples: [HomeRuntimeStreamingStats]
    let series: [RuntimeStatsSeries]

    private var maximumValue: Double {
        let values = samples.flatMap { sample in
            series.map { max(0, $0.value(sample)) }
        }
        return max(values.max() ?? 1, 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
                Text(String(format: "%.1f", maximumValue) + " \(unit)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Canvas { context, size in
                let maxValue = maximumValue * 1.1
                let plotRect = CGRect(
                    x: 0,
                    y: 6,
                    width: max(size.width, 1),
                    height: max(size.height - 12, 1)
                )

                for tick in 0...2 {
                    let y = plotRect.minY + plotRect.height * CGFloat(tick) / 2.0
                    var gridPath = Path()
                    gridPath.move(to: CGPoint(x: plotRect.minX, y: y))
                    gridPath.addLine(to: CGPoint(x: plotRect.maxX, y: y))
                    context.stroke(gridPath, with: .color(.secondary.opacity(0.16)), lineWidth: 1)
                }

                guard !samples.isEmpty else {
                    return
                }

                for item in series {
                    var path = Path()
                    for (index, sample) in samples.enumerated() {
                        let x: CGFloat
                        if samples.count == 1 {
                            x = plotRect.midX
                        } else {
                            x = plotRect.minX +
                                plotRect.width * CGFloat(index) / CGFloat(samples.count - 1)
                        }
                        let value = max(0, item.value(sample))
                        let normalized = min(value / maxValue, 1)
                        let y = plotRect.maxY - plotRect.height * CGFloat(normalized)
                        let point = CGPoint(x: x, y: y)
                        if index == 0 {
                            path.move(to: point)
                        } else {
                            path.addLine(to: point)
                        }
                    }

                    context.stroke(path, with: .color(item.color), lineWidth: 2)

                    if samples.count == 1, let sample = samples.first {
                        let value = max(0, item.value(sample))
                        let normalized = min(value / maxValue, 1)
                        let point = CGPoint(
                            x: plotRect.midX,
                            y: plotRect.maxY - plotRect.height * CGFloat(normalized)
                        )
                        context.fill(
                            Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)),
                            with: .color(item.color)
                        )
                    }
                }
            }
            .frame(height: 118)

            HStack(spacing: 12) {
                ForEach(Array(series.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(item.color)
                            .frame(width: 14, height: 3)
                        Text(item.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.16))
        )
    }
}

private struct LabeledSlider<Value: BinaryFloatingPoint>: View where Value.Stride: BinaryFloatingPoint {
    let title: String
    @Binding var value: Value
    let range: ClosedRange<Value>
    var step: Value.Stride? = nil
    let displayValue: String
    var caption: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(displayValue)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let step {
                Slider(value: $value, in: range, step: step)
            } else {
                Slider(value: $value, in: range)
            }
            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

#Preview {
    ContentView(model: HomeAppModel(), preferences: HomePreferences())
}

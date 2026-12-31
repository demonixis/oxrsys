// SPDX-License-Identifier: MPL-2.0

import Combine
import Foundation
import UniformTypeIdentifiers

private struct RuntimeStatsStreamIdentity: Equatable {
    let processID: Int?
    let transport: RuntimeActivityTransport?
    let clientName: String?
}

enum HomeTab: Hashable {
    case apps
    case settings
    case streaming
    case developer
}

enum LinkLaunchMode: String {
    case direct
    case home
}

private struct LinkHomeSession {
    let process: Process
    let manifestPath: String
    let socketPath: String
    let socketDirectory: String
    var stopping = false
}

private struct LinkHomeError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

private struct UsbTransportSetupResult: Sendable {
    enum Outcome: Sendable {
        case configured
        case needsDeviceSelection
        case failed(message: String, showAdbInstallGuidance: Bool)
    }

    var outcome: Outcome
    var adbStatus: HomeAdbStatus
    var devices: [QuestUsbDevice]
    var selectedSerial: String?
    var reversePorts: Set<Int>
    var passiveUsbDescriptors: [PassiveUsbDeviceDescriptor]
    var statusMessage: String
}

private struct UsbTransportRefreshResult: Sendable {
    var adbStatus: HomeAdbStatus
    var devices: [QuestUsbDevice]
    var selectedSerial: String?
    var reversePorts: Set<Int>
    var passiveUsbDescriptors: [PassiveUsbDeviceDescriptor]
    var statusMessage: String
    var reverseReadErrorMessage: String?
}

private struct NetworkProbeResult: Sendable {
    var wifi: MacWifiStatus
    var avpUsbDetected: Bool
    var addresses: [MacNetworkAddress]
    var avpHostAddresses: [MacNetworkAddress]
}

struct UsbNetworkSetupExecutionResult: Sendable {
    var status: QuestUsbNetworkStatus
    var succeeded: Bool
    var devices: [QuestUsbDevice] = []
    var resolvedSerial: String? = nil
}

@MainActor
final class HomeAppModel: ObservableObject {
    @Published var selectedTab: HomeTab = .apps
    @Published var runtimeManifestPath: String {
        didSet { stopInactiveLinkHome() }
    }
    @Published var activeHeadset: RenderDeviceSetting = .quest3
    @Published private(set) var detectedUsbHeadset: DetectedUsbHeadset?
    @Published private(set) var passiveUsbDescriptors: [PassiveUsbDeviceDescriptor] = []
    @Published private(set) var profileStore = HeadsetProfileStore()
    @Published var serverConfig = OXRSysServerConfig() {
        didSet {
            if oldValue.streamingProtocol != serverConfig.streamingProtocol {
                stopInactiveLinkHome()
            }
        }
    }
    @Published private(set) var linkLaunchMode: LinkLaunchMode = .direct
    private var linkHome: LinkHomeSession? {
        willSet { objectWillChange.send() }
    }
    @Published private var launchedLinkApps = Set<String>()
    @Published var runtimeStatus = RuntimeRegistrationStatus()
    @Published var launcherApps: [LauncherApp] = []
    @Published var selectedLogAppID: String?
    @Published var isLogPanelVisible = false
    @Published var appLogs: [String: String] = [:]
    @Published var isDropTargeted = false
    @Published var questUsbDevices: [QuestUsbDevice] = []
    @Published var selectedQuestUsbSerial: String?
    @Published var questUsbStatus = "USB ADB transport is not configured."
    @Published var selectedQuestUsbReversePorts: Set<Int> = []
    @Published var wifiStatus = MacWifiStatus.unknown
    @Published private(set) var macNetworkAddresses: [MacNetworkAddress] = []
    @Published private(set) var avpUsbHostAddresses: [MacNetworkAddress] = []
    @Published var adbStatus = HomeAdbStatus.unknown
    @Published var adbMode: HomeAdbMode = .internalAutomatic
    @Published var customAdbPath: String = ""
    @Published var isAdbInstallGuidancePresented = false
    @Published var isRuntimeSetupGuidancePresented = false
    @Published var isUsbSetupInProgress = false
    @Published var usbNetworkStatus = QuestUsbNetworkStatus.unknown
    @Published var isUsbNetworkSetupInProgress = false
    @Published var isAvpUsbInterfaceDetected = false
    @Published var runtimeActivity = HomeRuntimeActivity.idle
    @Published private(set) var runtimeStatsHistory: [HomeRuntimeStreamingStats] = []
    @Published private(set) var activeLaunchedAppID: String?
    @Published var statusMessage = ""
    @Published var errorMessage: String?

    private let fileManager = FileManager.default
    private let defaults: UserDefaults
    private let customConfigFilePath: String?
    private let customProfilesFilePath: String?
    private let runtimeManifestPathKey = "runtimeManifestPath"
    private let linkLaunchModeKey = "linkLaunchMode"
    private let adbModeKey = "adbMode"
    private let customAdbPathKey = "customAdbPath"
    let avpUsbLink: AVPUSBEthernetLinkModel
    private var avpUsbLinkObserver: AnyCancellable?
    private let launcherScanner = LauncherAppScanner()
    private let maxLogCharacters = 30_000
    private var launcherStore = LauncherAppsStore()
    private var launchedProcesses: [String: Process] = [:]
    private var launchPipes: [String: [Pipe]] = [:]
    private var configAutosaveTask: Task<Void, Never>?
    private var currentConfigText = OXRSysServerConfig.defaultText
    private var lastKnownConfigModificationDate: Date?
    private var lastTransportHealthRefreshDate = Date.distantPast
    private struct AttachedUsbIdentity: Equatable {
        var headset: RenderDeviceSetting?
        var serial: String?

        func matches(_ other: AttachedUsbIdentity) -> Bool {
            var matchedField = false
            if let lhsHeadset = headset, let rhsHeadset = other.headset {
                guard lhsHeadset == rhsHeadset else {
                    return false
                }
                matchedField = true
            }
            if let lhsSerial = serial, let rhsSerial = other.serial {
                guard lhsSerial == rhsSerial else {
                    return false
                }
                matchedField = true
            }
            return matchedField
        }
    }

    private var lastMaterializedProfileKey: HeadsetProfileKey?
    private var acknowledgedUsbIdentity: AttachedUsbIdentity?
    private var manualTransportOverrideUsbIdentity: AttachedUsbIdentity?
    private var ncmFallbackUsbIdentity: AttachedUsbIdentity?
    private var autoConfiguredUsbSignature: String?
    private var nextUsbRequestID = 0
    private var latestUsbRefreshRequestID = 0
    private var latestUsbSetupRequestID = 0
    private var isUsbRefreshInProgress = false
    private var latestUsbNetworkRequestID = 0
    private var latestNetworkProbeRequestID = 0
    private var isNetworkProbeInProgress = false
    private var latestAdbDetectRequestID = 0
    var usbNetworkSetupOperation: (@Sendable (_ requestedSerial: String?, _ customAdbPath: String?) -> (QuestUsbNetworkStatus, Bool))?
    var usbNetworkSetupDeviceOperation: (@Sendable (_ requestedSerial: String?, _ customAdbPath: String?) -> UsbNetworkSetupExecutionResult)?
    var usbNetworkRestoreOperation: @Sendable (_ requestedSerial: String?, _ customAdbPath: String?) -> String? = HomeAppModel.runUsbNetworkRestore
    var usbNetworkStatusOperation: @Sendable () -> QuestUsbNetworkStatus = { QuestUsbNetworkLink.status() }
    var passiveUsbProbeOperation: @Sendable () -> [PassiveUsbDeviceDescriptor] = HeadsetDetector.connectedPassiveUsbDescriptors
    var networkProbeOperation: @Sendable () -> (wifi: MacWifiStatus, avpUsbDetected: Bool) = MacWifiBridge.networkProbe
    var macNetworkAddressesOperation: @Sendable (_ wifiInterface: String?) -> [MacNetworkAddress] = {
        MacNetworkAddresses.current(wifiInterface: $0)
    }
    var avpHostAddressesOperation: @Sendable (_ wifiInterface: String?) -> [MacNetworkAddress] = {
        MacNetworkAddresses.current(wifiInterface: $0, includeLinkLocal: true)
    }
    var adbExecutableDetectOperation: @Sendable () -> String? = {
        QuestUsbBridge.resolveAdbExecutablePath()
    }
    var currentDate: () -> Date = Date.init
    private var usbReverseAutoSerial: String?
    private var usbReverseBackoff = HomeRetryBackoff(initialDelay: 2, maxDelay: 30)
    private var usbReverseAutoRetryMessage: String?
    private var usbNetworkAutoSerial: String?
    private var usbNetworkBackoff = HomeRetryBackoff(initialDelay: 10, maxDelay: 120)
    private var usbNetworkAutoRetryMessage: String?
    private var isUsbNetworkAutoRestoreSuppressed = false
    private var pollTask: Task<Void, Never>?
    private var runtimeStatsStreamIdentity: RuntimeStatsStreamIdentity?
    private var hasPresentedRuntimeSetupGuidanceThisLaunch = false
    private let maxRuntimeStatsSamples = 60

    init(
        defaults: UserDefaults = .standard,
        configFilePath: String? = nil,
        profilesFilePath: String? = nil,
        startBackgroundTasks: Bool = true
    ) {
        self.defaults = defaults
        self.customConfigFilePath = configFilePath
        self.customProfilesFilePath = profilesFilePath
        self.avpUsbLink = AVPUSBEthernetLinkModel(defaults: defaults)
        runtimeManifestPath = defaults.string(forKey: runtimeManifestPathKey) ?? SourceDefaults.defaultRuntimeManifestPath()
        linkLaunchMode = LinkLaunchMode(rawValue: defaults.string(forKey: linkLaunchModeKey) ?? "") ?? .direct
        customAdbPath = defaults.string(forKey: customAdbPathKey) ?? ""
        avpUsbLinkObserver = avpUsbLink.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if let rawMode = defaults.string(forKey: adbModeKey),
           let storedMode = HomeAdbMode(rawValue: rawMode) {
            adbMode = storedMode
        } else if !customAdbPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            adbMode = .custom
        }
        if startBackgroundTasks {
            performStartupLoad()
            if usesLinkHome && !Self.isHostingTests {
                startLinkHome()
            }
            startPolling()
        } else {
            loadConfigFromDisk()
        }
    }

    deinit {
        configAutosaveTask?.cancel()
        pollTask?.cancel()
        for process in launchedProcesses.values where process.isRunning {
            process.terminate()
        }
        if let linkHome {
            if linkHome.process.isRunning && !linkHome.stopping {
                linkHome.process.terminate()
            }
            try? fileManager.removeItem(atPath: linkHome.socketDirectory)
        }
    }

    func applicationWillTerminate() {
        configAutosaveTask?.cancel()
        pollTask?.cancel()
        for process in launchedProcesses.values where process.isRunning {
            process.terminate()
        }
        guard let session = linkHome else { return }
        linkHome?.stopping = true
        if session.process.isRunning {
            if !session.stopping {
                session.process.terminate()
            }
            let deadline = Date().addingTimeInterval(0.5)
            while session.process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        try? fileManager.removeItem(atPath: session.socketDirectory)
    }

    var configFilePath: String {
        customConfigFilePath ?? HomePaths.configFilePath
    }

    var profilesFilePath: String {
        if let customProfilesFilePath {
            return customProfilesFilePath
        }
        if let customConfigFilePath {
            let directory = (customConfigFilePath as NSString).deletingLastPathComponent
            return (directory as NSString).appendingPathComponent("headset_profiles.json")
        }
        return HomePaths.headsetProfilesPath
    }

    var activeRuntimePath: String {
        HomePaths.activeRuntimePath
    }

    var activeLaunchRuntimeManifestPath: String {
        normalizedPath(runtimeManifestPath)
    }

    var isRuntimeRegistered: Bool {
        runtimeStatus.activeRuntimeExists
    }

    var isSelectedRuntimeRegistered: Bool {
        guard let target = runtimeStatus.activeRuntimeTarget else {
            return false
        }
        return normalizedPath(target) == normalizedPath(runtimeManifestPath)
    }

    var canRegisterSelectedRuntime: Bool {
        fileManager.fileExists(atPath: normalizedPath(runtimeManifestPath))
    }

    var runtimeSetupGuidanceMessage: String {
        if canRegisterSelectedRuntime {
            return """
            OXRSys is not registered as the active OpenXR runtime. Register the selected runtime so compatible apps can find it outside this launcher.
            """
        }
        return """
        OXRSys is not registered as the active OpenXR runtime, and the selected runtime JSON does not exist. Choose the packaged OXRSys runtime JSON, then register it.
        """
    }

    var registrationButtonTitle: String {
        if isSelectedRuntimeRegistered {
            return "Disable OpenXR Registration"
        }
        if isRuntimeRegistered {
            return "Update OpenXR Registration"
        }
        return "Enable OpenXR Registration"
    }

    var currentProfileAppDisplayName: String {
        if let activeLaunchedAppID,
           let app = launcherApps.first(where: { $0.id == activeLaunchedAppID }) {
            // Link Home owns the runtime status file even while a game supplies frames.
            if linkHome != nil && launchedLinkApps.contains(activeLaunchedAppID) {
                return app.name
            }
            return runtimeActivity.applicationName ?? app.name
        }
        return runtimeActivity.applicationName ?? "None"
    }

    var usesLinkEmulation: Bool {
        serverConfig.streamingProtocol == .linkEmulation
    }

    var usesLinkHome: Bool {
        usesLinkEmulation && linkLaunchMode == .home
    }

    var isLinkHomeRunning: Bool { linkHome?.process.isRunning == true }
    var isLinkHomeStopping: Bool { linkHome?.stopping == true }
    var hasRunningLinkApp: Bool { !launchedLinkApps.isEmpty }
    // A Direct game opened from Terminal is not a child of Home. Its
    // process-validated runtime status still identifies the USB owner.
    private var externalLinkActive: Bool {
        linkHome == nil && (runtimeActivity.linkPhase != nil || runtimeActivity.transport == .linkUsb)
    }
    var linkHomeBusy: Bool { hasRunningLinkApp || externalLinkActive }
    var linkLaunchBlocked: Bool {
        (usesLinkEmulation && linkHomeBusy) || (linkHome != nil && (!usesLinkHome || isLinkHomeStopping))
    }
    var terminalLaunchBlocked: Bool { linkHome != nil || (usesLinkEmulation && linkHomeBusy) }

    var allowedMainTransports: [HomePrimaryTransport] {
        usesLinkEmulation ? [] : activeHeadset.allowedPrimaryTransports
    }

    var runtimeGuidance: HomeRuntimeGuidance? {
        if !usesLinkEmulation && runtimeActivity.linkPhase != nil {
            return HomeRuntimeGuidance(severity: .info, message: "Restart the OpenXR app to switch from Link to OXRSys.")
        }
        return runtimeActivity.guidance(hasLaunchedApp: activeLaunchedAppID != nil, usingLinkEmulation: usesLinkEmulation)
    }

    var displayedMacNetworkAddresses: [MacNetworkAddress] {
        mainTransportSelection == .avpUsb ? avpUsbHostAddresses : macNetworkAddresses
    }

    var hasAvpUsbEthernetAddress: Bool {
        avpUsbHostAddresses.contains { $0.isLinkLocal || $0.kind == .ethernet }
    }

    var canRestoreQuestUsbMode: Bool {
        !usesLinkEmulation && !isUsbNetworkSetupInProgress && !isUsbSetupInProgress && activeUsableQuestSerial() != nil
    }

    private var isDetectedUsbHeadsetMismatched: Bool {
        guard let detected = detectedUsbHeadset,
              activeHeadset != .custom else {
            return false
        }
        return detected.headset != activeHeadset
    }

    var mainTransportSelection: HomePrimaryTransport {
        if avpUsbLink.isSelected && serverConfig.transport == .wifi && activeHeadset.supportsAvpUsb {
            return .avpUsb
        }
        switch serverConfig.transport {
        case .wifi:
            return .wifi
        case .usbAdb:
            return .usbAdb
        case .usbNcm:
            return .usbNetwork
        }
    }

    var effectiveTransport: EffectiveTransportKind {
        mainTransportSelection.effectiveTransportKind
    }

    var activeProfileKey: HeadsetProfileKey {
        HeadsetProfileKey(headset: activeHeadset, transport: effectiveTransport)
    }

    var isActiveProfileCustomized: Bool {
        profileStore.hasCustomOverride(for: activeHeadset, transport: effectiveTransport)
    }

    var activeProfileSummary: String {
        "\(activeHeadset.compactName) · \(effectiveTransport.displayName) \(isActiveProfileCustomized ? "custom" : "preset")"
    }

    var streamingHeadsetMismatch: RenderDeviceSetting? {
        guard runtimeActivity.state == .streaming,
              activeHeadset != .custom,
              let detected = HeadsetDetector.detect(
                  fromClientName: runtimeActivity.clientName,
                  deviceType: runtimeActivity.deviceType
              ),
              detected != serverConfig.renderDevice else {
            return nil
        }
        return detected
    }

    var isUsbAdbApplicableForDynamicResolution: Bool {
        !usesLinkEmulation && activeHeadset.supportsDynamicResolution
            && serverConfig.renderDevice.supportsDynamicResolution
            && mainTransportSelection == .usbAdb
    }

    var isQuestWifiBitrateCapApplicable: Bool {
        !usesLinkEmulation && serverConfig.renderDevice.hasQuestWifiBitrateCap
            && serverConfig.bitrateMbps > 100
            && mainTransportSelection == .wifi
    }

    var mainTransportReadiness: HomeTransportReadiness {
        if usesLinkEmulation {
            if linkHome != nil && (!usesLinkHome || isLinkHomeStopping) {
                return HomeTransportReadiness(
                    isReady: false,
                    message: hasRunningLinkApp ? "Link Home will stop when the app closes." : "Stopping Link Home…",
                    pillTitle: "Link Home",
                    tone: .configuring
                )
            }
            if usesLinkHome && linkHome == nil {
                return HomeTransportReadiness(
                    isReady: false,
                    message: linkHomeBusy
                        ? "Close the current Link app before starting Link Home."
                        : "Start Link Home now or launch an app to start it automatically.",
                    pillTitle: "Home stopped",
                    tone: .configuring
                )
            }
            if runtimeActivity.state == .streaming && runtimeActivity.transport != .linkUsb {
                return HomeTransportReadiness(
                    isReady: false,
                    message: "Restart the OpenXR app to switch to Link over USB.",
                    pillTitle: "Restart app",
                    tone: .configuring
                )
            }
            let phase = runtimeActivity.linkPhase
            if phase == .discoLaunching {
                return HomeTransportReadiness(
                    isReady: false,
                    message: RuntimeLinkPhase.discoLaunching.message,
                    pillTitle: "Waiting for video",
                    tone: .configuring
                )
            }
            if phase == .discoConnected {
                return HomeTransportReadiness(
                    isReady: false,
                    message: RuntimeLinkPhase.discoConnected.message,
                    pillTitle: "Video unavailable",
                    tone: .actionNeeded,
                    secondaryCaption: "For video, use OXRSys with USB ADB or USB Net and the OXRSys app on your Quest."
                )
            }
            if phase == .disco {
                return HomeTransportReadiness(
                    isReady: false,
                    message: RuntimeLinkPhase.disco.message,
                    pillTitle: "Video unavailable",
                    tone: .actionNeeded,
                    secondaryCaption: "Switch to OXRSys, select USB ADB or USB Net, restart the game and open the OXRSys app on your Quest."
                )
            }
            let connected = runtimeActivity.isStreamingVideo
            let hint: String?
            if phase == .ready {
                hint = "If no PC appears, this version of Quest Link may be unable to discover OXRSys over USB."
            } else if !connected && (phase == nil || phase == .waitingUsb) && serverConfig.transport == .usbNcm {
                hint = "If you used USB Net, unplug and reconnect the cable to restore Link."
            } else if !connected && (phase == nil || phase == .discoPairing) {
                hint = "Select OXRSys USB in Quest Link. Your Quest may remember this Mac for future sessions."
            } else {
                hint = nil
            }
            return HomeTransportReadiness(
                isReady: connected,
                message: phase?.message ?? (connected
                    ? "Connected to the Quest over USB."
                    : isLinkHomeRunning ? "Connect your Quest by USB and launch Link in the headset."
                    : "Connect your Quest by USB, start an OpenXR app on this Mac, then launch Link in the headset."),
                pillTitle: "Link USB · Experimental",
                tone: connected ? .ready : .configuring,
                secondaryCaption: hint
            )
        }
        let wifiReady = wifiStatus.isPoweredOn == true
        let wifiFallbackDetail = "USB cable disconnected — streaming falls back to Wi-Fi and will reconnect on USB automatically."
        let usbFallbackCaption = "Wi-Fi fallback & auto-reconnect active"

        switch mainTransportSelection {
        case .wifi:
            if wifiReady {
                return HomeTransportReadiness(
                    isReady: true,
                    message: wifiStatus.message,
                    pillTitle: "Ready",
                    tone: .ready
                )
            }
            return HomeTransportReadiness(
                isReady: false,
                message: wifiStatus.message,
                pillTitle: "Action needed",
                tone: .actionNeeded
            )

        case .usbAdb:
            if isUsbSetupInProgress {
                return HomeTransportReadiness(
                    isReady: wifiReady,
                    message: wifiReady
                        ? "Configuring USB ADB reverse... (Wi-Fi fallback active)"
                        : "Configuring USB ADB reverse...",
                    pillTitle: "Configuring",
                    tone: .configuring
                )
            }

            let activeSerial = activeUsableQuestSerial()
            let expectedPorts = Set(QuestUsbBridge.reversePorts)
            if let activeSerial, expectedPorts.isSubset(of: selectedQuestUsbReversePorts) {
                let ports = expectedPorts.sorted().map(String.init).joined(separator: ", ")
                return HomeTransportReadiness(
                    isReady: true,
                    message: "USB reverse ready for \(activeSerial) on \(ports).",
                    pillTitle: "Ready",
                    tone: .ready,
                    secondaryCaption: usbFallbackCaption
                )
            }

            let hasConnectedAndroidUsb = !questUsbDevices.isEmpty
                || (detectedUsbHeadset != nil && detectedUsbHeadset?.headset != .avp)

            if !hasConnectedAndroidUsb {
                if wifiReady {
                    return HomeTransportReadiness(
                        isReady: true,
                        message: wifiFallbackDetail,
                        pillTitle: "Wi-Fi fallback",
                        tone: .wifiFallback
                    )
                }
                return HomeTransportReadiness(
                    isReady: false,
                    message: "USB cable disconnected and Wi-Fi is unavailable. Connect a USB cable or turn on Wi-Fi.",
                    pillTitle: "Action needed",
                    tone: .actionNeeded
                )
            }

            if !adbStatus.isAvailable || !adbStatus.supportsReverse {
                if wifiReady {
                    return HomeTransportReadiness(
                        isReady: true,
                        message: "USB ADB unavailable — streaming falls back to Wi-Fi. \(adbStatus.message)",
                        pillTitle: "Wi-Fi fallback",
                        tone: .wifiFallback
                    )
                }
                return HomeTransportReadiness(
                    isReady: false,
                    message: adbStatus.message,
                    pillTitle: "Action needed",
                    tone: .actionNeeded
                )
            }

            guard activeSerial != nil else {
                let usableCount = questUsbDevices.filter(\.isUsable).count
                let detail = usableCount > 1
                    ? "Multiple USB headsets found; select one in Settings"
                    : "Authorize USB debugging on the headset"
                if wifiReady {
                    return HomeTransportReadiness(
                        isReady: true,
                        message: "\(detail) — streaming falls back to Wi-Fi and will reconnect on USB automatically.",
                        pillTitle: "Wi-Fi fallback",
                        tone: .wifiFallback
                    )
                }
                return HomeTransportReadiness(
                    isReady: false,
                    message: "\(detail) or turn on Wi-Fi.",
                    pillTitle: "Action needed",
                    tone: .actionNeeded
                )
            }

            let missingPorts = expectedPorts.subtracting(selectedQuestUsbReversePorts)
                .sorted()
                .map(String.init)
                .joined(separator: ", ")
            if wifiReady {
                return HomeTransportReadiness(
                    isReady: true,
                    message: "USB reverse missing port\(missingPorts.contains(",") ? "s" : "") \(missingPorts) — Wi-Fi fallback active.",
                    canConfigureUsb: true,
                    pillTitle: "Wi-Fi fallback",
                    tone: .wifiFallback
                )
            }
            return HomeTransportReadiness(
                isReady: false,
                message: "USB reverse missing port\(missingPorts.contains(",") ? "s" : "") \(missingPorts).",
                canConfigureUsb: true,
                pillTitle: "Action needed",
                tone: .actionNeeded
            )

        case .usbNetwork:
            if isUsbNetworkSetupInProgress {
                return HomeTransportReadiness(
                    isReady: wifiReady,
                    message: "Setting up the USB network. If macOS asks to allow the accessory, click Allow.",
                    pillTitle: "Configuring",
                    tone: .configuring
                )
            }
            if usbNetworkStatus.isReady {
                return HomeTransportReadiness(
                    isReady: true,
                    message: usbNetworkStatus.message,
                    pillTitle: "Ready",
                    tone: .ready,
                    secondaryCaption: usbFallbackCaption
                )
            }

            let hasConnectedAndroidUsb = !questUsbDevices.isEmpty
                || usbNetworkStatus.interfaceName != nil
                || (detectedUsbHeadset != nil && detectedUsbHeadset?.headset != .avp)

            if !hasConnectedAndroidUsb {
                if wifiReady {
                    return HomeTransportReadiness(
                        isReady: true,
                        message: wifiFallbackDetail,
                        pillTitle: "Wi-Fi fallback",
                        tone: .wifiFallback
                    )
                }
                return HomeTransportReadiness(
                    isReady: false,
                    message: "USB cable disconnected and Wi-Fi is unavailable. Connect a USB cable or turn on Wi-Fi.",
                    pillTitle: "Action needed",
                    tone: .actionNeeded
                )
            }

            if wifiReady {
                return HomeTransportReadiness(
                    isReady: true,
                    message: "\(usbNetworkStatus.message) Streaming falls back to Wi-Fi until USB Network is ready.",
                    canConfigureUsb: true,
                    pillTitle: "Wi-Fi fallback",
                    tone: .wifiFallback
                )
            }
            return HomeTransportReadiness(
                isReady: false,
                message: usbNetworkStatus.message,
                canConfigureUsb: true,
                pillTitle: "Action needed",
                tone: .actionNeeded
            )

        case .avpUsb:
            if avpUsbLink.isTesting {
                return HomeTransportReadiness(
                    isReady: wifiReady,
                    message: avpUsbLink.status.message,
                    pillTitle: "Testing",
                    tone: .configuring
                )
            }
            if avpUsbStatus.isVisionProStreaming {
                return HomeTransportReadiness(
                    isReady: true,
                    message: avpUsbLink.status.message,
                    pillTitle: "Ready",
                    tone: .ready,
                    secondaryCaption: usbFallbackCaption
                )
            }
            if avpUsbLink.status.isReachable || isAvpUsbInterfaceDetected {
                return HomeTransportReadiness(
                    isReady: true,
                    message: avpUsbLink.status.message,
                    pillTitle: avpUsbLink.status.isReachable ? "USB link reachable" : "USB detected",
                    tone: .ready,
                    secondaryCaption: usbFallbackCaption
                )
            }
            if wifiReady {
                return HomeTransportReadiness(
                    isReady: true,
                    message: wifiFallbackDetail,
                    pillTitle: "Wi-Fi fallback",
                    tone: .wifiFallback
                )
            }
            return HomeTransportReadiness(
                isReady: false,
                message: avpUsbLink.status.message,
                pillTitle: "Action needed",
                tone: .actionNeeded
            )
        }
    }

    /// Vision Pro streaming comes from the runtime's session status; a ping only proves the USB link is reachable.
    /// Streaming and USB link health are reported separately.
    var avpUsbStatus: AVPUSBStatus {
        AVPUSBStatus.resolve(
            isTesting: avpUsbLink.isTesting,
            linkStatus: avpUsbLink.status,
            runtimeActivity: runtimeActivity
        )
    }

    var latestRuntimeStats: HomeRuntimeStreamingStats? {
        runtimeStatsHistory.last
    }

    private var effectiveCustomAdbPath: String? {
        guard adbMode == .custom else {
            return nil
        }
        let trimmed = customAdbPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var adbSelectionIdentity: String {
        let path = adbMode == .custom
            ? customAdbPath.trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        return "\(adbMode.rawValue)|\(path)"
    }

    // NSAlert construction makes a synchronous IconServices XPC call; on hosts where
    // iconservicesagent is unavailable (headless CI) that blocks launch past the XCTest
    // attach timeout. The guidance is for people, so skip it when hosting tests.
    private static let isHostingTests =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
        ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil

    func presentRuntimeSetupGuidanceIfNeeded() {
        refreshRuntimeStatus()
        guard !Self.isHostingTests,
              !hasPresentedRuntimeSetupGuidanceThisLaunch,
              !isSelectedRuntimeRegistered else {
            return
        }
        hasPresentedRuntimeSetupGuidanceThisLaunch = true
        selectedTab = .settings
        isRuntimeSetupGuidancePresented = true
    }

    func dismissRuntimeSetupGuidance() {
        isRuntimeSetupGuidancePresented = false
    }

    func registerRuntimeFromGuidance() {
        isRuntimeSetupGuidancePresented = false
        selectedTab = .settings
        registerRuntime()
    }

    func chooseRuntimeManifestFromGuidance() {
        isRuntimeSetupGuidancePresented = false
        selectedTab = .settings
        chooseRuntimeManifest()
        if canRegisterSelectedRuntime {
            registerRuntime()
        }
    }

    func loadAll() {
        loadConfigFromDisk()
        refreshRuntimeStatus()
        refreshRuntimeActivity()
        reloadLauncherApps()
        refreshTransportHealth(force: true)
    }

    func performStartupLoad() {
        loadConfigFromDisk()
        refreshRuntimeStatus()
        refreshRuntimeActivity()
        reloadLauncherApps()
        configureUsbOnStartupIfNeeded()
        refreshTransportHealth(force: true)
        if mainTransportSelection == .avpUsb {
            testAvpUsbConnection()
        }
    }

    func configureUsbOnStartupIfNeeded() {
        guard !usesLinkEmulation else { return }
        switch serverConfig.transport {
        case .usbAdb:
            startUsbTransportSetup(
                requireSelectedDevice: false,
                suppressFailureAlert: true,
                adoptDiscoveredDeviceAsManualOverride: true
            )
        case .usbNcm:
            startUsbNetworkSetup(
                allowFallbackToUsbAdb: false,
                suppressFailureAlert: true,
                adoptDiscoveredDeviceAsManualOverride: true,
                isAutomatic: true
            )
        case .wifi:
            break
        }
    }

    private func nextUsbRequestIdentifier() -> Int {
        nextUsbRequestID += 1
        return nextUsbRequestID
    }

    private func invalidateUsbRequests() {
        let requestID = nextUsbRequestIdentifier()
        latestUsbRefreshRequestID = requestID
        latestUsbSetupRequestID = requestID
        isUsbRefreshInProgress = false
        isUsbSetupInProgress = false
    }

    private func invalidateUsbNetworkRequests() {
        latestUsbNetworkRequestID = nextUsbRequestIdentifier()
        isUsbNetworkSetupInProgress = false
    }

    private func resetUsbReverseBackoff() {
        usbReverseBackoff.reset()
        usbReverseAutoRetryMessage = nil
    }

    private func resetUsbNetworkBackoff() {
        usbNetworkBackoff.reset()
        usbNetworkAutoRetryMessage = nil
    }

    private func resetAutoRestoreBackoffState() {
        usbReverseAutoSerial = nil
        usbNetworkAutoSerial = nil
        resetUsbReverseBackoff()
        resetUsbNetworkBackoff()
    }

    private static func statusWithAutoRetryCountdown(_ baseMessage: String, remainingSeconds: Int) -> String {
        let trimmed = baseMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = "Retrying automatically in \(remainingSeconds) s."
        return trimmed.isEmpty ? suffix : "\(trimmed) \(suffix)"
    }

    private func clearDetachedUsbState() {
        acknowledgedUsbIdentity = nil
        manualTransportOverrideUsbIdentity = nil
        ncmFallbackUsbIdentity = nil
        autoConfiguredUsbSignature = nil
        isUsbNetworkAutoRestoreSuppressed = false
        resetAutoRestoreBackoffState()
    }

    private func invalidatePendingTransportWorkForContextChange() {
        invalidateUsbRequests()
        invalidateUsbNetworkRequests()
        avpUsbLink.cancelPendingTest()
        autoConfiguredUsbSignature = nil
        isUsbNetworkAutoRestoreSuppressed = false
        resetAutoRestoreBackoffState()
    }

    private func invalidatePendingProtocolWork() {
        invalidatePendingTransportWorkForContextChange()
        latestAdbDetectRequestID += 1
        latestNetworkProbeRequestID += 1
        isNetworkProbeInProgress = false
        isAdbInstallGuidancePresented = false
        lastTransportHealthRefreshDate = .distantPast
    }

    private static func normalizedUsbSerial(_ serial: String?) -> String? {
        guard let trimmed = serial?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func activeUsableQuestSerial() -> String? {
        let usable = questUsbDevices.filter(\.isUsable)
        if let selectedQuestUsbSerial,
           usable.contains(where: { $0.serial == selectedQuestUsbSerial }) {
            return selectedQuestUsbSerial
        }
        return usable.count == 1 ? usable.first?.serial : nil
    }

    private func currentAttachedUsbIdentity(detected: DetectedUsbHeadset? = nil) -> AttachedUsbIdentity? {
        let resolvedDetected = detected ?? detectedUsbHeadset ?? HeadsetDetector.detect(
            adbDevices: questUsbDevices,
            selectedSerial: selectedQuestUsbSerial,
            passiveUsbDevices: passiveUsbDescriptors,
            avpUsbDetected: isAvpUsbInterfaceDetected
        )
        if let resolvedDetected {
            return AttachedUsbIdentity(
                headset: resolvedDetected.headset,
                serial: Self.normalizedUsbSerial(resolvedDetected.serial ?? activeUsableQuestSerial())
            )
        }
        if let activeSerial = Self.normalizedUsbSerial(activeUsableQuestSerial()) {
            return AttachedUsbIdentity(headset: nil, serial: activeSerial)
        }
        if let firstSerial = Self.normalizedUsbSerial(questUsbDevices.first?.serial) {
            return AttachedUsbIdentity(headset: nil, serial: firstSerial)
        }
        return nil
    }

    private func refreshTrackedUsbIdentity(
        _ tracked: inout AttachedUsbIdentity?,
        matching current: AttachedUsbIdentity
    ) -> Bool {
        guard let existing = tracked, existing.matches(current) else {
            return false
        }
        let upgradedHeadset = existing.headset ?? current.headset
        let upgradedSerial = existing.serial ?? current.serial
        if upgradedHeadset != existing.headset || upgradedSerial != existing.serial {
            tracked = AttachedUsbIdentity(headset: upgradedHeadset, serial: upgradedSerial)
        }
        return true
    }

    private func resetUsbStateForAdbSourceChange() {
        latestAdbDetectRequestID += 1
        invalidateUsbRequests()
        invalidateUsbNetworkRequests()
        autoConfiguredUsbSignature = nil
        ncmFallbackUsbIdentity = nil
        isUsbNetworkAutoRestoreSuppressed = false
        questUsbDevices = []
        selectedQuestUsbSerial = nil
        selectedQuestUsbReversePorts = []
        resetAutoRestoreBackoffState()
        adbStatus = adbMode == .custom && effectiveCustomAdbPath == nil ? .emptyCustomPath : .unknown
        questUsbStatus = adbStatus.message
    }

    func loadConfigFromDisk(adoptExternalTomlIntoProfiles: Bool = false) {
        configAutosaveTask?.cancel()
        let previousHeadset = activeHeadset
        let previousTransport = serverConfig.transport
        do {
            let configExists = fileManager.fileExists(atPath: configFilePath)
            if configExists {
                currentConfigText = try String(contentsOfFile: configFilePath, encoding: .utf8)
                lastKnownConfigModificationDate = configModificationDate()
            } else {
                currentConfigText = OXRSysServerConfig.defaultText
                lastKnownConfigModificationDate = nil
            }
            let diskConfig = OXRSysServerConfig.parse(from: currentConfigText)
            if diskConfig.streamingProtocol != serverConfig.streamingProtocol {
                invalidatePendingProtocolWork()
            }
            serverConfig = diskConfig
            syncTransportSelectionWithConfig()

            if adoptExternalTomlIntoProfiles {
                let targetHeadset = diskConfig.renderDevice
                let transportChanged = diskConfig.transport != previousTransport
                let headsetChanged = targetHeadset != previousHeadset
                if headsetChanged || transportChanged {
                    invalidatePendingTransportWorkForContextChange()
                }
                activeHeadset = targetHeadset
                profileStore.activeHeadset = activeHeadset
                profileStore.setCustomDimensions(
                    width: diskConfig.customRenderWidth,
                    height: diskConfig.customRenderHeight
                )
                resetTransportToWifiIfUnsupported(for: activeHeadset)
                if let currentIdentity = currentAttachedUsbIdentity() {
                    if headsetChanged || transportChanged {
                        if !refreshTrackedUsbIdentity(&acknowledgedUsbIdentity, matching: currentIdentity) {
                            acknowledgedUsbIdentity = currentIdentity
                        }
                    }
                    if transportChanged {
                        if !refreshTrackedUsbIdentity(&manualTransportOverrideUsbIdentity, matching: currentIdentity) {
                            manualTransportOverrideUsbIdentity = currentIdentity
                        }
                    }
                }
                if transportChanged && serverConfig.transport == .usbNcm {
                    ncmFallbackUsbIdentity = nil
                    isUsbNetworkAutoRestoreSuppressed = false
                    resetUsbNetworkBackoff()
                } else if transportChanged && serverConfig.transport == .usbAdb {
                    resetUsbReverseBackoff()
                }
                profileStore.setOverride(
                    HeadsetProfileSettings.extract(from: serverConfig),
                    for: activeHeadset,
                    transport: effectiveTransport
                )
                materializeActiveProfile(persist: false)
                saveProfileStoreIfPossible()
                return
            }

            if let loadedStore = HeadsetProfilePersistence.load(from: profilesFilePath) {
                let targetHeadset = loadedStore.activeHeadset
                if targetHeadset != previousHeadset || diskConfig.transport != previousTransport {
                    invalidatePendingTransportWorkForContextChange()
                }
                profileStore = loadedStore
                activeHeadset = targetHeadset
                serverConfig.renderDevice = activeHeadset
                serverConfig.customRenderWidth = loadedStore.customRenderWidth
                serverConfig.customRenderHeight = loadedStore.customRenderHeight
                resetTransportToWifiIfUnsupported(for: activeHeadset)
                materializeActiveProfile(persist: false)
                if configExists && diskConfig.appAlphaBlendPassthrough != serverConfig.appAlphaBlendPassthrough {
                    saveStructuredConfig(statusMessage: statusMessage)
                }
            } else if configExists {
                let targetHeadset = diskConfig.renderDevice
                if targetHeadset != previousHeadset || diskConfig.transport != previousTransport {
                    invalidatePendingTransportWorkForContextChange()
                }
                activeHeadset = targetHeadset
                var seededStore = HeadsetProfileStore(
                    activeHeadset: activeHeadset,
                    customRenderWidth: diskConfig.customRenderWidth,
                    customRenderHeight: diskConfig.customRenderHeight
                )
                resetTransportToWifiIfUnsupported(for: activeHeadset)
                seededStore.setOverride(
                    HeadsetProfileSettings.extract(from: serverConfig),
                    for: activeHeadset,
                    transport: effectiveTransport
                )
                profileStore = seededStore
                materializeActiveProfile(persist: false)
                if diskConfig.appAlphaBlendPassthrough != serverConfig.appAlphaBlendPassthrough {
                    saveStructuredConfig(statusMessage: statusMessage)
                }
            } else {
                let targetHeadset: RenderDeviceSetting = .quest3
                if targetHeadset != previousHeadset || diskConfig.transport != previousTransport {
                    invalidatePendingTransportWorkForContextChange()
                }
                activeHeadset = targetHeadset
                profileStore = HeadsetProfileStore(activeHeadset: .quest3)
                serverConfig.renderDevice = .quest3
                serverConfig.customRenderWidth = profileStore.customRenderWidth
                serverConfig.customRenderHeight = profileStore.customRenderHeight
                resetTransportToWifiIfUnsupported(for: activeHeadset)
                materializeActiveProfile(persist: false)
            }
        } catch {
            errorMessage = "Failed to load config: \(error.localizedDescription)"
        }
    }

    private func resetTransportToWifiIfUnsupported(for headset: RenderDeviceSetting) {
        if !headset.supportsAvpUsb && avpUsbLink.isSelected {
            avpUsbLink.cancelPendingTest()
            avpUsbLink.setSelected(false)
        }
        guard !headset.allowedPrimaryTransports.contains(mainTransportSelection) else {
            return
        }
        invalidateUsbRequests()
        invalidateUsbNetworkRequests()
        avpUsbLink.cancelPendingTest()
        avpUsbLink.setSelected(false)
        serverConfig.transport = .wifi
    }

    private func materializeActiveProfile(persist: Bool, statusMessage message: String? = nil) {
        let resolved = profileStore.resolvedSettings(for: activeHeadset, transport: effectiveTransport)
        serverConfig.renderDevice = activeHeadset
        serverConfig.customRenderWidth = profileStore.customRenderWidth
        serverConfig.customRenderHeight = profileStore.customRenderHeight
        resolved.apply(to: &serverConfig)
        lastMaterializedProfileKey = activeProfileKey
        if persist {
            saveStructuredConfig(statusMessage: message ?? "Saved runtime configuration.")
        }
    }

    private func reconcileActiveProfileForCurrentTransport(persist: Bool) {
        let currentKey = activeProfileKey
        guard currentKey != lastMaterializedProfileKey else {
            return
        }
        materializeActiveProfile(persist: persist)
    }

    private func saveProfileStoreIfPossible() {
        do {
            try HeadsetProfilePersistence.save(profileStore, to: profilesFilePath)
        } catch {
            errorMessage = "Failed to save headset profiles: \(error.localizedDescription)"
        }
    }

    private func syncTransportSelectionWithConfig() {
        if serverConfig.transport != .wifi, avpUsbLink.isSelected {
            avpUsbLink.cancelPendingTest()
            avpUsbLink.setSelected(false)
        }
    }

    func saveStructuredConfig(statusMessage message: String = "Saved runtime configuration.") {
        do {
            let directory = (configFilePath as NSString).deletingLastPathComponent
            try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
            let text = serverConfig.merged(into: currentConfigText)
            try text.write(toFile: configFilePath, atomically: true, encoding: .utf8)
            currentConfigText = text
            lastKnownConfigModificationDate = configModificationDate()
            try HeadsetProfilePersistence.save(profileStore, to: profilesFilePath)
            statusMessage = message
        } catch {
            errorMessage = "Failed to save config: \(error.localizedDescription)"
        }
    }

    func selectHeadset(_ headset: RenderDeviceSetting, statusMessage customMessage: String? = nil) {
        configAutosaveTask?.cancel()
        if headset != activeHeadset {
            invalidatePendingTransportWorkForContextChange()
        }
        isUsbNetworkAutoRestoreSuppressed = false
        resetAutoRestoreBackoffState()
        activeHeadset = headset
        profileStore.activeHeadset = headset
        serverConfig.renderDevice = headset
        resetTransportToWifiIfUnsupported(for: headset)
        if let currentIdentity = currentAttachedUsbIdentity() {
            if !refreshTrackedUsbIdentity(&acknowledgedUsbIdentity, matching: currentIdentity) {
                acknowledgedUsbIdentity = currentIdentity
            }
        }
        let transportName = usesLinkEmulation ? "Link USB" : effectiveTransport.displayName
        let message = customMessage ?? "Selected \(headset.shortName) (\(transportName))."
        materializeActiveProfile(persist: true, statusMessage: message)
    }

    func updateCustomRenderDimensions(width: Int, height: Int) {
        configAutosaveTask?.cancel()
        profileStore.setCustomDimensions(width: width, height: height)
        serverConfig.customRenderWidth = profileStore.customRenderWidth
        serverConfig.customRenderHeight = profileStore.customRenderHeight
        saveStructuredConfig(
            statusMessage: "Updated custom resolution to \(serverConfig.customRenderWidth)×\(serverConfig.customRenderHeight) per eye."
        )
    }

    func updateGlobalConfig(_ update: (inout OXRSysServerConfig) -> Void) {
        update(&serverConfig)
        serverConfig.clampScaleInvariants()
        scheduleStructuredConfigAutosave()
    }

    func updateStreamingConfig(_ update: (inout OXRSysServerConfig) -> Void) {
        let previousRenderDevice = serverConfig.renderDevice
        update(&serverConfig)
        serverConfig.clampScaleInvariants()
        if serverConfig.renderDevice != previousRenderDevice {
            selectHeadset(serverConfig.renderDevice)
            return
        }
        if activeHeadset.supportsQuestPassthrough {
            serverConfig.appAlphaBlendPassthrough = serverConfig.passthroughEnabled
        } else {
            serverConfig.passthroughEnabled = false
            serverConfig.appAlphaBlendPassthrough = false
        }
        profileStore.setCustomDimensions(
            width: serverConfig.customRenderWidth,
            height: serverConfig.customRenderHeight
        )
        profileStore.setOverride(
            HeadsetProfileSettings.extract(from: serverConfig),
            for: activeHeadset,
            transport: effectiveTransport
        )
        lastMaterializedProfileKey = activeProfileKey
        scheduleStructuredConfigAutosave()
    }

    func scheduleStructuredConfigAutosave() {
        configAutosaveTask?.cancel()
        configAutosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.saveStructuredConfig()
        }
    }

    func resetActiveHeadsetProfile() {
        configAutosaveTask?.cancel()
        profileStore.resetProfile(for: activeHeadset, transport: effectiveTransport)
        materializeActiveProfile(
            persist: true,
            statusMessage: "Reset \(activeHeadset.compactName) · \(effectiveTransport.displayName) profile to defaults."
        )
    }

    func resetStreamingConfigToDefaults() {
        configAutosaveTask?.cancel()
        if usesLinkEmulation {
            invalidatePendingProtocolWork()
        } else {
            invalidatePendingTransportWorkForContextChange()
        }
        ncmFallbackUsbIdentity = nil
        if let currentIdentity = currentAttachedUsbIdentity() {
            acknowledgedUsbIdentity = currentIdentity
            manualTransportOverrideUsbIdentity = currentIdentity
        } else {
            manualTransportOverrideUsbIdentity = nil
        }
        avpUsbLink.setSelected(false)
        serverConfig.streamingProtocol = .oxrsys
        serverConfig.transport = .wifi
        profileStore.resetProfile(for: activeHeadset, transport: effectiveTransport)
        materializeActiveProfile(persist: true, statusMessage: "Restored default streaming configuration.")
        refreshTransportHealth(force: true, adoptConnectedDeviceAsManualOverride: true)
    }

    func revealRuntimeLogsDirectory() {
        do {
            try fileManager.createDirectory(
                atPath: HomePaths.runtimeLogsDirectory,
                withIntermediateDirectories: true,
                attributes: nil
            )
            openFolderInFinder(HomePaths.runtimeLogsDirectory)
        } catch {
            errorMessage = "Failed to reveal runtime logs: \(error.localizedDescription)"
        }
    }

    func revealConfigFile() {
        do {
            if !fileManager.fileExists(atPath: configFilePath) {
                let directory = (configFilePath as NSString).deletingLastPathComponent
                try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
                let text = serverConfig.merged(into: currentConfigText)
                try text.write(toFile: configFilePath, atomically: true, encoding: .utf8)
                currentConfigText = text
                lastKnownConfigModificationDate = configModificationDate()
                statusMessage = "Created runtime configuration."
            }
            revealInFinder(configFilePath)
        } catch {
            errorMessage = "Failed to reveal config: \(error.localizedDescription)"
        }
    }

    func refreshMacNetworkAddresses() {
        startNetworkProbe(force: true, adoptConnectedDeviceAsManualOverride: false)
    }

    func refreshTransportHealth(
        force: Bool = false,
        adoptConnectedDeviceAsManualOverride: Bool = false
    ) {
        guard !usesLinkEmulation else { return }
        let now = currentDate()
        guard force || now.timeIntervalSince(lastTransportHealthRefreshDate) >= 5 else {
            return
        }
        lastTransportHealthRefreshDate = now
        startNetworkProbe(
            force: force || adoptConnectedDeviceAsManualOverride,
            adoptConnectedDeviceAsManualOverride: adoptConnectedDeviceAsManualOverride
        )
        if !isUsbSetupInProgress && !isUsbNetworkSetupInProgress {
            startUsbTransportRefresh(
                showCheckingStatus: force,
                force: force || adoptConnectedDeviceAsManualOverride,
                adoptConnectedDeviceAsManualOverride: adoptConnectedDeviceAsManualOverride
            )
        }
        if mainTransportSelection == .usbNetwork && !isUsbNetworkSetupInProgress {
            startUsbNetworkRefresh()
        }
        // AVP USB is not polled. While the link is reachable it is re-checked silently so a
        // dropped cable is noticed; otherwise tests run on address entry, tab selection,
        // the Test button and when a runtime session ends.
        if mainTransportSelection == .avpUsb && avpUsbLink.status.isReachable && !avpUsbLink.isTesting {
            avpUsbLink.test(silently: true)
        }
    }

    private func startNetworkProbe(
        force: Bool,
        adoptConnectedDeviceAsManualOverride: Bool
    ) {
        guard !usesLinkEmulation else { return }
        if isNetworkProbeInProgress && !force {
            return
        }
        latestNetworkProbeRequestID += 1
        let requestID = latestNetworkProbeRequestID
        isNetworkProbeInProgress = true
        let probeOperation = networkProbeOperation
        let addressesOperation = macNetworkAddressesOperation
        let avpAddressesOperation = avpHostAddressesOperation
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> NetworkProbeResult in
                let probe = probeOperation()
                let addresses = addressesOperation(probe.wifi.interfaceName)
                let avpHostAddresses = avpAddressesOperation(probe.wifi.interfaceName)
                return NetworkProbeResult(
                    wifi: probe.wifi,
                    avpUsbDetected: probe.avpUsbDetected,
                    addresses: addresses,
                    avpHostAddresses: avpHostAddresses
                )
            }.value

            guard let self, requestID == self.latestNetworkProbeRequestID else { return }
            self.isNetworkProbeInProgress = false
            let previousAvpUsbDetected = self.isAvpUsbInterfaceDetected
            self.wifiStatus = result.wifi
            self.isAvpUsbInterfaceDetected = result.avpUsbDetected
            if result.addresses != self.macNetworkAddresses {
                self.macNetworkAddresses = result.addresses
            }
            if result.avpHostAddresses != self.avpUsbHostAddresses {
                self.avpUsbHostAddresses = result.avpHostAddresses
            }
            if previousAvpUsbDetected != self.isAvpUsbInterfaceDetected {
                self.reconcileUsbDetection(
                    autoConfigureUsb: !adoptConnectedDeviceAsManualOverride,
                    adoptConnectedDeviceAsManualOverride: adoptConnectedDeviceAsManualOverride
                )
            }
        }
    }

    func applyDetectedUsbState(
        adbDevices: [QuestUsbDevice],
        selectedSerial: String? = nil,
        reversePorts: Set<Int> = [],
        adbStatus: HomeAdbStatus? = nil,
        passiveUsbDescriptors: [PassiveUsbDeviceDescriptor] = [],
        avpUsbDetected: Bool = false,
        usbNetworkStatus: QuestUsbNetworkStatus? = nil,
        autoConfigureUsb: Bool = true
    ) {
        let previousSerial = self.selectedQuestUsbSerial
        if let adbStatus {
            self.adbStatus = adbStatus
        }
        self.questUsbDevices = adbDevices
        if let selectedSerial {
            self.selectedQuestUsbSerial = selectedSerial
        } else {
            let usable = adbDevices.filter(\.isUsable)
            self.selectedQuestUsbSerial = usable.count == 1 ? usable.first?.serial : nil
        }
        if previousSerial != self.selectedQuestUsbSerial {
            invalidateUsbRequests()
            invalidateUsbNetworkRequests()
        }
        self.selectedQuestUsbReversePorts = reversePorts
        self.passiveUsbDescriptors = passiveUsbDescriptors
        self.isAvpUsbInterfaceDetected = avpUsbDetected
        if let usbNetworkStatus {
            self.usbNetworkStatus = usbNetworkStatus
        } else if adbDevices.isEmpty && passiveUsbDescriptors.isEmpty
            && (self.usbNetworkStatus.isReady || self.usbNetworkStatus.interfaceName != nil) {
            invalidateUsbNetworkRequests()
            self.usbNetworkStatus = QuestUsbNetworkStatus(
                interfaceName: nil,
                isReady: false,
                message: "No Quest is connected over USB."
            )
        }
        reconcileUsbDetection(autoConfigureUsb: autoConfigureUsb)
    }

    func reconcileUsbDetection(
        autoConfigureUsb: Bool,
        adoptConnectedDeviceAsManualOverride: Bool = false,
        reverseReadFailed: Bool = false
    ) {
        guard !usesLinkEmulation else { return }
        let detected = HeadsetDetector.detect(
            adbDevices: questUsbDevices,
            selectedSerial: selectedQuestUsbSerial,
            passiveUsbDevices: passiveUsbDescriptors,
            avpUsbDetected: isAvpUsbInterfaceDetected
        )
        detectedUsbHeadset = detected

        let activeUsableSerial = activeUsableQuestSerial()
        guard let currentUsbIdentity = currentAttachedUsbIdentity(detected: detected) else {
            clearDetachedUsbState()
            reconcileActiveProfileForCurrentTransport(persist: false)
            return
        }

        let isAlreadyAcknowledged = refreshTrackedUsbIdentity(&acknowledgedUsbIdentity, matching: currentUsbIdentity)
        if !isAlreadyAcknowledged {
            acknowledgedUsbIdentity = currentUsbIdentity
            if let manual = manualTransportOverrideUsbIdentity, !manual.matches(currentUsbIdentity) {
                manualTransportOverrideUsbIdentity = nil
            }
            if let fallback = ncmFallbackUsbIdentity, !fallback.matches(currentUsbIdentity) {
                ncmFallbackUsbIdentity = nil
            }
            autoConfiguredUsbSignature = nil
            isUsbNetworkAutoRestoreSuppressed = false
        }

        if adoptConnectedDeviceAsManualOverride {
            if !refreshTrackedUsbIdentity(&manualTransportOverrideUsbIdentity, matching: currentUsbIdentity) {
                manualTransportOverrideUsbIdentity = currentUsbIdentity
            }
        }

        let hasManualTransportOverride = refreshTrackedUsbIdentity(
            &manualTransportOverrideUsbIdentity,
            matching: currentUsbIdentity
        )
        let hasNcmFallback = refreshTrackedUsbIdentity(
            &ncmFallbackUsbIdentity,
            matching: currentUsbIdentity
        )

        var autoDetectedHeadset = false
        if let detected,
           activeHeadset != .custom,
           !isAlreadyAcknowledged,
           !adoptConnectedDeviceAsManualOverride,
           activeHeadset != detected.headset {
            configAutosaveTask?.cancel()
            invalidatePendingTransportWorkForContextChange()
            activeHeadset = detected.headset
            profileStore.activeHeadset = detected.headset
            serverConfig.renderDevice = detected.headset
            resetTransportToWifiIfUnsupported(for: detected.headset)
            autoDetectedHeadset = true
        }

        var autoSelectedTransport: HomePrimaryTransport?
        if !hasManualTransportOverride,
           let preferredTransport = preferredUsbTransportForAttachedDevice(
               detected: detected,
               activeUsableSerial: activeUsableSerial,
               hasNcmFallback: hasNcmFallback
           ),
           mainTransportSelection != preferredTransport {
            configAutosaveTask?.cancel()
            invalidateUsbRequests()
            invalidateUsbNetworkRequests()
            avpUsbLink.cancelPendingTest()
            autoConfiguredUsbSignature = nil
            avpUsbLink.setSelected(preferredTransport == .avpUsb)
            serverConfig.transport = preferredTransport.configTransport
            autoSelectedTransport = preferredTransport
        }

        if autoDetectedHeadset || autoSelectedTransport != nil {
            let message: String
            if autoDetectedHeadset, let autoSelectedTransport {
                message = "Detected \(activeHeadset.shortName) via USB (\(autoSelectedTransport.displayName))."
            } else if autoDetectedHeadset {
                message = "Detected \(activeHeadset.shortName) via USB."
            } else if let autoSelectedTransport {
                message = "Selected \(autoSelectedTransport.displayName) for connected USB headset."
            } else {
                message = "Saved runtime configuration."
            }
            materializeActiveProfile(persist: true, statusMessage: message)
        } else {
            reconcileActiveProfileForCurrentTransport(persist: false)
        }

        if autoConfigureUsb {
            if autoSelectedTransport == .avpUsb || (!isAlreadyAcknowledged && mainTransportSelection == .avpUsb) {
                testAvpUsbConnection()
            }
            triggerAutoUsbSetupIfNeeded(
                reverseReadFailed: reverseReadFailed,
                isReattachToPersistedTransport: autoSelectedTransport == nil
            )
        }
    }

    private func preferredUsbTransportForAttachedDevice(
        detected: DetectedUsbHeadset?,
        activeUsableSerial: String?,
        hasNcmFallback: Bool
    ) -> HomePrimaryTransport? {
        if let detected,
           activeHeadset != .custom,
           detected.headset != activeHeadset {
            return nil
        }

        let rawPreferred: HomePrimaryTransport
        if detected?.headset == .avp {
            rawPreferred = .avpUsb
        } else if activeUsableSerial != nil {
            rawPreferred = detected?.headset.preferredUsbTransport ?? .usbAdb
        } else {
            return nil
        }

        let adjustedPreferred = (rawPreferred == .usbNetwork && hasNcmFallback) ? .usbAdb : rawPreferred
        guard activeHeadset.allowedPrimaryTransports.contains(adjustedPreferred) else {
            return nil
        }
        return adjustedPreferred
    }

    private func triggerAutoUsbSetupIfNeeded(
        reverseReadFailed: Bool = false,
        isReattachToPersistedTransport: Bool = false
    ) {
        guard !isUsbSetupInProgress,
              !isUsbNetworkSetupInProgress,
              !isDetectedUsbHeadsetMismatched,
              let activeSerial = activeUsableQuestSerial() else {
            return
        }

        let headsetTag = detectedUsbHeadset?.headset.rawValue ?? activeHeadset.rawValue
        switch mainTransportSelection {
        case .usbNetwork:
            guard !usbNetworkStatus.isReady,
                  !isUsbNetworkAutoRestoreSuppressed else {
                return
            }
            let signature = "\(headsetTag)|\(activeSerial)|\(HomePrimaryTransport.usbNetwork.rawValue)"
            guard autoConfiguredUsbSignature != signature else {
                return
            }
            if isReattachToPersistedTransport {
                if usbNetworkAutoSerial != activeSerial {
                    usbNetworkAutoSerial = activeSerial
                    resetUsbNetworkBackoff()
                }
                if let remaining = usbNetworkBackoff.remainingDelaySeconds(at: currentDate()) {
                    usbNetworkStatus.message = Self.statusWithAutoRetryCountdown(
                        usbNetworkAutoRetryMessage ?? usbNetworkStatus.message,
                        remainingSeconds: remaining
                    )
                    return
                }
                autoConfiguredUsbSignature = signature
                startUsbNetworkSetup(
                    allowFallbackToUsbAdb: false,
                    suppressFailureAlert: true,
                    isAutomatic: true
                )
            } else {
                autoConfiguredUsbSignature = signature
                startUsbNetworkSetup(allowFallbackToUsbAdb: true, suppressFailureAlert: true)
            }

        case .usbAdb:
            let expectedPorts = Set(QuestUsbBridge.reversePorts)
            guard !reverseReadFailed,
                  !expectedPorts.isSubset(of: selectedQuestUsbReversePorts),
                  adbStatus.supportsReverse else {
                return
            }
            let signature = "\(headsetTag)|\(activeSerial)|\(HomePrimaryTransport.usbAdb.rawValue)"
            guard autoConfiguredUsbSignature != signature else {
                return
            }
            if isReattachToPersistedTransport {
                if usbReverseAutoSerial != activeSerial {
                    usbReverseAutoSerial = activeSerial
                    resetUsbReverseBackoff()
                }
                if let remaining = usbReverseBackoff.remainingDelaySeconds(at: currentDate()) {
                    questUsbStatus = Self.statusWithAutoRetryCountdown(
                        usbReverseAutoRetryMessage ?? questUsbStatus,
                        remainingSeconds: remaining
                    )
                    return
                }
                autoConfiguredUsbSignature = signature
                startUsbTransportSetup(
                    requireSelectedDevice: false,
                    suppressFailureAlert: true,
                    isAutomatic: true
                )
            } else {
                autoConfiguredUsbSignature = signature
                startUsbTransportSetup(
                    requireSelectedDevice: false,
                    suppressFailureAlert: true
                )
            }

        case .wifi, .avpUsb:
            break
        }
    }

    func refreshQuestUsbDevices() {
        startUsbTransportRefresh(showCheckingStatus: true, force: true)
    }

    func configureQuestUsbReverse() {
        autoConfiguredUsbSignature = nil
        resetUsbReverseBackoff()
        startUsbTransportSetup(requireSelectedDevice: true, suppressFailureAlert: false)
    }

    func configureQuestUsbNetwork() {
        ncmFallbackUsbIdentity = nil
        isUsbNetworkAutoRestoreSuppressed = false
        resetUsbNetworkBackoff()
        startUsbNetworkSetup(allowFallbackToUsbAdb: true, suppressFailureAlert: false)
    }

    func configurePreferredUsbTransport() {
        autoConfiguredUsbSignature = nil
        switch mainTransportSelection {
        case .usbNetwork:
            configureQuestUsbNetwork()
        case .usbAdb:
            resetUsbReverseBackoff()
            startUsbTransportSetup(requireSelectedDevice: false, suppressFailureAlert: false)
        case .wifi, .avpUsb:
            break
        }
    }

    func restoreQuestUsbMode() {
        guard !usesLinkEmulation, !isUsbNetworkSetupInProgress, !isUsbSetupInProgress else {
            return
        }
        isUsbRefreshInProgress = false
        let requestID = nextUsbRequestIdentifier()
        latestUsbRefreshRequestID = requestID
        latestUsbNetworkRequestID = requestID
        isUsbNetworkSetupInProgress = true
        statusMessage = "Restoring the headset's default USB mode."

        let customPath = effectiveCustomAdbPath
        let requestedSerial = selectedQuestUsbSerial
        let restoreOperation = usbNetworkRestoreOperation
        Task { [weak self] in
            let errorText = await Task.detached(priority: .userInitiated) { () -> String? in
                restoreOperation(requestedSerial, customPath)
            }.value

            guard let self, requestID == self.latestUsbNetworkRequestID else { return }
            self.isUsbNetworkSetupInProgress = false
            if let errorText {
                self.errorMessage = "Failed to restore the default USB mode: \(errorText)"
            } else {
                // Leave the headset in its default USB mode until unplug/replug,
                // headset/serial change, or explicit USB Net setup.
                if let currentIdentity = self.currentAttachedUsbIdentity(),
                   !self.refreshTrackedUsbIdentity(&self.acknowledgedUsbIdentity, matching: currentIdentity) {
                    self.acknowledgedUsbIdentity = currentIdentity
                }
                self.isUsbNetworkAutoRestoreSuppressed = true
                self.statusMessage = "Restored the headset's default USB mode."
            }
            self.refreshTransportHealth(force: true)
        }
    }

    nonisolated private static func runUsbNetworkRestore(
        requestedSerial: String?,
        customAdbPath: String?
    ) -> String? {
        do {
            let serial = try Self.usableQuestSerial(requested: requestedSerial, customAdbPath: customAdbPath)
            try QuestUsbNetworkLink.restoreDefaultUsbMode(serial: serial, customAdbPath: customAdbPath)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func setStreamingProtocol(_ setting: StreamingProtocolSetting) {
        guard serverConfig.streamingProtocol != setting else { return }
        configAutosaveTask?.cancel()
        invalidatePendingProtocolWork()
        // Keep the user's OXRSys transport and profile while Link owns the USB connection.
        serverConfig.streamingProtocol = setting
        saveStructuredConfig(statusMessage: "The new protocol applies on the next OpenXR app launch.")
        if !usesLinkEmulation {
            refreshTransportHealth(force: true, adoptConnectedDeviceAsManualOverride: true)
            testAvpUsbConnection()
        }
    }

    func setMainTransportSelection(_ selection: HomePrimaryTransport) {
        guard !usesLinkEmulation else { return }
        let resolvedSelection = activeHeadset.allowedPrimaryTransports.contains(selection) ? selection : .wifi
        configAutosaveTask?.cancel()
        invalidateUsbRequests()
        invalidateUsbNetworkRequests()
        avpUsbLink.cancelPendingTest()
        autoConfiguredUsbSignature = nil

        if let currentIdentity = currentAttachedUsbIdentity() {
            if !refreshTrackedUsbIdentity(&acknowledgedUsbIdentity, matching: currentIdentity) {
                acknowledgedUsbIdentity = currentIdentity
            }
            if !refreshTrackedUsbIdentity(&manualTransportOverrideUsbIdentity, matching: currentIdentity) {
                manualTransportOverrideUsbIdentity = currentIdentity
            }
        } else {
            manualTransportOverrideUsbIdentity = nil
        }
        if resolvedSelection == .usbNetwork {
            ncmFallbackUsbIdentity = nil
            isUsbNetworkAutoRestoreSuppressed = false
            resetUsbNetworkBackoff()
        }
        if resolvedSelection == .usbAdb {
            resetUsbReverseBackoff()
        }

        avpUsbLink.setSelected(resolvedSelection == .avpUsb)
        serverConfig.transport = resolvedSelection.configTransport

        switch resolvedSelection {
        case .usbAdb:
            materializeActiveProfile(persist: true, statusMessage: "Selected USB ADB transport.")
            startUsbTransportSetup(
                requireSelectedDevice: false,
                suppressFailureAlert: wifiStatus.isPoweredOn == true,
                adoptDiscoveredDeviceAsManualOverride: true
            )
        case .usbNetwork:
            materializeActiveProfile(persist: true, statusMessage: "Selected USB Network transport.")
            startUsbNetworkSetup(
                allowFallbackToUsbAdb: true,
                suppressFailureAlert: wifiStatus.isPoweredOn == true,
                adoptDiscoveredDeviceAsManualOverride: true
            )
        case .wifi:
            materializeActiveProfile(persist: true, statusMessage: "Selected Wi-Fi transport.")
            refreshTransportHealth(force: true, adoptConnectedDeviceAsManualOverride: true)
        case .avpUsb:
            materializeActiveProfile(persist: true, statusMessage: "Selected AVP USB transport.")
            refreshTransportHealth(force: true, adoptConnectedDeviceAsManualOverride: true)
            testAvpUsbConnection()
        }
    }

    func setAvpUsbHostAddress(_ hostAddress: String) {
        avpUsbLink.setHostAddress(hostAddress)
        if !usesLinkEmulation && mainTransportSelection == .avpUsb {
            avpUsbLink.scheduleTestAfterAddressEntry()
        }
    }

    func testAvpUsbConnection() {
        guard !usesLinkEmulation, mainTransportSelection == .avpUsb else {
            return
        }
        avpUsbLink.test()
    }

    func setAdbMode(_ mode: HomeAdbMode) {
        guard adbMode != mode else {
            return
        }

        adbMode = mode
        defaults.set(mode.rawValue, forKey: adbModeKey)
        resetUsbStateForAdbSourceChange()
        if mode == .custom,
           customAdbPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statusMessage = "Detecting ADB executable..."
            detectCustomAdbExecutable(
                onlyIfEmpty: true,
                foundStatusMessage: "Using custom ADB executable.",
                notFoundStatusMessage: "Using custom ADB executable."
            )
            return
        }
        statusMessage = mode == .custom ? "Using custom ADB executable." : "Using internal ADB setup."
        refreshTransportHealth(force: true)
    }

    func setSelectedQuestUsbSerial(_ serial: String?) {
        let normalized = serial?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = normalized?.isEmpty == true ? nil : normalized
        guard selectedQuestUsbSerial != selected else {
            return
        }

        invalidateUsbRequests()
        invalidateUsbNetworkRequests()
        autoConfiguredUsbSignature = nil
        isUsbNetworkAutoRestoreSuppressed = false
        resetAutoRestoreBackoffState()
        selectedQuestUsbSerial = selected
        selectedQuestUsbReversePorts = []
        questUsbStatus = selected == nil ? "No Quest device selected." : "Checking USB reverse mappings..."
        refreshTransportHealth(force: true)
    }

    func setCustomAdbPathText(_ path: String) {
        if adbMode != .custom {
            adbMode = .custom
            defaults.set(HomeAdbMode.custom.rawValue, forKey: adbModeKey)
        }
        customAdbPath = path
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: customAdbPathKey)
        } else {
            defaults.set(trimmed, forKey: customAdbPathKey)
        }
        resetUsbStateForAdbSourceChange()
        questUsbStatus = trimmed.isEmpty ? HomeAdbStatus.emptyCustomPath.message : "Custom ADB path changed. Refresh USB devices to validate it."
    }

    func commitCustomAdbPath() {
        refreshTransportHealth(force: true)
    }

    func prefillCustomAdbPathFromDetectedExecutable() {
        adbMode = .custom
        defaults.set(HomeAdbMode.custom.rawValue, forKey: adbModeKey)
        resetUsbStateForAdbSourceChange()
        statusMessage = "Detecting ADB executable..."
        detectCustomAdbExecutable(
            onlyIfEmpty: false,
            foundStatusMessage: "Detected ADB executable.",
            notFoundStatusMessage: "No external ADB executable was detected."
        )
    }

    private func detectCustomAdbExecutable(
        onlyIfEmpty: Bool,
        foundStatusMessage: String,
        notFoundStatusMessage: String
    ) {
        latestAdbDetectRequestID += 1
        let requestID = latestAdbDetectRequestID
        let detectOperation = adbExecutableDetectOperation
        Task { [weak self] in
            let detectedPath = await Task.detached(priority: .userInitiated) { () -> String? in
                detectOperation()
            }.value

            guard let self,
                  requestID == self.latestAdbDetectRequestID,
                  self.adbMode == .custom else {
                return
            }
            if onlyIfEmpty, !self.customAdbPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            if let detectedPath {
                self.customAdbPath = detectedPath
                self.defaults.set(detectedPath, forKey: self.customAdbPathKey)
                self.resetUsbStateForAdbSourceChange()
                self.statusMessage = foundStatusMessage
            } else {
                self.statusMessage = notFoundStatusMessage
            }
            self.refreshTransportHealth(force: true)
        }
    }

    private func startUsbTransportRefresh(
        showCheckingStatus: Bool,
        force: Bool = false,
        adoptConnectedDeviceAsManualOverride: Bool = false
    ) {
        if usesLinkEmulation || isUsbSetupInProgress || isUsbNetworkSetupInProgress {
            return
        }
        if isUsbRefreshInProgress && !force {
            return
        }

        let requestID = nextUsbRequestIdentifier()
        latestUsbRefreshRequestID = requestID
        isUsbRefreshInProgress = true
        if showCheckingStatus {
            questUsbStatus = "Checking USB ADB devices..."
        }

        let mode = adbMode
        let customPath = effectiveCustomAdbPath
        let selectionIdentity = adbSelectionIdentity
        let requestedSerial = selectedQuestUsbSerial
        let passiveProbe = passiveUsbProbeOperation
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Self.collectUsbTransportRefresh(
                    adbMode: mode,
                    customAdbPath: customPath,
                    requestedSerial: requestedSerial,
                    passiveUsbProbe: passiveProbe
                )
            }.value

            guard let self else { return }
            guard requestID == self.latestUsbRefreshRequestID else { return }
            guard self.adbSelectionIdentity == selectionIdentity else {
                self.isUsbRefreshInProgress = false
                return
            }
            self.applyUsbTransportRefreshResult(
                result,
                adoptConnectedDeviceAsManualOverride: adoptConnectedDeviceAsManualOverride
            )
        }
    }

    nonisolated private static func collectUsbTransportRefresh(
        adbMode: HomeAdbMode,
        customAdbPath: String?,
        requestedSerial: String?,
        passiveUsbProbe: @Sendable () -> [PassiveUsbDeviceDescriptor]
    ) -> UsbTransportRefreshResult {
        let passiveUsbDescriptors = passiveUsbProbe()
        let adbStatus: HomeAdbStatus
        if adbMode == .custom, customAdbPath == nil {
            adbStatus = .emptyCustomPath
        } else {
            adbStatus = QuestUsbBridge.status(customPath: customAdbPath)
        }
        guard adbStatus.isAvailable else {
            return UsbTransportRefreshResult(
                adbStatus: adbStatus,
                devices: [],
                selectedSerial: nil,
                reversePorts: [],
                passiveUsbDescriptors: passiveUsbDescriptors,
                statusMessage: adbStatus.message,
                reverseReadErrorMessage: nil
            )
        }

        do {
            let devices = try QuestUsbBridge.devices(customAdbPath: customAdbPath)
            let usableDevices = devices.filter(\.isUsable)
            let selectedSerial: String?
            if let requestedSerial,
               usableDevices.contains(where: { $0.serial == requestedSerial }) {
                selectedSerial = requestedSerial
            } else if usableDevices.count == 1 {
                selectedSerial = usableDevices.first?.serial
            } else {
                selectedSerial = nil
            }

            var reversePorts: Set<Int> = []
            var reverseReadErrorMessage: String?
            if let selectedSerial {
                do {
                    reversePorts = try QuestUsbBridge.reverseMappings(
                        for: selectedSerial,
                        customAdbPath: customAdbPath
                    )
                } catch {
                    reverseReadErrorMessage = error.localizedDescription
                }
            }

            let statusMessage: String
            if devices.isEmpty {
                statusMessage = "No Quest device reported over USB debugging."
            } else if usableDevices.isEmpty {
                statusMessage = "USB debugging sees device(s), but none are authorized for reverse tunneling."
            } else if usableDevices.count > 1, selectedSerial == nil {
                statusMessage = "Multiple Quest devices found; select one before configuring USB."
            } else if let reverseReadErrorMessage {
                statusMessage = "Failed to read USB reverse mappings: \(reverseReadErrorMessage)"
            } else {
                statusMessage = Self.usbReverseRefreshMessage(
                    selectedSerial: selectedSerial,
                    reversePorts: reversePorts,
                    usableDeviceCount: usableDevices.count
                )
            }

            return UsbTransportRefreshResult(
                adbStatus: adbStatus,
                devices: devices,
                selectedSerial: selectedSerial,
                reversePorts: reversePorts,
                passiveUsbDescriptors: passiveUsbDescriptors,
                statusMessage: statusMessage,
                reverseReadErrorMessage: reverseReadErrorMessage
            )
        } catch {
            return UsbTransportRefreshResult(
                adbStatus: adbStatus,
                devices: [],
                selectedSerial: nil,
                reversePorts: [],
                passiveUsbDescriptors: passiveUsbDescriptors,
                statusMessage: "adb is unavailable or failed: \(error.localizedDescription)",
                reverseReadErrorMessage: nil
            )
        }
    }

    nonisolated static func usbReverseRefreshMessage(
        selectedSerial: String?,
        reversePorts: Set<Int>,
        usableDeviceCount: Int
    ) -> String {
        let portsText = reversePorts.sorted().map(String.init).joined(separator: ", ")
        if let selectedSerial, Set(QuestUsbBridge.reversePorts).isSubset(of: reversePorts) {
            return "USB reverse active for \(selectedSerial) on ports \(portsText)."
        }
        var message = "Ready to configure USB ADB reverse for \(usableDeviceCount) authorized device\(usableDeviceCount == 1 ? "" : "s")."
        if !reversePorts.isEmpty {
            message += " Active reverse ports: \(portsText)."
        }
        return message
    }

    private func applyUsbTransportRefreshResult(
        _ result: UsbTransportRefreshResult,
        adoptConnectedDeviceAsManualOverride: Bool
    ) {
        isUsbRefreshInProgress = false
        let previousSerial = selectedQuestUsbSerial
        let previousPorts = selectedQuestUsbReversePorts
        adbStatus = result.adbStatus
        questUsbDevices = result.devices
        selectedQuestUsbSerial = result.selectedSerial
        passiveUsbDescriptors = result.passiveUsbDescriptors

        if previousSerial != selectedQuestUsbSerial {
            invalidateUsbNetworkRequests()
        }

        if result.devices.isEmpty && result.passiveUsbDescriptors.isEmpty
            && (usbNetworkStatus.isReady || usbNetworkStatus.interfaceName != nil) {
            invalidateUsbNetworkRequests()
            usbNetworkStatus = QuestUsbNetworkStatus(
                interfaceName: nil,
                isReady: false,
                message: "No Quest is connected over USB."
            )
        }

        let canPreservePreviousPorts =
            result.reverseReadErrorMessage != nil &&
            result.selectedSerial == previousSerial &&
            result.selectedSerial != nil &&
            !previousPorts.isEmpty &&
            result.devices.contains(where: { $0.serial == previousSerial && $0.isUsable })

        if canPreservePreviousPorts {
            selectedQuestUsbReversePorts = previousPorts
            questUsbStatus = "Using previously verified USB reverse ports. Latest refresh failed: \(result.reverseReadErrorMessage ?? "unknown error")"
        } else {
            selectedQuestUsbReversePorts = result.reversePorts
            questUsbStatus = result.statusMessage
        }
        let reverseReadFailed = result.reverseReadErrorMessage != nil
        reconcileUsbDetection(
            autoConfigureUsb: true,
            adoptConnectedDeviceAsManualOverride: adoptConnectedDeviceAsManualOverride,
            reverseReadFailed: reverseReadFailed
        )
        restoreUsbReverseIfNeeded(reverseReadFailed: reverseReadFailed)
    }

    private func restoreUsbReverseIfNeeded(reverseReadFailed: Bool) {
        if selectedQuestUsbSerial != nil,
           !reverseReadFailed,
           Set(QuestUsbBridge.reversePorts).isSubset(of: selectedQuestUsbReversePorts) {
            resetUsbReverseBackoff()
            return
        }
        guard !isUsbSetupInProgress,
              !isUsbNetworkSetupInProgress,
              !isDetectedUsbHeadsetMismatched,
              adbStatus.supportsReverse,
              HomeUsbAutoSetup.shouldRestoreReverse(
                persistedTransport: serverConfig.transport,
                selectedTransport: mainTransportSelection,
                selectedSerial: selectedQuestUsbSerial,
                devices: questUsbDevices,
                reversePorts: selectedQuestUsbReversePorts,
                reverseReadFailed: reverseReadFailed
              ) else {
            return
        }
        if usbReverseAutoSerial != selectedQuestUsbSerial {
            usbReverseAutoSerial = selectedQuestUsbSerial
            resetUsbReverseBackoff()
        }
        if let remaining = usbReverseBackoff.remainingDelaySeconds(at: currentDate()) {
            questUsbStatus = Self.statusWithAutoRetryCountdown(
                usbReverseAutoRetryMessage ?? questUsbStatus,
                remainingSeconds: remaining
            )
            return
        }
        startUsbTransportSetup(requireSelectedDevice: true, suppressFailureAlert: true, isAutomatic: true)
    }

    private func startUsbNetworkRefresh() {
        let requestID = nextUsbRequestIdentifier()
        latestUsbNetworkRequestID = requestID
        let selectionIdentity = adbSelectionIdentity
        let expectedHeadset = activeHeadset
        let expectedSelection = mainTransportSelection
        let expectedSerial = selectedQuestUsbSerial
        let statusOperation = usbNetworkStatusOperation
        Task { [weak self] in
            let status = await Task.detached(priority: .utility) {
                statusOperation()
            }.value

            guard let self, requestID == self.latestUsbNetworkRequestID else { return }
            guard self.adbSelectionIdentity == selectionIdentity,
                  self.activeHeadset == expectedHeadset,
                  self.mainTransportSelection == expectedSelection,
                  self.selectedQuestUsbSerial == expectedSerial else { return }
            if (status.isReady || status.interfaceName != nil),
               self.questUsbDevices.isEmpty && self.passiveUsbDescriptors.isEmpty {
                return
            }
            self.usbNetworkStatus = status
            self.reconcileActiveProfileForCurrentTransport(persist: false)
            self.restoreUsbNetworkIfNeeded()
        }
    }

    private func restoreUsbNetworkIfNeeded() {
        if usbNetworkStatus.isReady {
            resetUsbNetworkBackoff()
            return
        }
        guard !isUsbNetworkAutoRestoreSuppressed,
              !isUsbNetworkSetupInProgress,
              !isUsbSetupInProgress,
              !isDetectedUsbHeadsetMismatched,
              HomeUsbAutoSetup.shouldRestoreUsbNetwork(
                persistedTransport: serverConfig.transport,
                selectedTransport: mainTransportSelection,
                status: usbNetworkStatus,
                selectedSerial: selectedQuestUsbSerial,
                devices: questUsbDevices
              ) else {
            return
        }
        if usbNetworkAutoSerial != selectedQuestUsbSerial {
            usbNetworkAutoSerial = selectedQuestUsbSerial
            resetUsbNetworkBackoff()
        }
        if let remaining = usbNetworkBackoff.remainingDelaySeconds(at: currentDate()) {
            usbNetworkStatus.message = Self.statusWithAutoRetryCountdown(
                usbNetworkAutoRetryMessage ?? usbNetworkStatus.message,
                remainingSeconds: remaining
            )
            return
        }
        startUsbNetworkSetup(allowFallbackToUsbAdb: false, suppressFailureAlert: true, isAutomatic: true)
    }

    nonisolated private static func runUsbNetworkSetupWithDevice(
        requestedSerial: String?,
        customAdbPath: String?
    ) -> UsbNetworkSetupExecutionResult {
        var discoveredDevices: [QuestUsbDevice] = []
        var resolvedSerial = requestedSerial
        do {
            let devices = try QuestUsbBridge.devices(customAdbPath: customAdbPath)
            discoveredDevices = devices
            let usableDevices = devices.filter(\.isUsable)
            let serial: String
            if let requestedSerial, usableDevices.contains(where: { $0.serial == requestedSerial }) {
                serial = requestedSerial
            } else if usableDevices.count == 1, let singleSerial = usableDevices.first?.serial {
                serial = singleSerial
            } else {
                throw QuestUsbNetworkError.noHeadset
            }
            resolvedSerial = serial
            let status = try QuestUsbNetworkLink.setUp(serial: serial, customAdbPath: customAdbPath)
            return UsbNetworkSetupExecutionResult(
                status: status,
                succeeded: true,
                devices: devices,
                resolvedSerial: serial
            )
        } catch {
            return UsbNetworkSetupExecutionResult(
                status: QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: error.localizedDescription),
                succeeded: false,
                devices: discoveredDevices,
                resolvedSerial: resolvedSerial
            )
        }
    }

    private func canFallbackFromUsbNetworkToUsbAdb() -> Bool {
        guard activeHeadset.supportsUsbAdb,
              activeHeadset.allowedPrimaryTransports.contains(.usbAdb) else {
            return false
        }
        return questUsbDevices.contains(where: \.isUsable)
    }

    private func fallbackFromUsbNetworkToUsbAdb() {
        if let currentIdentity = currentAttachedUsbIdentity() {
            ncmFallbackUsbIdentity = currentIdentity
            if let manual = manualTransportOverrideUsbIdentity, manual.matches(currentIdentity) {
                manualTransportOverrideUsbIdentity = nil
            }
        }
        let fallbackMessage = wifiStatus.isPoweredOn == false
            ? "USB Network unavailable — switched to USB ADB."
            : "USB Network unavailable — switched to USB ADB (Wi-Fi fallback active)."

        invalidateUsbRequests()
        avpUsbLink.cancelPendingTest()
        avpUsbLink.setSelected(false)
        serverConfig.transport = .usbAdb
        materializeActiveProfile(persist: true, statusMessage: fallbackMessage)

        if let activeSerial = activeUsableQuestSerial() {
            let headsetTag = detectedUsbHeadset?.headset.rawValue ?? activeHeadset.rawValue
            autoConfiguredUsbSignature = "\(headsetTag)|\(activeSerial)|\(HomePrimaryTransport.usbAdb.rawValue)"
        }
        startUsbTransportSetup(
            requireSelectedDevice: false,
            suppressFailureAlert: true,
            statusOverrideMessage: fallbackMessage
        )
    }

    private func startUsbNetworkSetup(
        allowFallbackToUsbAdb: Bool = true,
        suppressFailureAlert: Bool = false,
        adoptDiscoveredDeviceAsManualOverride: Bool = false,
        isAutomatic: Bool = false
    ) {
        guard !usesLinkEmulation, !isUsbNetworkSetupInProgress else {
            return
        }
        isUsbRefreshInProgress = false
        let requestID = nextUsbRequestIdentifier()
        latestUsbRefreshRequestID = requestID
        latestUsbNetworkRequestID = requestID
        isUsbNetworkSetupInProgress = true
        statusMessage = isAutomatic ? "Restoring the USB network after the headset reconnected." : "Setting up the USB network."

        let customPath = effectiveCustomAdbPath
        let selectionIdentity = adbSelectionIdentity
        let requestedSerial = selectedQuestUsbSerial
        let expectedHeadset = activeHeadset
        let expectedSelection = mainTransportSelection
        let deviceSetupOperation = usbNetworkSetupDeviceOperation
        let legacySetupOperation = usbNetworkSetupOperation
        Task { [weak self] in
            let executionResult = await Task.detached(priority: .userInitiated) { () -> UsbNetworkSetupExecutionResult in
                if let deviceSetupOperation {
                    return deviceSetupOperation(requestedSerial, customPath)
                }
                if let legacySetupOperation {
                    let (status, succeeded) = legacySetupOperation(requestedSerial, customPath)
                    return UsbNetworkSetupExecutionResult(
                        status: status,
                        succeeded: succeeded,
                        devices: [],
                        resolvedSerial: requestedSerial
                    )
                }
                return Self.runUsbNetworkSetupWithDevice(
                    requestedSerial: requestedSerial,
                    customAdbPath: customPath
                )
            }.value

            guard let self, requestID == self.latestUsbNetworkRequestID else { return }
            self.isUsbNetworkSetupInProgress = false
            guard self.adbSelectionIdentity == selectionIdentity,
                  self.activeHeadset == expectedHeadset,
                  self.mainTransportSelection == expectedSelection,
                  self.selectedQuestUsbSerial == requestedSerial else { return }

            if !executionResult.devices.isEmpty {
                self.questUsbDevices = executionResult.devices
            }
            if let resolvedSerial = executionResult.resolvedSerial,
               self.selectedQuestUsbSerial == nil {
                self.selectedQuestUsbSerial = resolvedSerial
            }
            if !executionResult.devices.isEmpty || executionResult.resolvedSerial != nil {
                self.detectedUsbHeadset = HeadsetDetector.detect(
                    adbDevices: self.questUsbDevices,
                    selectedSerial: self.selectedQuestUsbSerial,
                    passiveUsbDevices: self.passiveUsbDescriptors,
                    avpUsbDetected: self.isAvpUsbInterfaceDetected
                )
            }

            let status = executionResult.status
            let succeeded = executionResult.succeeded
            self.usbNetworkStatus = status
            if succeeded {
                self.resetUsbNetworkBackoff()
                let resolvedIdentity = self.currentAttachedUsbIdentity()
                    ?? Self.normalizedUsbSerial(executionResult.resolvedSerial).map {
                        AttachedUsbIdentity(headset: nil, serial: $0)
                    }
                if adoptDiscoveredDeviceAsManualOverride,
                   let currentIdentity = resolvedIdentity {
                    if !self.refreshTrackedUsbIdentity(&self.acknowledgedUsbIdentity, matching: currentIdentity) {
                        self.acknowledgedUsbIdentity = currentIdentity
                    }
                    if !self.refreshTrackedUsbIdentity(&self.manualTransportOverrideUsbIdentity, matching: currentIdentity) {
                        self.manualTransportOverrideUsbIdentity = currentIdentity
                    }
                }
                self.reconcileActiveProfileForCurrentTransport(persist: false)
                self.statusMessage = isAutomatic
                    ? "Restored the Quest USB network."
                    : "USB Network ready (Wi-Fi fallback & auto-reconnect active)."
                return
            }

            if isAutomatic {
                guard self.questUsbDevices.contains(where: \.isUsable)
                    || executionResult.resolvedSerial != nil else {
                    return
                }
                self.usbNetworkAutoSerial = self.selectedQuestUsbSerial ?? executionResult.resolvedSerial
                self.usbNetworkAutoRetryMessage = status.message
                let delay = self.usbNetworkBackoff.recordFailure(at: self.currentDate())
                self.usbNetworkStatus.message = Self.statusWithAutoRetryCountdown(
                    status.message,
                    remainingSeconds: Int(delay)
                )
                return
            }

            if allowFallbackToUsbAdb, self.canFallbackFromUsbNetworkToUsbAdb() {
                self.fallbackFromUsbNetworkToUsbAdb()
                return
            }

            if !suppressFailureAlert && self.wifiStatus.isPoweredOn != true {
                self.errorMessage = "Failed to set up the USB network: \(status.message)"
            }
        }
    }

    nonisolated private static func usableQuestSerial(requested: String?, customAdbPath: String?) throws -> String {
        let usableDevices = try QuestUsbBridge.devices(customAdbPath: customAdbPath).filter(\.isUsable)
        if let requested, usableDevices.contains(where: { $0.serial == requested }) {
            return requested
        }
        guard usableDevices.count == 1, let serial = usableDevices.first?.serial else {
            throw QuestUsbNetworkError.noHeadset
        }
        return serial
    }

    private func startUsbTransportSetup(
        requireSelectedDevice: Bool,
        suppressFailureAlert: Bool = false,
        statusOverrideMessage: String? = nil,
        adoptDiscoveredDeviceAsManualOverride: Bool = false,
        isAutomatic: Bool = false
    ) {
        guard !usesLinkEmulation, !isUsbSetupInProgress else {
            return
        }

        isUsbRefreshInProgress = false
        let requestID = nextUsbRequestIdentifier()
        latestUsbRefreshRequestID = requestID
        latestUsbSetupRequestID = requestID
        isUsbSetupInProgress = true
        questUsbStatus = "Configuring USB ADB reverse..."
        statusMessage = statusOverrideMessage ?? (isAutomatic
            ? "Restoring USB ADB reverse after the headset reconnected."
            : "Checking USB ADB transport.")

        let mode = adbMode
        let customPath = effectiveCustomAdbPath
        let selectionIdentity = adbSelectionIdentity
        let requestedSerial = selectedQuestUsbSerial
        let expectedHeadset = activeHeadset
        let expectedSelection = mainTransportSelection
        let passiveProbe = passiveUsbProbeOperation
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.collectUsbTransportSetup(
                    adbMode: mode,
                    customAdbPath: customPath,
                    requestedSerial: requestedSerial,
                    requireSelectedDevice: requireSelectedDevice,
                    passiveUsbProbe: passiveProbe
                )
            }.value

            guard let self else { return }
            guard requestID == self.latestUsbSetupRequestID else { return }
            guard self.adbSelectionIdentity == selectionIdentity,
                  self.activeHeadset == expectedHeadset,
                  self.mainTransportSelection == expectedSelection,
                  self.selectedQuestUsbSerial == requestedSerial else {
                self.isUsbSetupInProgress = false
                return
            }
            if isAutomatic {
                self.applyAutomaticUsbReverseResult(result)
            } else {
                self.applyUsbTransportSetupResult(
                    result,
                    suppressFailureAlert: suppressFailureAlert,
                    statusOverrideMessage: statusOverrideMessage,
                    adoptDiscoveredDeviceAsManualOverride: adoptDiscoveredDeviceAsManualOverride
                )
            }
        }
    }

    nonisolated private static func collectUsbTransportSetup(
        adbMode: HomeAdbMode,
        customAdbPath: String?,
        requestedSerial: String?,
        requireSelectedDevice: Bool,
        passiveUsbProbe: @Sendable () -> [PassiveUsbDeviceDescriptor]
    ) -> UsbTransportSetupResult {
        let passiveUsbDescriptors = passiveUsbProbe()
        let adbStatus: HomeAdbStatus
        if adbMode == .custom, customAdbPath == nil {
            adbStatus = .emptyCustomPath
        } else {
            adbStatus = QuestUsbBridge.status(customPath: customAdbPath)
        }
        guard adbStatus.isAvailable else {
            return UsbTransportSetupResult(
                outcome: .failed(
                    message: adbStatus.message,
                    showAdbInstallGuidance: adbMode == .internalAutomatic
                ),
                adbStatus: adbStatus,
                devices: [],
                selectedSerial: nil,
                reversePorts: [],
                passiveUsbDescriptors: passiveUsbDescriptors,
                statusMessage: adbStatus.message
            )
        }

        var discoveredDevices: [QuestUsbDevice] = []
        var resolvedSerial = requestedSerial
        do {
            let devices = try QuestUsbBridge.devices(customAdbPath: customAdbPath)
            discoveredDevices = devices
            let usableDevices = devices.filter(\.isUsable)
            let selectedSerial: String?
            if let requestedSerial,
               usableDevices.contains(where: { $0.serial == requestedSerial }) {
                selectedSerial = requestedSerial
            } else if !requireSelectedDevice, usableDevices.count == 1 {
                selectedSerial = usableDevices.first?.serial
            } else {
                selectedSerial = nil
            }
            resolvedSerial = selectedSerial

            guard let selectedSerial else {
                let message: String
                if devices.isEmpty {
                    message = "No Quest device reported over USB debugging."
                } else if usableDevices.isEmpty {
                    message = "USB debugging sees device(s), but none are authorized for reverse tunneling."
                } else if usableDevices.count > 1 {
                    message = "Multiple Quest devices found; select one before configuring USB."
                } else {
                    message = "Select an authorized Quest device before configuring USB."
                }
                return UsbTransportSetupResult(
                    outcome: .needsDeviceSelection,
                    adbStatus: adbStatus,
                    devices: devices,
                    selectedSerial: nil,
                    reversePorts: [],
                    passiveUsbDescriptors: passiveUsbDescriptors,
                    statusMessage: message
                )
            }

            let existingPorts = try QuestUsbBridge.reverseMappings(
                for: selectedSerial,
                customAdbPath: customAdbPath
            )
            let expectedPorts = Set(QuestUsbBridge.reversePorts)
            let configuredPorts = expectedPorts.isSubset(of: existingPorts)
                ? existingPorts
                : try QuestUsbBridge.configureReverse(
                    for: selectedSerial,
                    customAdbPath: customAdbPath
                )
            let portsText = configuredPorts.sorted().map(String.init).joined(separator: ", ")
            return UsbTransportSetupResult(
                outcome: .configured,
                adbStatus: adbStatus,
                devices: devices,
                selectedSerial: selectedSerial,
                reversePorts: configuredPorts,
                passiveUsbDescriptors: passiveUsbDescriptors,
                statusMessage: "Verified USB reverse for \(selectedSerial) on ports \(portsText)."
            )
        } catch {
            return UsbTransportSetupResult(
                outcome: .failed(
                    message: "Failed to configure USB reverse: \(error.localizedDescription)",
                    showAdbInstallGuidance: false
                ),
                adbStatus: adbStatus,
                devices: discoveredDevices,
                selectedSerial: resolvedSerial,
                reversePorts: [],
                passiveUsbDescriptors: passiveUsbDescriptors,
                statusMessage: "Failed to configure USB reverse: \(error.localizedDescription)"
            )
        }
    }

    private func applyUsbTransportSetupResult(
        _ result: UsbTransportSetupResult,
        suppressFailureAlert: Bool,
        statusOverrideMessage: String?,
        adoptDiscoveredDeviceAsManualOverride: Bool
    ) {
        isUsbSetupInProgress = false
        adbStatus = result.adbStatus
        questUsbDevices = result.devices
        selectedQuestUsbSerial = result.selectedSerial
        selectedQuestUsbReversePorts = result.reversePorts
        passiveUsbDescriptors = result.passiveUsbDescriptors
        questUsbStatus = result.statusMessage

        if result.devices.isEmpty && result.passiveUsbDescriptors.isEmpty
            && (usbNetworkStatus.isReady || usbNetworkStatus.interfaceName != nil) {
            invalidateUsbNetworkRequests()
            usbNetworkStatus = QuestUsbNetworkStatus(
                interfaceName: nil,
                isReady: false,
                message: "No Quest is connected over USB."
            )
        }

        let detected = HeadsetDetector.detect(
            adbDevices: questUsbDevices,
            selectedSerial: selectedQuestUsbSerial,
            passiveUsbDevices: passiveUsbDescriptors,
            avpUsbDetected: isAvpUsbInterfaceDetected
        )
        detectedUsbHeadset = detected

        if let currentIdentity = currentAttachedUsbIdentity(detected: detected) {
            if let manual = manualTransportOverrideUsbIdentity, !manual.matches(currentIdentity) {
                manualTransportOverrideUsbIdentity = nil
            }
            if let fallback = ncmFallbackUsbIdentity, !fallback.matches(currentIdentity) {
                ncmFallbackUsbIdentity = nil
            }
            if adoptDiscoveredDeviceAsManualOverride {
                if !refreshTrackedUsbIdentity(&acknowledgedUsbIdentity, matching: currentIdentity) {
                    acknowledgedUsbIdentity = currentIdentity
                }
                if !refreshTrackedUsbIdentity(&manualTransportOverrideUsbIdentity, matching: currentIdentity) {
                    manualTransportOverrideUsbIdentity = currentIdentity
                }
            }
        } else {
            clearDetachedUsbState()
        }

        switch result.outcome {
        case .configured:
            resetUsbReverseBackoff()
            reconcileActiveProfileForCurrentTransport(persist: false)
            statusMessage = statusOverrideMessage ?? "USB ADB ready (Wi-Fi fallback & auto-reconnect active)."
        case .needsDeviceSelection:
            if let statusOverrideMessage {
                statusMessage = statusOverrideMessage
            } else if result.devices.isEmpty && wifiStatus.isPoweredOn == true {
                statusMessage = "USB cable disconnected — Wi-Fi fallback active."
            } else {
                statusMessage = "Select a Quest device for USB ADB transport."
            }
        case let .failed(message, showAdbInstallGuidance):
            questUsbStatus = message
            if let statusOverrideMessage {
                statusMessage = statusOverrideMessage
            }
            if !suppressFailureAlert {
                errorMessage = message
                if showAdbInstallGuidance {
                    presentAdbInstallGuidance()
                }
            }
        }
    }

    /// Automatic restores never raise alerts: a failure only schedules the next attempt.
    private func applyAutomaticUsbReverseResult(_ result: UsbTransportSetupResult) {
        isUsbSetupInProgress = false
        adbStatus = result.adbStatus
        passiveUsbDescriptors = result.passiveUsbDescriptors

        switch result.outcome {
        case .configured:
            questUsbDevices = result.devices
            selectedQuestUsbSerial = result.selectedSerial
            selectedQuestUsbReversePorts = result.reversePorts
            questUsbStatus = result.statusMessage
            detectedUsbHeadset = HeadsetDetector.detect(
                adbDevices: questUsbDevices,
                selectedSerial: selectedQuestUsbSerial,
                passiveUsbDevices: passiveUsbDescriptors,
                avpUsbDetected: isAvpUsbInterfaceDetected
            )
            resetUsbReverseBackoff()
            reconcileActiveProfileForCurrentTransport(persist: false)
            statusMessage = "Restored Quest USB reverse."

        case .needsDeviceSelection:
            questUsbDevices = result.devices
            selectedQuestUsbSerial = result.selectedSerial
            selectedQuestUsbReversePorts = []
            if result.devices.isEmpty && result.passiveUsbDescriptors.isEmpty
                && (usbNetworkStatus.isReady || usbNetworkStatus.interfaceName != nil) {
                invalidateUsbNetworkRequests()
                usbNetworkStatus = QuestUsbNetworkStatus(
                    interfaceName: nil,
                    isReady: false,
                    message: "No Quest is connected over USB."
                )
            }
            let detected = HeadsetDetector.detect(
                adbDevices: questUsbDevices,
                selectedSerial: selectedQuestUsbSerial,
                passiveUsbDevices: passiveUsbDescriptors,
                avpUsbDetected: isAvpUsbInterfaceDetected
            )
            detectedUsbHeadset = detected
            if result.devices.isEmpty {
                if currentAttachedUsbIdentity(detected: detected) == nil {
                    clearDetachedUsbState()
                }
                questUsbStatus = result.statusMessage
                statusMessage = ""
            } else {
                usbReverseAutoSerial = result.selectedSerial ?? selectedQuestUsbSerial
                usbReverseAutoRetryMessage = result.statusMessage
                let delay = usbReverseBackoff.recordFailure(at: currentDate())
                questUsbStatus = Self.statusWithAutoRetryCountdown(result.statusMessage, remainingSeconds: Int(delay))
                statusMessage = ""
            }

        case .failed:
            usbReverseAutoSerial = result.selectedSerial ?? selectedQuestUsbSerial
            usbReverseAutoRetryMessage = result.statusMessage
            let delay = usbReverseBackoff.recordFailure(at: currentDate())
            questUsbStatus = Self.statusWithAutoRetryCountdown(result.statusMessage, remainingSeconds: Int(delay))
            statusMessage = ""
        }
    }

    func copyMacNetworkAddress(_ address: MacNetworkAddress) {
        MacPlatform.copyToPasteboard(address.address)
        statusMessage = "Copied \(address.address) to the clipboard."
    }

    func presentAdbInstallGuidance() {
        isAdbInstallGuidancePresented = true
    }

    func dismissAdbInstallGuidance() {
        isAdbInstallGuidancePresented = false
    }

    func openAdbInstallHelp() {
        MacPlatform.open(HomeAdbInstallGuidance.homebrewURL)
        dismissAdbInstallGuidance()
    }

    func chooseCustomAdbExecutable() {
        if let selected = chooseExecutableFile(prompt: "Choose ADB", startingAt: customAdbPath) {
            adbMode = .custom
            defaults.set(HomeAdbMode.custom.rawValue, forKey: adbModeKey)
            customAdbPath = selected
            defaults.set(selected, forKey: customAdbPathKey)
            resetUsbStateForAdbSourceChange()
            statusMessage = "Selected custom ADB executable."
            refreshTransportHealth(force: true)
        }
    }

    func resetToDisk() {
        loadConfigFromDisk(adoptExternalTomlIntoProfiles: true)
        statusMessage = "Reloaded configuration from disk."
    }

    func chooseRuntimeManifest() {
        if let selected = chooseJsonFile(startingAt: runtimeManifestPath) {
            runtimeManifestPath = selected
            defaults.set(selected, forKey: runtimeManifestPathKey)
            statusMessage = "Updated runtime manifest path."
        }
    }

    func refreshRuntimeStatus() {
        var status = RuntimeRegistrationStatus()
        status.activeRuntimeExists = activeRuntimeItemExists()
        if status.activeRuntimeExists {
            status.activeRuntimeTarget = destinationOfSymbolicLink(atPath: activeRuntimePath) ?? activeRuntimePath
        }
        runtimeStatus = status
    }

    func refreshRuntimeActivity() {
        let activity = HomeRuntimeActivity.read()
        let hadAvpSession = avpUsbStatus.isVisionProStreaming
        updateRuntimeStatsHistory(with: activity)
        runtimeActivity = activity
        if hadAvpSession, !avpUsbStatus.isVisionProStreaming {
            // The session ended: check whether the USB link itself is still up.
            testAvpUsbConnection()
        }
    }

    private func updateRuntimeStatsHistory(with activity: HomeRuntimeActivity) {
        guard activity.state == .streaming else {
            resetRuntimeStatsHistory()
            return
        }

        let identity = RuntimeStatsStreamIdentity(
            processID: activity.processID,
            transport: activity.transport,
            clientName: activity.clientName
        )
        if runtimeStatsStreamIdentity != identity {
            runtimeStatsStreamIdentity = identity
            runtimeStatsHistory.removeAll(keepingCapacity: true)
        }

        guard let stats = activity.streamingStats else {
            return
        }

        if let lastIndex = runtimeStatsHistory.indices.last,
           runtimeStatsHistory[lastIndex].sampleUnixMilliseconds == stats.sampleUnixMilliseconds {
            runtimeStatsHistory[lastIndex] = stats
            return
        }

        runtimeStatsHistory.append(stats)
        if runtimeStatsHistory.count > maxRuntimeStatsSamples {
            runtimeStatsHistory.removeFirst(runtimeStatsHistory.count - maxRuntimeStatsSamples)
        }
    }

    private func resetRuntimeStatsHistory() {
        runtimeStatsStreamIdentity = nil
        runtimeStatsHistory.removeAll(keepingCapacity: true)
    }

    func toggleRuntimeRegistration() {
        if isSelectedRuntimeRegistered {
            unregisterRuntime()
        } else {
            registerRuntime()
        }
    }

    func registerRuntime() {
        defaults.set(runtimeManifestPath, forKey: runtimeManifestPathKey)

        do {
            let wasRuntimeRegistered = activeRuntimeItemExists()
            try registerRuntimeManifest(runtimeManifestPath)
            refreshRuntimeStatus()
            statusMessage = wasRuntimeRegistered ? "Updated the OpenXR runtime registration." : "Registered the OpenXR runtime."
        } catch {
            errorMessage = "Failed to register runtime: \(error.localizedDescription)"
        }
    }

    func unregisterRuntime() {
        do {
            if activeRuntimeItemExists() {
                try fileManager.removeItem(atPath: activeRuntimePath)
            }
            _ = try? Shell.run("/bin/launchctl", ["unsetenv", "XR_RUNTIME_JSON"])
            _ = try? Shell.run("/bin/launchctl", ["unload", HomePaths.launchAgentPath])
            if fileManager.fileExists(atPath: HomePaths.launchAgentPath) {
                try fileManager.removeItem(atPath: HomePaths.launchAgentPath)
            }

            refreshRuntimeStatus()
            statusMessage = "Unregistered the OpenXR runtime."
        } catch {
            errorMessage = "Failed to unregister runtime: \(error.localizedDescription)"
        }
    }

    func reloadLauncherApps() {
        launcherStore = LauncherAppPersistence.load(from: HomePaths.launcherAppsPath)
        let automaticApps = launcherScanner.scan()
        launcherApps = LauncherAppPersistence.merge(automaticApps: automaticApps, store: launcherStore)

        if let selectedLogAppID,
           !launcherApps.contains(where: { $0.id == selectedLogAppID }) {
            self.selectedLogAppID = nil
            isLogPanelVisible = false
        }
    }

    func chooseLauncherApp() {
        if let url = chooseAppBundle(startingAt: launcherApps.first?.bundlePath) {
            addLauncherApp(at: url)
        }
    }

    func handleAppDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, _ in
                guard let url = Self.url(fromDroppedItem: item) else {
                    return
                }
                Task { @MainActor [weak self] in
                    self?.addLauncherApp(at: url)
                }
            }
        }
        return accepted
    }

    func addLauncherApp(at url: URL) {
        guard var app = LauncherAppInspector.inspectApp(at: url, source: .manual, allowUnknown: true) else {
            errorMessage = LauncherAppError.invalidBundle(url.path).localizedDescription
            return
        }

        app.source = .manual
        let appPath = normalizedPath(app.bundlePath)
        launcherStore.manualApps.removeAll { normalizedPath($0.bundlePath) == appPath }
        launcherStore.manualApps.append(app)
        launcherStore.hiddenAutomaticAppPaths.removeAll { normalizedPath($0) == appPath }

        do {
            try LauncherAppPersistence.save(launcherStore, to: HomePaths.launcherAppsPath)
            reloadLauncherApps()
            statusMessage = "Added \(app.name) to the launcher."
        } catch {
            errorMessage = "Failed to save launcher app: \(error.localizedDescription)"
        }
    }

    func removeLauncherApp(_ app: LauncherApp) {
        stopApp(app)
        let appPath = normalizedPath(app.bundlePath)
        var store = launcherStore

        if app.source == .manual {
            store.manualApps.removeAll { normalizedPath($0.bundlePath) == appPath }
        } else if !store.hiddenAutomaticAppPaths.map(normalizedPath).contains(appPath) {
            store.hiddenAutomaticAppPaths.append(app.bundlePath)
        }
        store.setLaunchArguments(nil, for: appPath)

        do {
            try LauncherAppPersistence.save(store, to: HomePaths.launcherAppsPath)
            reloadLauncherApps()
            statusMessage = "Removed \(app.name) from the launcher."
        } catch {
            errorMessage = "Failed to update launcher apps: \(error.localizedDescription)"
        }
    }

    func launchArguments(for app: LauncherApp) -> String {
        launcherStore.launchArgumentsByAppID?[app.id] ?? ""
    }

    func saveLaunchArguments(_ text: String, for app: LauncherApp) throws {
        let arguments = try LauncherArguments.parse(text)
        var store = launcherStore
        store.setLaunchArguments(arguments.isEmpty ? nil : text, for: app.id)
        try LauncherAppPersistence.save(store, to: HomePaths.launcherAppsPath)
        launcherStore = store
        statusMessage = "Saved launch arguments for \(app.name)."
    }

    func isAppRunning(_ app: LauncherApp) -> Bool {
        launchedProcesses[app.id]?.isRunning == true
    }

    func setLinkLaunchMode(_ mode: LinkLaunchMode) {
        guard linkLaunchMode != mode else { return }
        linkLaunchMode = mode
        defaults.set(mode.rawValue, forKey: linkLaunchModeKey)
        stopInactiveLinkHome()
    }

    func startLinkHome() {
        guard usesLinkHome, linkHome == nil else { return }
        do {
            _ = try ensureLinkHome(manifestPath: runtimeManifestForLaunch())
            statusMessage = "Started Link Home."
        } catch {
            errorMessage = "Could not start Link Home. \(error.localizedDescription)"
        }
    }

    func stopLinkHome() {
        guard let session = linkHome, !session.stopping, !hasRunningLinkApp else { return }
        linkHome?.stopping = true
        if session.process.isRunning {
            session.process.terminate()
        }
    }

    private func stopInactiveLinkHome() {
        guard let session = linkHome else { return }
        let manifest = URL(fileURLWithPath: activeLaunchRuntimeManifestPath).resolvingSymlinksInPath()
        if !usesLinkHome || session.manifestPath != manifest.path {
            stopLinkHome()
        }
    }

    private func launchEnvironment(manifestPath: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["XR_RUNTIME_JSON"] = manifestPath
        environment["OXRSYS_LINK_HOME_HOST"] = nil
        environment["OXRSYS_LINK_HOME_CLIENT"] = nil
        return environment
    }

    private func ensureLinkHome(manifestPath: String) throws -> String {
        let manifest = URL(fileURLWithPath: manifestPath).resolvingSymlinksInPath()
        guard !linkHomeBusy else {
            throw LinkHomeError("Close the current Link app first.")
        }
        if let session = linkHome {
            guard !session.stopping, session.process.isRunning, session.manifestPath == manifest.path else {
                throw LinkHomeError("Wait for Link Home to stop, then try again.")
            }
            return session.socketPath
        }
        let executable = manifest.deletingLastPathComponent().appendingPathComponent("oxrsys-link-home")
        guard fileManager.isExecutableFile(atPath: executable.path) else {
            throw LinkHomeError("The selected runtime has no executable Link Home helper. Choose Direct or select a runtime that includes oxrsys-link-home.")
        }

        // Keep the socket below the macOS Unix-domain path limit, even with a long per-user TMPDIR.
        let directory = "/tmp/oxrsys-link-\(UUID().uuidString)"
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        let socket = directory + "/session.sock"
        let process = Process()
        process.executableURL = executable
        process.arguments = []
        var environment = launchEnvironment(manifestPath: manifest.path)
        environment["OXRSYS_LINK_HOME_HOST"] = socket
        process.environment = environment
        process.terminationHandler = { [weak self] process in
            // This process owns a unique directory. Cleanup must survive model teardown.
            try? FileManager.default.removeItem(atPath: directory)
            Task { @MainActor [weak self] in
                guard let self, let session = self.linkHome, session.process === process else { return }
                self.clearLinkActivity(for: process)
                self.linkHome = nil
                // Exit Link in the headset closes an idle room normally,
                // without first going through the Mac's Stop button.
                let exitedFromRoom = process.terminationReason == .exit && process.terminationStatus == 0
                    && !self.hasRunningLinkApp
                if session.stopping || exitedFromRoom {
                    self.statusMessage = "Link Home stopped."
                } else {
                    let recovery = self.hasRunningLinkApp
                        ? "Close the running Link app and launch it again to reconnect."
                        : "Check the runtime logs before restarting."
                    self.errorMessage = "Link Home exited unexpectedly (status \(process.terminationStatus)). \(recovery)"
                }
            }
        }
        do {
            try process.run()
        } catch {
            try? fileManager.removeItem(atPath: directory)
            throw error
        }
        linkHome = LinkHomeSession(
            process: process,
            manifestPath: manifest.path,
            socketPath: socket,
            socketDirectory: directory
        )
        return socket
    }

    func launchApp(_ app: LauncherApp) {
        if isAppRunning(app) {
            return
        }
        guard !linkLaunchBlocked else {
            errorMessage = linkHomeBusy ? "Close the current Link app before launching another." : "Wait for Link Home to stop before launching an app."
            return
        }

        do {
            let manifestPath = try runtimeManifestForLaunch()
            guard fileManager.fileExists(atPath: app.executablePath) else {
                throw LauncherAppError.invalidBundle(app.bundlePath)
            }

            let appID = app.id
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: app.executablePath)
            process.currentDirectoryURL = URL(fileURLWithPath: app.bundlePath).deletingLastPathComponent()
            process.arguments = try LauncherArguments.parse(launchArguments(for: app))
            var environment = launchEnvironment(manifestPath: manifestPath)
            if usesLinkHome {
                environment["OXRSYS_LINK_HOME_CLIENT"] = try ensureLinkHome(manifestPath: manifestPath)
            }
            process.environment = environment
            process.standardOutput = outputPipe
            process.standardError = errorPipe

            outputPipe.fileHandleForReading.readabilityHandler = logHandler(for: appID)
            errorPipe.fileHandleForReading.readabilityHandler = logHandler(for: appID)
            process.terminationHandler = { [weak self] process in
                Task { @MainActor [weak self] in
                    guard let self, self.launchedProcesses[appID] === process else { return }
                    self.finishLaunchedApp(appID: appID, status: process.terminationStatus)
                }
            }

            launchedProcesses[appID] = process
            launchPipes[appID] = [outputPipe, errorPipe]
            appendLog("Launching \(app.name)\nXR_RUNTIME_JSON=\(manifestPath)\n\n", for: appID)

            do {
                try process.run()
            } catch {
                cleanupLaunchState(for: appID)
                throw error
            }

            activeLaunchedAppID = appID
            if usesLinkEmulation {
                launchedLinkApps.insert(appID)
            }
            statusMessage = "Launched \(app.name)."
        } catch {
            errorMessage = "Failed to launch \(app.name): \(error.localizedDescription)"
        }
    }

    func stopApp(_ app: LauncherApp) {
        guard let process = launchedProcesses[app.id], process.isRunning else {
            return
        }
        process.terminate()
        statusMessage = "Stopping \(app.name)."
    }

    func runAppInTerminal(_ app: LauncherApp) {
        guard !terminalLaunchBlocked else {
            errorMessage = (usesLinkHome || linkHome != nil)
                ? "Terminal uses Direct mode. Close the Link app and stop Link Home first."
                : "Close the current Link app before launching another in Terminal."
            return
        }
        do {
            let manifestPath = try runtimeManifestForLaunch()
            guard fileManager.fileExists(atPath: app.executablePath) else {
                throw LauncherAppError.invalidBundle(app.bundlePath)
            }

            let arguments = try LauncherArguments.parse(launchArguments(for: app))
            let scriptsDirectory = URL(fileURLWithPath: HomePaths.terminalScriptsDirectory, isDirectory: true)
            try fileManager.createDirectory(at: scriptsDirectory, withIntermediateDirectories: true)
            let scriptURL = scriptsDirectory.appendingPathComponent("\(terminalSafeName(app.name)).command")
            let script = TerminalLaunchScriptBuilder.script(app: app, runtimeManifestPath: manifestPath, arguments: arguments)
                .replacingOccurrences(of: "#!/bin/zsh\n", with: "#!/bin/zsh\nunset OXRSYS_LINK_HOME_HOST OXRSYS_LINK_HOME_CLIENT\n",
                                      options: .anchored)
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            guard MacPlatform.open(scriptURL) else {
                throw NSError(
                    domain: "OXRSysHome",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Terminal did not open \(scriptURL.path)"]
                )
            }
            appendLog("Opened Terminal launcher at \(scriptURL.path)\n", for: app.id)
            statusMessage = "Opened \(app.name) in Terminal."
        } catch {
            errorMessage = "Failed to open \(app.name) in Terminal: \(error.localizedDescription)"
        }
    }

    func clearLog(for app: LauncherApp) {
        appLogs[app.id] = ""
    }

    func showLogs(for app: LauncherApp) {
        selectedLogAppID = app.id
        isLogPanelVisible = true
    }

    func setLogPanelVisible(_ isVisible: Bool) {
        isLogPanelVisible = isVisible
        if isVisible, selectedLogAppID == nil {
            selectedLogAppID = launcherApps.first?.id
        }
    }

    private func registerRuntimeManifest(_ path: String) throws {
        let manifestPath = normalizedPath(path)
        guard fileManager.fileExists(atPath: manifestPath) else {
            throw NSError(
                domain: "OXRSysHome",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Runtime JSON not found at \(manifestPath)"]
            )
        }

        try fileManager.createDirectory(
            atPath: HomePaths.activeRuntimeDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        if activeRuntimeItemExists() {
            try fileManager.removeItem(atPath: activeRuntimePath)
        }
        try fileManager.createSymbolicLink(atPath: activeRuntimePath, withDestinationPath: manifestPath)

        try fileManager.createDirectory(
            atPath: HomePaths.launchAgentsDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let launchAgentData = try Self.launchAgentPlistData(manifestPath: manifestPath)
        try launchAgentData.write(to: URL(fileURLWithPath: HomePaths.launchAgentPath), options: .atomic)

        _ = try? Shell.run("/bin/launchctl", ["unload", HomePaths.launchAgentPath])
        _ = try Shell.run("/bin/launchctl", ["load", HomePaths.launchAgentPath])
        _ = try Shell.run("/bin/launchctl", ["setenv", "XR_RUNTIME_JSON", manifestPath])
    }

    nonisolated static func launchAgentPlistData(manifestPath: String) throws -> Data {
        let propertyList: [String: Any] = [
            "Label": "net.demonixis.oxrsys.runtime-env",
            "ProgramArguments": [
                "/bin/launchctl",
                "setenv",
                "XR_RUNTIME_JSON",
                manifestPath,
            ],
            "RunAtLoad": true,
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: propertyList,
            format: .xml,
            options: 0
        )
    }

    private func runtimeManifestForLaunch() throws -> String {
        let path = activeLaunchRuntimeManifestPath
        guard fileManager.fileExists(atPath: path) else {
            throw LauncherAppError.missingRuntimeManifest(path)
        }
        return normalizedPath(path)
    }

    nonisolated func logHandler(for appID: String) -> @Sendable (FileHandle) -> Void {
        { @Sendable [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.appendLog(text, for: appID)
            }
        }
    }

    private func appendLog(_ text: String, for appID: String) {
        let filteredText = HomeApplicationLogFilter.filtered(text)
        guard !filteredText.isEmpty else {
            return
        }

        let combined = (appLogs[appID] ?? "") + filteredText
        if combined.count > maxLogCharacters {
            appLogs[appID] = String(combined.suffix(maxLogCharacters))
        } else {
            appLogs[appID] = combined
        }
    }

    private func clearLinkActivity(for process: Process) {
        guard runtimeActivity.processID == Int(process.processIdentifier) else { return }
        runtimeActivity = .idle
        resetRuntimeStatsHistory()
    }

    private func finishLaunchedApp(appID: String, status: Int32) {
        if launchedLinkApps.contains(appID), let process = launchedProcesses[appID] {
            clearLinkActivity(for: process)
        }
        cleanupLaunchState(for: appID)
        appendLog("\nProcess exited with code \(status).\n", for: appID)
    }

    private func cleanupLaunchState(for appID: String) {
        if let pipes = launchPipes[appID] {
            for pipe in pipes {
                pipe.fileHandleForReading.readabilityHandler = nil
            }
        }
        launchPipes[appID] = nil
        launchedProcesses[appID] = nil
        launchedLinkApps.remove(appID)
        stopInactiveLinkHome()
        if activeLaunchedAppID == appID {
            activeLaunchedAppID = launchedProcesses.first(where: { $0.value.isRunning })?.key
        }
    }

    private func destinationOfSymbolicLink(atPath path: String) -> String? {
        guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: path) else {
            return nil
        }
        if destination.hasPrefix("/") {
            return destination
        }
        let baseURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        return baseURL.appendingPathComponent(destination).path
    }

    private func activeRuntimeItemExists() -> Bool {
        fileManager.fileExists(atPath: activeRuntimePath) || destinationOfSymbolicLink(atPath: activeRuntimePath) != nil
    }

    private func configModificationDate() -> Date? {
        let attributes = try? fileManager.attributesOfItem(atPath: configFilePath)
        return attributes?[.modificationDate] as? Date
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                self.refreshRuntimeStatus()
                self.refreshRuntimeActivity()
                self.pollConfigChangesIfNeeded()
                self.refreshTransportHealth()
            }
        }
    }

    private func pollConfigChangesIfNeeded() {
        let currentDate = configModificationDate()
        guard currentDate != lastKnownConfigModificationDate else {
            return
        }
        loadConfigFromDisk(adoptExternalTomlIntoProfiles: true)
    }

    private nonisolated static func url(fromDroppedItem item: Any?) -> URL? {
        if let url = item as? URL {
            return url
        }
        if let data = item as? Data {
            return URL(dataRepresentation: data, relativeTo: nil)
        }
        if let string = item as? String {
            return URL(string: string)
        }
        return nil
    }

    private func terminalSafeName(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let name = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return name.isEmpty ? "XR-App" : name
    }
}

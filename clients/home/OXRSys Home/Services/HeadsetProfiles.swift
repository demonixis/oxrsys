// SPDX-License-Identifier: MPL-2.0

import Foundation

nonisolated enum EffectiveTransportKind: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case wifi
    case usbAdb = "usb_adb"
    case usbNcm = "usb_ncm"
    case avpUsb = "avp_usb"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wifi:
            return "Wi-Fi"
        case .usbAdb:
            return "USB ADB"
        case .usbNcm:
            return "USB Network"
        case .avpUsb:
            return "AVP USB"
        }
    }
}

nonisolated struct HeadsetProfileKey: Hashable, Codable, Sendable {
    var headset: RenderDeviceSetting
    var transport: EffectiveTransportKind

    var storageKey: String {
        "\(headset.rawValue):\(transport.rawValue)"
    }
}

nonisolated struct HeadsetProfileSettings: Equatable, Codable, Sendable {
    var bitrateMbps: Int
    var refreshRateHz: Int
    var resolutionScale: Double
    var dynamicResolutionMinScale: Double
    var foveatedEncodingPreset: FoveationPresetSetting
    var videoCodec: VideoCodecSetting
    var encoderPreset: EncoderPreset
    var encoder10Bit: Bool
    var keyframeIntervalSec: Int
    var sendPacingMs: Double
    var sendPacingKeyframeMs: Double
    var pacingThread: PacingThreadSetting
    var stageHeightOffsetM: Double
    var clientFoveationPreset: ClientFoveationPresetSetting
    var clientUpscaling: Bool
    var clientSharpening: Double
    var clientReprojection: ClientReprojectionSetting
    var abrMode: AbrModeSetting
    var passthroughEnabled: Bool
    var appAlphaBlendPassthrough: Bool

    func normalized(for headset: RenderDeviceSetting) -> HeadsetProfileSettings {
        var copy = self
        copy.bitrateMbps = min(max(copy.bitrateMbps, OXRSysServerConfig.minBitrateMbps), OXRSysServerConfig.maxBitrateMbps)
        copy.refreshRateHz = headset.clampedRefreshRate(copy.refreshRateHz)
        copy.resolutionScale = min(max(copy.resolutionScale, 0.25), 1.0)
        copy.dynamicResolutionMinScale = min(max(copy.dynamicResolutionMinScale, 0.25), copy.resolutionScale)
        copy.keyframeIntervalSec = min(max(copy.keyframeIntervalSec, 1), 10)
        copy.sendPacingMs = min(max(copy.sendPacingMs, 0.0), 10.0)
        copy.sendPacingKeyframeMs = min(max(copy.sendPacingKeyframeMs, 0.0), 20.0)
        copy.stageHeightOffsetM = min(max(copy.stageHeightOffsetM, -1.0), 1.0)
        copy.clientSharpening = min(max(copy.clientSharpening, 0.0), 1.0)

        if !headset.supportsTenBitHEVC {
            copy.encoder10Bit = false
        }
        if !headset.supportsVisionProSharpening {
            copy.clientSharpening = 0.0
        }
        if headset.supportsQuestPassthrough {
            copy.appAlphaBlendPassthrough = copy.passthroughEnabled
        } else {
            copy.passthroughEnabled = false
            copy.appAlphaBlendPassthrough = false
        }
        if !headset.supportsClientFoveation {
            copy.clientFoveationPreset = .auto
        }
        if !headset.supportsClientUpscaling {
            copy.clientUpscaling = false
        }
        if !headset.supportsPoseWarpReprojection && copy.clientReprojection == .poseWarp {
            copy.clientReprojection = .pose
        }
        if !headset.availableAbrModes.contains(copy.abrMode) {
            copy.abrMode = .bitrate
        }
        return copy
    }

    func apply(to config: inout OXRSysServerConfig) {
        config.bitrateMbps = bitrateMbps
        config.refreshRateHz = refreshRateHz
        config.resolutionScale = resolutionScale
        config.dynamicResolutionMinScale = dynamicResolutionMinScale
        config.foveatedEncodingPreset = foveatedEncodingPreset
        config.videoCodec = videoCodec
        config.encoderPreset = encoderPreset
        config.encoder10Bit = encoder10Bit
        config.keyframeIntervalSec = keyframeIntervalSec
        config.sendPacingMs = sendPacingMs
        config.sendPacingKeyframeMs = sendPacingKeyframeMs
        config.pacingThread = pacingThread
        config.stageHeightOffsetM = stageHeightOffsetM
        config.clientFoveationPreset = clientFoveationPreset
        config.clientUpscaling = clientUpscaling
        config.clientSharpening = clientSharpening
        config.clientReprojection = clientReprojection
        config.abrMode = abrMode
        config.passthroughEnabled = passthroughEnabled
        config.appAlphaBlendPassthrough = appAlphaBlendPassthrough
        config.clampScaleInvariants()
    }

    static func extract(from config: OXRSysServerConfig) -> HeadsetProfileSettings {
        HeadsetProfileSettings(
            bitrateMbps: config.bitrateMbps,
            refreshRateHz: config.refreshRateHz,
            resolutionScale: config.resolutionScale,
            dynamicResolutionMinScale: config.dynamicResolutionMinScale,
            foveatedEncodingPreset: config.foveatedEncodingPreset,
            videoCodec: config.videoCodec,
            encoderPreset: config.encoderPreset,
            encoder10Bit: config.encoder10Bit,
            keyframeIntervalSec: config.keyframeIntervalSec,
            sendPacingMs: config.sendPacingMs,
            sendPacingKeyframeMs: config.sendPacingKeyframeMs,
            pacingThread: config.pacingThread,
            stageHeightOffsetM: config.stageHeightOffsetM,
            clientFoveationPreset: config.clientFoveationPreset,
            clientUpscaling: config.clientUpscaling,
            clientSharpening: config.clientSharpening,
            clientReprojection: config.clientReprojection,
            abrMode: config.abrMode,
            passthroughEnabled: config.passthroughEnabled,
            appAlphaBlendPassthrough: config.appAlphaBlendPassthrough
        )
    }
}

nonisolated enum HeadsetProfilePresets {
    static func defaults(
        for headset: RenderDeviceSetting,
        transport: EffectiveTransportKind
    ) -> HeadsetProfileSettings {
        let isWifi = transport == .wifi
        let keyframeInterval = isWifi ? 2 : 5
        let sendPacingMs = isWifi ? 3.0 : 0.0
        let sendPacingKeyframeMs = isWifi ? 6.0 : 0.0

        let defaultPassthrough = headset.supportsQuestPassthrough

        func make(
            bitrateMbps: Int,
            refreshRateHz: Int,
            resolutionScale: Double = 1.0,
            foveatedEncodingPreset: FoveationPresetSetting,
            encoder10Bit: Bool = false,
            clientSharpening: Double = 0.0
        ) -> HeadsetProfileSettings {
            HeadsetProfileSettings(
                bitrateMbps: bitrateMbps,
                refreshRateHz: refreshRateHz,
                resolutionScale: resolutionScale,
                dynamicResolutionMinScale: 0.50,
                foveatedEncodingPreset: foveatedEncodingPreset,
                videoCodec: .h265,
                encoderPreset: .balanced,
                encoder10Bit: encoder10Bit,
                keyframeIntervalSec: keyframeInterval,
                sendPacingMs: sendPacingMs,
                sendPacingKeyframeMs: sendPacingKeyframeMs,
                pacingThread: .defaultPolicy,
                stageHeightOffsetM: 0.0,
                clientFoveationPreset: .auto,
                clientUpscaling: false,
                clientSharpening: clientSharpening,
                clientReprojection: .pose,
                abrMode: .bitrate,
                passthroughEnabled: defaultPassthrough,
                appAlphaBlendPassthrough: defaultPassthrough
            )
        }

        switch headset {
        case .quest1:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 40, refreshRateHz: 72, resolutionScale: 0.85, foveatedEncodingPreset: .off)
            case .usbAdb, .usbNcm, .avpUsb:
                return make(bitrateMbps: 80, refreshRateHz: 72, resolutionScale: 1.0, foveatedEncodingPreset: .off)
            }

        case .quest2:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 50, refreshRateHz: 72, foveatedEncodingPreset: .medium)
            case .usbAdb:
                return make(bitrateMbps: 100, refreshRateHz: 72, foveatedEncodingPreset: .light)
            case .usbNcm, .avpUsb:
                return make(bitrateMbps: 120, refreshRateHz: 72, foveatedEncodingPreset: .light)
            }

        case .quest3:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 70, refreshRateHz: 90, foveatedEncodingPreset: .medium)
            case .usbAdb:
                return make(bitrateMbps: 120, refreshRateHz: 90, foveatedEncodingPreset: .light)
            case .usbNcm, .avpUsb:
                return make(bitrateMbps: 150, refreshRateHz: 90, foveatedEncodingPreset: .light)
            }

        case .quest3s:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 65, refreshRateHz: 90, foveatedEncodingPreset: .medium)
            case .usbAdb:
                return make(bitrateMbps: 120, refreshRateHz: 90, foveatedEncodingPreset: .light)
            case .usbNcm, .avpUsb:
                return make(bitrateMbps: 150, refreshRateHz: 90, foveatedEncodingPreset: .light)
            }

        case .questPro:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 70, refreshRateHz: 90, foveatedEncodingPreset: .medium)
            case .usbAdb:
                return make(bitrateMbps: 120, refreshRateHz: 90, foveatedEncodingPreset: .light)
            case .usbNcm, .avpUsb:
                return make(bitrateMbps: 150, refreshRateHz: 90, foveatedEncodingPreset: .light)
            }

        case .pico4:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 70, refreshRateHz: 90, foveatedEncodingPreset: .medium)
            case .usbAdb, .usbNcm, .avpUsb:
                return make(bitrateMbps: 120, refreshRateHz: 90, foveatedEncodingPreset: .light)
            }

        case .avp:
            switch transport {
            case .wifi:
                return make(
                    bitrateMbps: 100,
                    refreshRateHz: 90,
                    foveatedEncodingPreset: .mediumPlus,
                    encoder10Bit: true,
                    clientSharpening: 0.30
                )
            case .avpUsb, .usbAdb, .usbNcm:
                return make(
                    bitrateMbps: 150,
                    refreshRateHz: 90,
                    foveatedEncodingPreset: .light,
                    encoder10Bit: true,
                    clientSharpening: 0.30
                )
            }

        case .custom:
            switch transport {
            case .wifi:
                return make(bitrateMbps: 70, refreshRateHz: 90, foveatedEncodingPreset: .off)
            case .usbAdb:
                return make(bitrateMbps: 120, refreshRateHz: 90, foveatedEncodingPreset: .off)
            case .usbNcm, .avpUsb:
                return make(bitrateMbps: 150, refreshRateHz: 90, foveatedEncodingPreset: .off)
            }
        }
    }
}

nonisolated struct HeadsetProfileStore: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var activeHeadset: RenderDeviceSetting = .quest3
    var customRenderWidth: Int = OXRSysServerConfig.defaultCustomRenderWidth
    var customRenderHeight: Int = OXRSysServerConfig.defaultCustomRenderHeight
    var overrides: [String: HeadsetProfileSettings] = [:]

    static func storageKey(headset: RenderDeviceSetting, transport: EffectiveTransportKind) -> String {
        HeadsetProfileKey(headset: headset, transport: transport).storageKey
    }

    func resolvedSettings(
        for headset: RenderDeviceSetting,
        transport: EffectiveTransportKind
    ) -> HeadsetProfileSettings {
        let key = Self.storageKey(headset: headset, transport: transport)
        if let saved = overrides[key] {
            return saved.normalized(for: headset)
        }
        return HeadsetProfilePresets.defaults(for: headset, transport: transport)
    }

    func hasCustomOverride(
        for headset: RenderDeviceSetting,
        transport: EffectiveTransportKind
    ) -> Bool {
        let key = Self.storageKey(headset: headset, transport: transport)
        guard let saved = overrides[key] else {
            return false
        }
        return saved.normalized(for: headset) != HeadsetProfilePresets.defaults(for: headset, transport: transport)
    }

    mutating func setOverride(
        _ settings: HeadsetProfileSettings,
        for headset: RenderDeviceSetting,
        transport: EffectiveTransportKind
    ) {
        let normalized = settings.normalized(for: headset)
        let key = Self.storageKey(headset: headset, transport: transport)
        if normalized == HeadsetProfilePresets.defaults(for: headset, transport: transport) {
            overrides.removeValue(forKey: key)
        } else {
            overrides[key] = normalized
        }
    }

    mutating func resetProfile(
        for headset: RenderDeviceSetting,
        transport: EffectiveTransportKind
    ) {
        let key = Self.storageKey(headset: headset, transport: transport)
        overrides.removeValue(forKey: key)
    }

    mutating func setCustomDimensions(width: Int, height: Int) {
        customRenderWidth = OXRSysServerConfig.normalizedCustomDimension(width)
        customRenderHeight = OXRSysServerConfig.normalizedCustomDimension(height)
    }
}

nonisolated enum HeadsetProfilePersistence {
    static func load(from path: String) -> HeadsetProfileStore? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return nil
        }
        guard var store = try? JSONDecoder().decode(HeadsetProfileStore.self, from: data) else {
            return nil
        }
        store.setCustomDimensions(width: store.customRenderWidth, height: store.customRenderHeight)
        return store
    }

    static func save(_ store: HeadsetProfileStore, to path: String) throws {
        var normalized = store
        normalized.setCustomDimensions(width: store.customRenderWidth, height: store.customRenderHeight)
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(normalized)
        try data.write(to: url, options: .atomic)
    }
}

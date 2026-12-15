// SPDX-License-Identifier: MPL-2.0

import Foundation

nonisolated enum StreamingProtocolSetting: String, Sendable {
    case oxrsys
    case linkEmulation = "link_emulation"
}

nonisolated struct OXRSysServerConfig: Equatable, Sendable {
    static let minBitrateMbps = 1
    static let maxBitrateMbps = 200
    static let supportedRefreshRates = [60, 72, 80, 90, 120]
    static let minCustomRenderDimension = 512
    static let maxCustomRenderDimension = 4096
    static let defaultCustomRenderWidth = 1512
    static let defaultCustomRenderHeight = 1680

    var runtimeEnabled = true
    var bitrateMbps = 50
    var refreshRateHz = 72
    var resolutionScale = 0.75
    var dynamicResolutionMinScale = 0.50
    var renderDevice: RenderDeviceSetting = .quest3
    var customRenderWidth = OXRSysServerConfig.defaultCustomRenderWidth
    var customRenderHeight = OXRSysServerConfig.defaultCustomRenderHeight
    var keyframeIntervalSec = 2
    var videoCodec: VideoCodecSetting = .h265
    var encoderPreset: EncoderPreset = .balanced
    var encoder10Bit = false
    var pacingThread: PacingThreadSetting = .defaultPolicy
    var sendPacingMs = 0.0
    var sendPacingKeyframeMs = 0.0
    var encoderHelper: EncoderHelperSetting = .auto
    var encoderHelperPath = ""
    var streamingProtocol: StreamingProtocolSetting = .oxrsys
    var transport: StreamingTransportSetting = .wifi
    var wifiPeerToPeer = false
    var foveatedEncodingPreset: FoveationPresetSetting = .off
    var clientFoveationPreset: ClientFoveationPresetSetting = .auto
    var clientUpscaling = false
    var clientSharpening = 0.0
    var clientReprojection: ClientReprojectionSetting = .pose
    var abrMode: AbrModeSetting = .bitrate
    var passthroughEnabled = true
    var appAlphaBlendPassthrough = true
    var occlusionMode: OcclusionModeSetting = .off
    var headsetAudio = false
    var stageHeightOffsetM = 0.0
    var spatialEnabled = false
    var spatialAnchors = false
    var spatialScene = false
    var spatialPersistence = false
    var fileLogging = true
    var questLogcat = false

    static let defaultText = """
    # OXRSys Runtime Configuration
    # Preferred location: ~/Library/Application Support/OXRSys/oxrsys-runtime.toml

    [general]
    # Enable or disable this runtime without unregistering the manifest.
    # When false, xrCreateInstance returns XR_ERROR_RUNTIME_UNAVAILABLE.
    runtime_enabled = true

    [streaming]
    # H.265 encoding bitrate in Mbps. Lower = less latency but more artifacts.
    # Try 20-30 for lower latency, 50+ for quality.
    bitrate_mbps = 50

    # Preferred headset display refresh rate: 60, 72, 80, 90, or 120.
    refresh_rate_hz = 72

    # Resolution multiplier (0.25 to 1.0). Lower = faster encode, less bandwidth, more blur.
    # 0.5 = half resolution (recommended for WiFi), 1.0 = native resolution.
    resolution_scale = 0.75

    # Minimum encoded-resolution multiplier used only when abr_mode = "full"
    # and a reliable USB TCP headset client supports live stream reconfiguration.
    dynamic_resolution_min_scale = 0.50

    # Target headset for the per-eye render resolution:
    # "quest1" (1440x1600), "quest2" (1440x1584), "quest3" (1512x1680), "quest3s" (1440x1584),
    # "quest_pro" (1800x1920), "pico4" (1512x1512), "avp" (3024x3360), or "custom".
    # Use resolution_scale to trim how much of it is streamed.
    render_device = "quest3"

    # Per-eye render dimensions used when render_device = "custom".
    # Clamped to 512-4096 and aligned to the nearest multiple of 8 pixels.
    custom_render_width = 1512
    custom_render_height = 1680

    # Keyframe interval in seconds (1-10). Higher = less bandwidth spikes, slower recovery.
    # Default 2 is a good balance. Use 1 for lossy WiFi, 5+ for USB.
    keyframe_interval_sec = 2

    # Video codec: "h265", "h264", or "auto".
    video_codec = "h265"

    # Encoder speed preset: "quality", "balanced", "speed"
    # speed  = lowest latency, fastest encode, lower quality
    # balanced = default, good mix
    # quality  = best visual quality, slightly higher latency
    encoder_preset = "balanced"

    # Encode HEVC Main10 for capable H.265 clients. H.264 remains 8-bit.
    encoder_10bit = false

    # Scheduling of the app thread waiting in xrWaitFrame: "default" or "realtime".
    pacing_thread = "default"

    # UDP video pacing window in ms (0-10, 0 = burst). Applies to Wi-Fi and usb_ncm.
    send_pacing_ms = 0.00

    # Keyframe UDP pacing window in ms (0-20, 0 = twice send_pacing_ms).
    send_pacing_keyframe_ms = 0.00

    # Out-of-process native-arm64 hardware encoder helper: "auto", "true", or "false".
    encoder_helper = "auto"

    # Optional path to oxrsys-encoder-helper (empty = next to runtime dylib).
    encoder_helper_path = ""

    # Link Emulation uses the Quest's built-in USB Link mode.
    protocol = "oxrsys"

    # OXRSys transport: "wifi", "usb_adb", or "usb_ncm".
    # "wifi" uses Wi-Fi only; "usb_adb" enables USB ADB reverse with Wi-Fi fallback;
    # "usb_ncm" enables USB Network (CDC-NCM) with USB ADB and Wi-Fi fallback.
    transport = "wifi"

    # Advertise a direct Wi-Fi peer-to-peer (AWDL) Bonjour service (_oxrsys-p2p._udp)
    # alongside Wi-Fi discovery when transport = "wifi".
    wifi_peer_to_peer = false

    # Server-side foveated video encoding preset: "off", "light", "medium_plus", "medium", or "high".
    foveated_encoding_preset = "off"

    # Headset client foveation override: "auto", "off", "light", "medium", or "high".
    # "auto" leaves the headset client unmanaged by Home.
    client_foveation_preset = "auto"

    # Enable Quest shader upscaling after video decode.
    client_upscaling = false

    # Headset contrast-adaptive sharpening strength (0.0-1.0). 0 = off. A little (0.3-0.5)
    # counteracts encode/upscale softness on the headset.
    client_sharpening = 0.0

    # Quest client reprojection for short decode/network gaps: "off", "pose", or "pose_warp".
    client_reprojection = "pose"

    # Adaptive bitrate mode: "off", "bitrate", or "full".
    # "full" may select live streaming resolution profiles on reliable USB TCP.
    abr_mode = "bitrate"

    # Enable headset passthrough as a runtime feature.
    passthrough_enabled = true

    # Expose OpenXR alpha-blend environment modes to apps when passthrough is enabled.
    app_alpha_blend_passthrough = true

    # Occlusion mode: "off", "scene_mesh", or "environment_depth".
    occlusion_mode = "off"

    # Reserved for headset speaker audio. The runtime does not advertise audio until
    # a platform capture/playback path is attached.
    headset_audio = false

    # Manual floor-height offset in meters (-1.0 to 1.0) for STAGE and LOCAL_FLOOR spaces.
    stage_height_offset_m = 0.00

    [spatial]
    # Spatial features stay disabled unless the headset client and runtime path support them.
    enabled = false
    anchors = false
    scene = false
    persistence = false

    [logging]
    # Write server logs to ~/Library/Application Support/OXRSys/oxrsys-runtime.log.
    file_logging = true

    # Capture Quest/headset logcat to ~/Library/Application Support/OXRSys/oxrsys-headset.log.
    # Requires adb in PATH and a connected device.
    quest_logcat = false
    """

    static func normalizedCustomDimension(_ value: Int) -> Int {
        let clamped = min(max(value, minCustomRenderDimension), maxCustomRenderDimension)
        return ((clamped + 4) / 8) * 8
    }

    var effectiveEyeResolution: (width: Int, height: Int) {
        if renderDevice == .custom {
            return (
                Self.normalizedCustomDimension(customRenderWidth),
                Self.normalizedCustomDimension(customRenderHeight)
            )
        }
        return renderDevice.baseEyeResolution
    }

    /// Matches runtime BuildStreamLayout() 16-pixel alignment per eye.
    func encodedEyeResolution(at scale: Double) -> (width: Int, height: Int) {
        let clamped = min(max(scale, 0.25), 1.0)
        let base = effectiveEyeResolution
        let rawWidth = Int(Double(base.width) * clamped)
        let rawHeight = Int(Double(base.height) * clamped)
        let alignedWidth = max((rawWidth + 15) & ~15, 16)
        let alignedHeight = max((rawHeight + 15) & ~15, 16)
        return (alignedWidth, alignedHeight)
    }

    func formattedScaleReadout(_ scale: Double) -> String {
        let clamped = min(max(scale, 0.25), 1.0)
        let percent = Int((clamped * 100.0).rounded())
        let eye = encodedEyeResolution(at: clamped)
        return "\(percent)% (\(eye.width)×\(eye.height) / eye)"
    }

    mutating func clampScaleInvariants() {
        resolutionScale = min(max(resolutionScale, 0.25), 1.0)
        dynamicResolutionMinScale = min(max(dynamicResolutionMinScale, 0.25), resolutionScale)
        customRenderWidth = Self.normalizedCustomDimension(customRenderWidth)
        customRenderHeight = Self.normalizedCustomDimension(customRenderHeight)
    }

    static func parse(from text: String) -> OXRSysServerConfig {
        var config = OXRSysServerConfig()

        if let value = boolValue("runtime_enabled", in: text) {
            config.runtimeEnabled = value
        }
        if let value = intValue("bitrate_mbps", in: text),
           (Self.minBitrateMbps...Self.maxBitrateMbps).contains(value) {
            config.bitrateMbps = value
        }
        if let value = intValue("refresh_rate_hz", in: text), supportedRefreshRates.contains(value) {
            config.refreshRateHz = value
        }
        if let value = doubleValue("resolution_scale", in: text), value >= 0.25, value <= 1.0 {
            config.resolutionScale = value
        }
        if let value = doubleValue("dynamic_resolution_min_scale", in: text), value >= 0.25, value <= 1.0 {
            config.dynamicResolutionMinScale = value
        }
        if let value = stringValue("render_device", in: text), let device = RenderDeviceSetting(rawValue: value) {
            config.renderDevice = device
        }
        if let value = intValue("custom_render_width", in: text) {
            config.customRenderWidth = normalizedCustomDimension(value)
        }
        if let value = intValue("custom_render_height", in: text) {
            config.customRenderHeight = normalizedCustomDimension(value)
        }
        if let value = intValue("keyframe_interval_sec", in: text), (1...10).contains(value) {
            config.keyframeIntervalSec = value
        }
        if let value = stringValue("video_codec", in: text), let codec = VideoCodecSetting(rawValue: value) {
            config.videoCodec = codec
        }
        if let value = stringValue("encoder_preset", in: text), let preset = EncoderPreset(rawValue: value) {
            config.encoderPreset = preset
        }
        if let value = boolValue("encoder_10bit", in: text) {
            config.encoder10Bit = value
        }
        if let value = stringValue("pacing_thread", in: text) {
            config.pacingThread = PacingThreadSetting(rawValue: value) ?? .defaultPolicy
        }
        if let value = doubleValue("send_pacing_ms", in: text), value.isFinite {
            config.sendPacingMs = min(max(value, 0.0), 10.0)
        }
        if let value = doubleValue("send_pacing_keyframe_ms", in: text), value.isFinite {
            config.sendPacingKeyframeMs = min(max(value, 0.0), 20.0)
        }
        if let value = stringValue("encoder_helper", in: text),
           let helper = EncoderHelperSetting.parse(value) {
            config.encoderHelper = helper
        }
        if let value = stringValue("encoder_helper_path", in: text) {
            config.encoderHelperPath = value
        }
        if let value = stringValue("protocol", in: text, section: "streaming"),
           let setting = StreamingProtocolSetting(rawValue: value) {
            config.streamingProtocol = setting
        }
        if let value = stringValue("transport", in: text), let transport = StreamingTransportSetting(rawValue: value) {
            config.transport = transport
        }
        if let value = boolValue("wifi_peer_to_peer", in: text) {
            config.wifiPeerToPeer = value
        }
        if let value = stringValue("foveated_encoding_preset", in: text), let preset = FoveationPresetSetting(rawValue: value) {
            config.foveatedEncodingPreset = preset
        }
        if let value = stringValue("client_foveation_preset", in: text), let preset = ClientFoveationPresetSetting(rawValue: value) {
            config.clientFoveationPreset = preset
        }
        if let value = boolValue("client_upscaling", in: text) {
            config.clientUpscaling = value
        }
        if let value = doubleValue("client_sharpening", in: text), value >= 0.0, value <= 1.0 {
            config.clientSharpening = value
        }
        if let value = stringValue("client_reprojection", in: text), let mode = ClientReprojectionSetting(rawValue: value) {
            config.clientReprojection = mode
        }
        if let value = stringValue("abr_mode", in: text), let mode = AbrModeSetting(rawValue: value) {
            config.abrMode = mode
        }
        let legacyMixedRealityMode = stringValue("mixed_reality_mode", in: text)
        let hasValidLegacyMixedRealityMode = ["off", "passthrough", "alpha"].contains(legacyMixedRealityMode ?? "")
        let legacyPassthroughEnabled = legacyMixedRealityMode == "passthrough" || legacyMixedRealityMode == "alpha"
        let legacyAppAlphaBlendPassthrough = legacyMixedRealityMode == "alpha"
        config.passthroughEnabled = boolValue("passthrough_enabled", in: text) ??
            (hasValidLegacyMixedRealityMode ? legacyPassthroughEnabled : config.passthroughEnabled)
        config.appAlphaBlendPassthrough = boolValue("app_alpha_blend_passthrough", in: text) ??
            (hasValidLegacyMixedRealityMode ? legacyAppAlphaBlendPassthrough : config.appAlphaBlendPassthrough)
        if let value = stringValue("occlusion_mode", in: text), let mode = OcclusionModeSetting(rawValue: value) {
            config.occlusionMode = mode
        }
        if let value = boolValue("headset_audio", in: text) {
            config.headsetAudio = value
        }
        if let value = doubleValue("stage_height_offset_m", in: text), value.isFinite, value >= -1.0, value <= 1.0 {
            config.stageHeightOffsetM = value
        }
        if let value = boolValue("enabled", in: text) {
            config.spatialEnabled = value
        }
        if let value = boolValue("anchors", in: text) {
            config.spatialAnchors = value
        }
        if let value = boolValue("scene", in: text) {
            config.spatialScene = value
        }
        if let value = boolValue("persistence", in: text) {
            config.spatialPersistence = value
        }
        if let value = boolValue("file_logging", in: text) {
            config.fileLogging = value
        }
        if let value = boolValue("quest_logcat", in: text) {
            config.questLogcat = value
        }

        config.clampScaleInvariants()
        return config
    }

    func merged(into currentText: String) -> String {
        var normalized = self
        normalized.clampScaleInvariants()

        var text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            text = Self.defaultText
        }
        text = removingKeys(Set(["fov_degrees", "mixed_reality_mode"]), fromSection: "streaming", in: text)

        let sectionValues: [(name: String, keys: [(key: String, value: String)])] = [
            ("general", [
                ("runtime_enabled", boolString(normalized.runtimeEnabled)),
            ]),
            ("streaming", [
                ("bitrate_mbps", "\(normalized.bitrateMbps)"),
                ("refresh_rate_hz", "\(normalized.refreshRateHz)"),
                ("resolution_scale", decimalString(normalized.resolutionScale)),
                ("dynamic_resolution_min_scale", decimalString(normalized.dynamicResolutionMinScale)),
                ("render_device", "\"\(normalized.renderDevice.rawValue)\""),
                ("custom_render_width", "\(normalized.customRenderWidth)"),
                ("custom_render_height", "\(normalized.customRenderHeight)"),
                ("keyframe_interval_sec", "\(normalized.keyframeIntervalSec)"),
                ("video_codec", "\"\(normalized.videoCodec.rawValue)\""),
                ("encoder_preset", "\"\(normalized.encoderPreset.rawValue)\""),
                ("encoder_10bit", boolString(normalized.encoder10Bit)),
                ("pacing_thread", "\"\(normalized.pacingThread.rawValue)\""),
                ("send_pacing_ms", decimalString(min(max(normalized.sendPacingMs, 0.0), 10.0))),
                ("send_pacing_keyframe_ms", decimalString(min(max(normalized.sendPacingKeyframeMs, 0.0), 20.0))),
                ("encoder_helper", "\"\(normalized.encoderHelper.rawValue)\""),
                ("encoder_helper_path", "\"\(normalized.encoderHelperPath)\""),
                ("protocol", "\"\(normalized.streamingProtocol.rawValue)\""),
                ("transport", "\"\(normalized.transport.rawValue)\""),
                ("wifi_peer_to_peer", boolString(normalized.wifiPeerToPeer)),
                ("foveated_encoding_preset", "\"\(normalized.foveatedEncodingPreset.rawValue)\""),
                ("client_foveation_preset", "\"\(normalized.clientFoveationPreset.rawValue)\""),
                ("client_upscaling", boolString(normalized.clientUpscaling)),
                ("client_sharpening", decimalString(normalized.clientSharpening)),
                ("client_reprojection", "\"\(normalized.clientReprojection.rawValue)\""),
                ("abr_mode", "\"\(normalized.abrMode.rawValue)\""),
                ("passthrough_enabled", boolString(normalized.passthroughEnabled)),
                ("app_alpha_blend_passthrough", boolString(normalized.appAlphaBlendPassthrough)),
                ("occlusion_mode", "\"\(normalized.occlusionMode.rawValue)\""),
                ("headset_audio", boolString(normalized.headsetAudio)),
                ("stage_height_offset_m", decimalString(min(max(normalized.stageHeightOffsetM, -1.0), 1.0))),
            ]),
            ("spatial", [
                ("enabled", boolString(normalized.spatialEnabled)),
                ("anchors", boolString(normalized.spatialAnchors)),
                ("scene", boolString(normalized.spatialScene)),
                ("persistence", boolString(normalized.spatialPersistence)),
            ]),
            ("logging", [
                ("file_logging", boolString(normalized.fileLogging)),
                ("quest_logcat", boolString(normalized.questLogcat)),
            ]),
        ]

        for sectionValue in sectionValues {
            text = upsertingSection(sectionValue.name, keys: sectionValue.keys, in: text)
        }

        return text.hasSuffix("\n") ? text : text + "\n"
    }
}

nonisolated private func strippingInlineComment(_ value: String) -> String {
    if let commentIndex = value.firstIndex(of: "#") {
        return String(value[..<commentIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return value.trimmingCharacters(in: .whitespacesAndNewlines)
}

nonisolated private func boolValue(_ key: String, in text: String) -> Bool? {
    guard let raw = rawValue(key, in: text) else {
        return nil
    }
    let value = strippingInlineComment(raw).lowercased()
    if ["true", "1", "yes"].contains(value) {
        return true
    }
    if ["false", "0", "no"].contains(value) {
        return false
    }
    return nil
}

nonisolated private func intValue(_ key: String, in text: String) -> Int? {
    guard let raw = rawValue(key, in: text) else {
        return nil
    }
    return Int(strippingInlineComment(raw))
}

nonisolated private func doubleValue(_ key: String, in text: String) -> Double? {
    guard let raw = rawValue(key, in: text) else {
        return nil
    }
    return Double(strippingInlineComment(raw))
}

nonisolated private func stringValue(_ key: String, in text: String, section: String? = nil) -> String? {
    if let section {
        let lines = text.components(separatedBy: .newlines)
        guard let start = lines.firstIndex(where: { strippingInlineComment($0) == "[\(section)]" }) else {
            return nil
        }
        let body = lines[(start + 1)...].prefix { !isSectionHeader(strippingInlineComment($0)) }
        guard let line = body.first(where: { matchesKey(key, line: $0) }) else { return nil }
        return stringValue(key, in: line)
    }
    guard let value = rawValue(key, in: text) else {
        return nil
    }
    if value.hasPrefix("\"") {
        let rest = value.dropFirst()
        if let closingQuote = rest.firstIndex(of: "\"") {
            return String(rest[..<closingQuote])
        }
    }
    return strippingInlineComment(value)
}

nonisolated private func rawValue(_ key: String, in text: String) -> String? {
    let pattern = "(?m)^\\s*\(NSRegularExpression.escapedPattern(for: key))\\s*=\\s*(.+?)\\s*$"
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
        return nil
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, range: range),
          let valueRange = Range(match.range(at: 1), in: text) else {
        return nil
    }
    return String(text[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines)
}

nonisolated private func decimalString(_ value: Double) -> String {
    let normalized = abs(value) < 0.0005 ? 0.0 : value
    return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), normalized)
}

nonisolated private func boolString(_ value: Bool) -> String {
    value ? "true" : "false"
}

nonisolated private func upsertingSection(_ sectionName: String, keys: [(key: String, value: String)], in text: String) -> String {
    var lines = text.components(separatedBy: .newlines)
    let sectionHeader = "[\(sectionName)]"

    func nextSectionStart(after index: Int) -> Int {
        for offset in (index + 1)..<lines.count where isSectionHeader(lines[offset]) {
            return offset
        }
        return lines.count
    }

    if let sectionIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == sectionHeader }) {
        let sectionEnd = nextSectionStart(after: sectionIndex)
        var insertIndex = sectionEnd

        for item in keys {
            let newLine = "\(item.key) = \(item.value)"
            if let existingIndex = (sectionIndex + 1..<sectionEnd).first(where: { lineIndex in
                matchesKey(item.key, line: lines[lineIndex])
            }) {
                lines[existingIndex] = newLine
            } else {
                lines.insert(newLine, at: insertIndex)
                insertIndex += 1
            }
        }
    } else {
        if !lines.isEmpty, !lines.last!.isEmpty {
            lines.append("")
        }
        lines.append(sectionHeader)
        for item in keys {
            lines.append("\(item.key) = \(item.value)")
        }
    }

    return lines.joined(separator: "\n")
}

nonisolated private func removingKeys(_ keys: Set<String>, fromSection sectionName: String, in text: String) -> String {
    let lines = text.components(separatedBy: .newlines)
    let sectionHeader = "[\(sectionName)]"
    guard let sectionIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == sectionHeader }) else {
        return text
    }

    let sectionEnd = ((sectionIndex + 1)..<lines.count).first(where: { isSectionHeader(lines[$0]) }) ?? lines.count
    var indexesToRemove = Set<Int>()
    for index in (sectionIndex + 1)..<sectionEnd where keys.contains(where: { matchesKey($0, line: lines[index]) }) {
        indexesToRemove.insert(index)
        let previousIndex = index - 1
        if previousIndex > sectionIndex, lines[previousIndex].contains("Rendering FOV") {
            indexesToRemove.insert(previousIndex)
        }
    }

    var filtered: [String] = []
    filtered.reserveCapacity(lines.count)
    for (index, line) in lines.enumerated() {
        if indexesToRemove.contains(index) {
            continue
        }
        filtered.append(line)
    }
    return filtered.joined(separator: "\n")
}

nonisolated private func isSectionHeader(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    return trimmed.hasPrefix("[") && trimmed.hasSuffix("]")
}

nonisolated private func matchesKey(_ key: String, line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard let equalsIndex = trimmed.firstIndex(of: "=") else {
        return false
    }
    let lineKey = trimmed[..<equalsIndex].trimmingCharacters(in: .whitespaces)
    return lineKey == key
}

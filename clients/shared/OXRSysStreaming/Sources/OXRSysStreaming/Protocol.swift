// SPDX-License-Identifier: MPL-2.0

// Protocol.swift — Swift port of common/Protocol.h
// Binary-compatible with the C++ structs for UDP wire format.

import Foundation

public enum OXRProtocol {
    public static let versionMajor: UInt8 = 1
    public static let versionMinor: UInt8 = 2
    public static let discoveryPort: UInt16 = 9943
    public static let videoPort: UInt16 = 9944
    public static let trackingPort: UInt16 = 9945
    public static let controlPort: UInt16 = 9946
    public static let audioPort: UInt16 = 9947
    public static let spatialPort: UInt16 = 9948
    public static let handJointCount: Int = 26
    public static let streamingMinBitrateMbps: UInt32 = 1
    public static let streamingMaxBitrateMbps: UInt32 = 200
    public static let clientMaxBitrateUseServerConfig: UInt32 = 0
    public static let serverAnnounceBaseSize: Int = 92
    public static let clientConnectBaseSize: Int = 80
    public static let latencyReportBaseSize: Int = 20
    public static let maxPacketPayload: Int = 1400
    public static let tcpRecordMagic: UInt32 = 0x4f585255
    public static let tcpRecordVersion: UInt16 = 1
    public static let tcpMaxRecordPayload: UInt32 = 16 * 1024 * 1024
}

public enum StreamingTransport: UInt8, Sendable {
    case auto = 0
    case wifi = 1
    case usbAdb = 2
}

public enum TcpRecordType: UInt16, Sendable {
    case serverAnnounce = 0x0001
    case clientConnect = 0x0002
    case videoNal = 0x0003
    case renderPose = 0x0004
    case tracking = 0x0005
    case control = 0x0006
    case disconnect = 0x0007
    case audio = 0x0008
    case spatial = 0x0009
}

public struct TcpRecordHeader: Sendable {
    public var magic: UInt32 = OXRProtocol.tcpRecordMagic
    public var version: UInt16 = OXRProtocol.tcpRecordVersion
    public var type: UInt16 = TcpRecordType.control.rawValue
    public var payloadSize: UInt32 = 0

    public init() {}
}

public struct TcpVideoNalHeader: Sendable {
    public var presentationTimeNs: Int64 = 0
    public var frameIndex: UInt32 = 0
    public var payloadSize: UInt32 = 0
    public var flags: UInt8 = 0
    public var codec: UInt8 = 0
    public var reserved: UInt16 = 0
    public var reserved2: UInt32 = 0

    public init() {}
}

public struct TcpRenderPose: Sendable {
    public var presentationTimeNs: Int64 = 0
    public var frameIndex: UInt32 = 0
    public var reserved: UInt32 = 0
    public var position: (Float, Float, Float) = (0, 0, 0)
    public var orientation: (Float, Float, Float, Float) = (0, 0, 0, 1)
    public var reserved2: UInt32 = 0

    public init() {}
}

public struct TcpAudioHeader: Sendable {
    public var presentationTimeNs: Int64 = 0
    public var frameCount: UInt32 = 0
    public var payloadSize: UInt32 = 0
    public var sampleRateHz: UInt32 = 48000
    public var channels: UInt16 = 2
    public var format: UInt16 = AudioSampleFormat.float32.rawValue

    public init() {}
}

// MARK: - Discovery

public enum MessageType: UInt8, Sendable {
    case serverAnnounce = 0x01
    case clientConnect = 0x02
    case serverDisconnect = 0x03
    case discoveryRequest = 0x04
    case streamIdle = 0x05    // Server → Client, ClientCapabilityFlags.controlReplies only
    case connectResult = 0x06 // Server → Client, ClientCapabilityFlags.controlReplies only
}

public struct ServerFeatureFlags {
    public static let foveatedEncoding: UInt32 = 0x00000001
    // clientFoveationPreset is an explicit headset-client override.
    public static let clientFoveation: UInt32 = 0x00000002
    public static let clientUpscaling: UInt32 = 0x00000004
    public static let headsetAudio: UInt32 = 0x00000008
    public static let streamReconfigure: UInt32 = 0x00000010
    public static let mixedRealityPassthrough: UInt32 = 0x00000020
    public static let mixedRealityAlpha: UInt32 = 0x00000040
    public static let depthOcclusion: UInt32 = 0x00000080
    public static let spatialEntity: UInt32 = 0x00000100
    public static let sceneCapture: UInt32 = 0x00000200
    public static let foveationEyeCenter: UInt32 = 0x00000400 // foveation centres follow each eye's forward direction
}

public struct ClientCapabilityFlags {
    public static let foveatedEncoding: UInt32 = 0x00000001
    public static let clientFoveation: UInt32 = 0x00000002
    public static let clientUpscaling: UInt32 = 0x00000004
    public static let audioOutput: UInt32 = 0x00000008
    public static let streamReconfigure: UInt32 = 0x00000010
    public static let mixedRealityPassthrough: UInt32 = 0x00000020
    public static let mixedRealityAlpha: UInt32 = 0x00000040
    public static let depthOcclusion: UInt32 = 0x00000080
    public static let spatialEntity: UInt32 = 0x00000100
    public static let sceneCapture: UInt32 = 0x00000200
    public static let tenBitEncoding: UInt32 = 0x00000400
    public static let foveationEyeCenter: UInt32 = 0x00000800 // decodes eye-centred foveation
    public static let controlReplies: UInt32 = 0x00001000 // handles StreamIdle and ConnectResult
}

public enum FoveationPreset: UInt32, Sendable {
    case off = 0
    case light = 1
    case medium = 2
    case high = 3
}

public enum ClientFoveationPreset: UInt32, Sendable {
    case off = 0
    case light = 1
    case medium = 2
    case high = 3
}

public enum ClientUpscalingMode: UInt32, Sendable {
    case off = 0
    case snapdragonGsr = 1
}

public enum ClientReprojectionMode: UInt32, Sendable {
    case off = 0
    case pose = 1
    case poseWarp = 2
}

public enum AudioSampleFormat: UInt16, Sendable {
    case float32 = 1
}

public struct ServerAnnounce: Sendable {
    public var type: UInt8 = MessageType.serverAnnounce.rawValue
    public var versionMajor: UInt8 = 1
    public var versionMinor: UInt8 = 0
    public var reserved: UInt8 = 0
    public var videoPort: UInt16 = OXRProtocol.videoPort
    public var trackingPort: UInt16 = OXRProtocol.trackingPort
    public var renderWidth: UInt32 = 0
    public var renderHeight: UInt32 = 0
    public var refreshRateHz: UInt32 = 0
    public var encodedWidth: UInt32 = 0
    public var encodedHeight: UInt32 = 0
    public var serverName: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )

    public var serverFeatures: UInt32 = 0
    public var audioPort: UInt32 = UInt32(OXRProtocol.audioPort)
    public var foveatedEncodingPreset: UInt32 = FoveationPreset.off.rawValue
    public var clientFoveationPreset: UInt32 = ClientFoveationPreset.off.rawValue
    public var clientUpscalingMode: UInt32 = ClientUpscalingMode.off.rawValue
    public var clientReprojectionMode: UInt32 = ClientReprojectionMode.pose.rawValue
    public var audioSampleRateHz: UInt32 = 48000
    public var foveationCenterSizeX: Float = 0
    public var foveationCenterSizeY: Float = 0
    public var foveationCenterShiftX: Float = 0
    public var foveationCenterShiftY: Float = 0
    public var foveationEdgeRatioX: Float = 1
    public var foveationEdgeRatioY: Float = 1
    public var spatialPort: UInt32 = UInt32(OXRProtocol.spatialPort)
    public var clientSharpeningPercent: UInt32 = 0 // 0-100; headset contrast-adaptive sharpen strength

    public init() {}

    public var serverNameString: String {
        withUnsafeBytes(of: serverName) { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            let len = bytes.firstIndex(of: 0) ?? 64
            return String(bytes: bytes[..<len], encoding: .utf8) ?? "Unknown"
        }
    }
}

public struct ClientConnect: Sendable {
    public var type: UInt8 = MessageType.clientConnect.rawValue
    public var versionMajor: UInt8 = OXRProtocol.versionMajor
    public var versionMinor: UInt8 = OXRProtocol.versionMinor
    public var reserved: UInt8 = 0
    public var preferredCodec: UInt32 = VideoCodec.h265.rawValue
    public var maxBitrateMbps: UInt32 = OXRProtocol.clientMaxBitrateUseServerConfig
    public var refreshRateHz: UInt32 = 0
    public var deviceName: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
    public var clientCapabilities: UInt32 = 0
    public var audioSampleRateHz: UInt32 = 48000
    public var supportedCodecs: UInt32 = 0 // 0 means legacy H.265-only
    public var reserved3: UInt32 = 0

    public init() {}

    public mutating func setDeviceName(_ name: String) {
        withUnsafeMutableBytes(of: &deviceName) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            let bytes = Array(name.utf8.prefix(63))
            for (i, b) in bytes.enumerated() {
                buf[i] = b
            }
            buf[bytes.count] = 0
        }
    }
}

// MARK: - Control replies

public enum StreamIdleReason: UInt8, Sendable {
    case noFramesSubmitted = 0
}

/// Sent about every 250 ms while no video frame has been sent, for example while the app loads.
public struct StreamIdle: Sendable {
    public var type: UInt8 = MessageType.streamIdle.rawValue
    public var reason: UInt8 = StreamIdleReason.noFramesSubmitted.rawValue

    public init() {}
}

public enum ConnectResultCode: UInt8, Sendable {
    case accepted = 0
    case busy = 1          // another client owns the session; ownerName names it
    case encoderFailed = 2 // the video encoder could not start; the server is broadcasting again
}

/// The server's reply to every ClientConnect.
public struct ConnectResult: Sendable {
    public var type: UInt8 = MessageType.connectResult.rawValue
    public var result: UInt8 = ConnectResultCode.accepted.rawValue
    public var reserved: (UInt8, UInt8) = (0, 0)
    public var ownerName: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )

    public init() {}

    public var ownerNameString: String {
        withUnsafeBytes(of: ownerName) { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            let len = bytes.firstIndex(of: 0) ?? 64
            return String(decoding: bytes[..<len], as: UTF8.self)
        }
    }
}

// MARK: - Video

public enum VideoCodec: UInt32, Sendable {
    case h265 = 0
    case h264 = 1
    case av1 = 2
}

public struct ClientCodecCapability {
    public static let h265: UInt32 = 0x00000001
    public static let h264: UInt32 = 0x00000002
    public static let av1: UInt32 = 0x00000004
}

public struct VideoPacketHeader: Sendable {
    public var frameIndex: UInt32 = 0
    public var packetIndex: UInt16 = 0
    public var totalPackets: UInt16 = 0
    public var payloadSize: UInt16 = 0
    public var flags: UInt8 = 0
    public var codec: UInt8 = 0
    public var fecGroupLastPacketPayloadSize: UInt16 = 0
    public var reserved: UInt16 = 0
    public var presentationTimeNs: Int64 = 0

    public init() {}
}

public struct VideoFlags {
    public static let keyframe: UInt8 = 0x01
    public static let endOfFrame: UInt8 = 0x02
    public static let leftEye: UInt8 = 0x04
    public static let rightEye: UInt8 = 0x08
    public static let stereo: UInt8 = 0x0C
    public static let fec: UInt8 = 0x10
    public static let renderPose: UInt8 = 0x20
    public static let alphaBlend: UInt8 = 0x40
    public static let packedAlpha: UInt8 = 0x80
}

public struct AudioPacketHeader: Sendable {
    public var presentationTimeNs: Int64 = 0
    public var frameIndex: UInt32 = 0
    public var frameCount: UInt32 = 0
    public var payloadSize: UInt32 = 0
    public var sampleRateHz: UInt32 = 48000
    public var channels: UInt16 = 2
    public var format: UInt16 = AudioSampleFormat.float32.rawValue
    public var reserved: UInt32 = 0

    public init() {}
}

public enum FEC {
    /// Number of data packets per FEC group. Must match server (Protocol.h FEC_GROUP_SIZE).
    public static let groupSize: Int = 10
}

// MARK: - Tracking

public struct TrackingPacket: Sendable {
    public var timestampNs: Int64 = 0
    public var trackingFlags: UInt32 = 0

    // Head pose
    public var headPosition: (Float, Float, Float) = (0, 0, 0)
    public var headOrientation: (Float, Float, Float, Float) = (0, 0, 0, 1) // (x, y, z, w)

    // Left controller
    public var leftControllerPos: (Float, Float, Float) = (0, 0, 0)
    public var leftControllerRot: (Float, Float, Float, Float) = (0, 0, 0, 1)

    // Right controller
    public var rightControllerPos: (Float, Float, Float) = (0, 0, 0)
    public var rightControllerRot: (Float, Float, Float, Float) = (0, 0, 0, 1)

    // Input state
    public var buttonState: UInt32 = 0
    public var leftTrigger: Float = 0
    public var rightTrigger: Float = 0
    public var leftGrip: Float = 0
    public var rightGrip: Float = 0

    // Thumbsticks
    public var leftThumbstick: (Float, Float) = (0, 0)
    public var rightThumbstick: (Float, Float) = (0, 0)

    // Eye data
    public var ipd: Float = 0
    public var eyeFov: (Float, Float, Float, Float) = (0, 0, 0, 0)

    // Measured velocities are valid only with their matching tracking flag.
    public var headLinearVelocity: (Float, Float, Float) = (0, 0, 0)
    public var headAngularVelocity: (Float, Float, Float) = (0, 0, 0)

    // Hand joints: 26 joints x 4 floats (x, y, z, radius) per hand = 832 bytes
    public var leftHandJoints: HandJointData = HandJointData()
    public var rightHandJoints: HandJointData = HandJointData()

    // Aim (pointer) pose — must stay byte-for-byte in sync with the C++ Protocol.h struct
    // (the packet is sent as a raw struct copy). Distinct from the grip pose; defaults to
    // identity for clients that don't yet populate it.
    public var leftControllerAimPos: (Float, Float, Float) = (0, 0, 0)
    public var leftControllerAimRot: (Float, Float, Float, Float) = (0, 0, 0, 1)
    public var rightControllerAimPos: (Float, Float, Float) = (0, 0, 0)
    public var rightControllerAimRot: (Float, Float, Float, Float) = (0, 0, 0, 1)

    public var stageBoundsWidth: Float = 0
    public var stageBoundsHeight: Float = 0
    public var leftControllerLinearVelocity: (Float, Float, Float) = (0, 0, 0)
    public var leftControllerAngularVelocity: (Float, Float, Float) = (0, 0, 0)
    public var rightControllerLinearVelocity: (Float, Float, Float) = (0, 0, 0)
    public var rightControllerAngularVelocity: (Float, Float, Float) = (0, 0, 0)
    public var leftControllerAimLinearVelocity: (Float, Float, Float) = (0, 0, 0)
    public var leftControllerAimAngularVelocity: (Float, Float, Float) = (0, 0, 0)
    public var rightControllerAimLinearVelocity: (Float, Float, Float) = (0, 0, 0)
    public var rightControllerAimAngularVelocity: (Float, Float, Float) = (0, 0, 0)

    // 0 = CONTROLLER_PROFILE_UNKNOWN, so the runtime picks the profile from the client name.
    // touchState is valid only with a known controllerProfile.
    public var controllerProfile: UInt32 = 0
    public var touchState: UInt32 = 0

    // Optional packed per-joint hand orientations (smallest-three 32-bit unit quaternions) and
    // per-joint validity masks (bits 0..25). Valid only when handJointOrientationsValid is set.
    public var leftHandJointOrientations: HandJointOrientationData = HandJointOrientationData()
    public var rightHandJointOrientations: HandJointOrientationData = HandJointOrientationData()
    public var leftHandJointValidMask: UInt32 = 0
    public var rightHandJointValidMask: UInt32 = 0

    public init() {}
}

public struct HandJointData: Sendable {
    // 26 joints x 4 floats = 104 floats = 416 bytes
    public var data: (
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    )

    public init() {}

    public mutating func setJoint(index: Int, x: Float, y: Float, z: Float, radius: Float) {
        withUnsafeMutableBytes(of: &data) { buf in
            let floats = buf.bindMemory(to: Float.self)
            let base = index * 4
            guard base + 3 < floats.count else { return }
            floats[base] = x
            floats[base + 1] = y
            floats[base + 2] = z
            floats[base + 3] = radius
        }
    }
}

public struct HandJointOrientationData: Sendable {
    // 26 joints x 1 packed uint32_t = 104 bytes
    public var data: (
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
        UInt32, UInt32
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0
    )

    public init() {}

    public mutating func setPackedOrientation(index: Int, packed: UInt32) {
        withUnsafeMutableBytes(of: &data) { buf in
            let values = buf.bindMemory(to: UInt32.self)
            guard index >= 0 && index < values.count else { return }
            values[index] = packed
        }
    }

    public func packedOrientation(at index: Int) -> UInt32 {
        withUnsafeBytes(of: data) { buf in
            let values = buf.bindMemory(to: UInt32.self)
            guard index >= 0 && index < values.count else { return 0 }
            return values[index]
        }
    }
}

public struct TrackingFlagsValues {
    public static let leftHandActive: UInt32 = 0x0001
    public static let rightHandActive: UInt32 = 0x0002
    public static let leftControllerActive: UInt32 = 0x0004
    public static let rightControllerActive: UInt32 = 0x0008
    public static let headLinearVelocityValid: UInt32 = 0x0010
    public static let headAngularVelocityValid: UInt32 = 0x0020
    public static let stageBoundsValid: UInt32 = 0x0040
    public static let leftControllerLinearVelocityValid: UInt32 = 0x0080
    public static let leftControllerAngularVelocityValid: UInt32 = 0x0100
    public static let rightControllerLinearVelocityValid: UInt32 = 0x0200
    public static let rightControllerAngularVelocityValid: UInt32 = 0x0400
    public static let leftControllerAimLinearVelocityValid: UInt32 = 0x0800
    public static let leftControllerAimAngularVelocityValid: UInt32 = 0x1000
    public static let rightControllerAimLinearVelocityValid: UInt32 = 0x2000
    public static let rightControllerAimAngularVelocityValid: UInt32 = 0x4000
    public static let handJointOrientationsValid: UInt32 = 0x8000
}

public struct ButtonFlags {
    public static let a: UInt32 = 0x0001
    public static let b: UInt32 = 0x0002
    public static let x: UInt32 = 0x0004
    public static let y: UInt32 = 0x0008
    public static let menu: UInt32 = 0x0010
    public static let leftThumbstick: UInt32 = 0x0020
    public static let rightThumbstick: UInt32 = 0x0040
}

// MARK: - Control Channel

public enum ControlType: UInt8, Sendable {
    case bitrateUpdate = 0x81
    case latencyReport = 0x82
    case requestKeyframe = 0x83
    case haptics = 0x84
    case nackRequest = 0x85
    case streamConfigUpdate = 0x86
    case streamConfigAck = 0x87
}

public struct StreamConfigUpdateFlags {
    public static let reconfigureDecoder: UInt32 = 0x00000001
    public static let forceKeyframe: UInt32 = 0x00000002
    public static let foveatedEncoding: UInt32 = 0x00000004
    public static let clientUpscaling: UInt32 = 0x00000008
}

public struct StreamConfigAckStatus {
    public static let ok: UInt8 = 0
    public static let rejected: UInt8 = 1
}

public struct NackRequest: Sendable {
    public var type: UInt8 = ControlType.nackRequest.rawValue
    public var reserved: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var frameIndex: UInt32 = 0
    public var packetIndexStart: UInt16 = 0
    public var totalPackets: UInt16 = 0
    public var missingBitmask: UInt64 = 0

    public init() {}
}

public struct LatencyReport: Sendable {
    public var type: UInt8 = ControlType.latencyReport.rawValue
    public var reserved: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var receiveToDecoderSubmitMs: Float = 0
    public var decodeLatencyMs: Float = 0
    public var compositorLatencyMs: Float = 0
    public var totalClientLatencyMs: Float = 0
    public var displayedFrameAgeMs: Float = 0
    public var reprojectedFrames: UInt32 = 0
    public var staleFrameReuses: UInt32 = 0
    public var renderPoseFallbacks: UInt32 = 0
    public var reprojectionMode: UInt32 = ClientReprojectionMode.off.rawValue

    public init() {}
}

public struct RequestKeyframe: Sendable {
    public var type: UInt8 = ControlType.requestKeyframe.rawValue
    public var reserved: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var reasonFlags: UInt32 = 0
    public var detail: UInt32 = 0

    public init() {}
}

public struct HapticsCommand: Sendable {
    public var type: UInt8 = ControlType.haptics.rawValue
    public var hand: UInt8 = 0
    public var reserved: (UInt8, UInt8) = (0, 0)
    public var amplitude: Float = 0
    public var durationMs: Float = 0
    public var frequency: Float = 0

    public init() {}

    /// The command in a datagram from the server, or nil for any other message.
    public static func decode(_ bytes: UnsafeRawBufferPointer) -> HapticsCommand? {
        guard bytes.count >= MemoryLayout<HapticsCommand>.size,
              bytes[0] == ControlType.haptics.rawValue else { return nil }
        return bytes.loadUnaligned(as: HapticsCommand.self)
    }
}

public struct StreamConfigUpdate: Sendable {
    public var type: UInt8 = ControlType.streamConfigUpdate.rawValue
    public var reserved: (UInt8, UInt8, UInt8) = (0, 0, 0)
    public var sequence: UInt32 = 0
    public var renderWidth: UInt32 = 0
    public var renderHeight: UInt32 = 0
    public var encodedWidth: UInt32 = 0
    public var encodedHeight: UInt32 = 0
    public var targetBitrateMbps: UInt32 = 0
    public var refreshRateHz: UInt32 = 0
    public var flags: UInt32 = 0
    public var foveatedEncodingPreset: UInt32 = FoveationPreset.off.rawValue
    public var clientUpscalingMode: UInt32 = ClientUpscalingMode.off.rawValue
    public var foveationCenterSizeX: Float = 0
    public var foveationCenterSizeY: Float = 0
    public var foveationCenterShiftX: Float = 0
    public var foveationCenterShiftY: Float = 0
    public var foveationEdgeRatioX: Float = 1
    public var foveationEdgeRatioY: Float = 1

    public init() {}
}

public struct StreamConfigAck: Sendable {
    public var type: UInt8 = ControlType.streamConfigAck.rawValue
    public var status: UInt8 = StreamConfigAckStatus.ok
    public var reserved: (UInt8, UInt8) = (0, 0)
    public var sequence: UInt32 = 0
    public var encodedWidth: UInt32 = 0
    public var encodedHeight: UInt32 = 0

    public init() {}
}

public enum KeyframeReason: UInt32, Sendable {
    case frameLoss = 0x01
    case decodeStall = 0x02
    case streamRecovery = 0x04
}

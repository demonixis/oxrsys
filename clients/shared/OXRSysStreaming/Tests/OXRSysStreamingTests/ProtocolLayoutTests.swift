// SPDX-License-Identifier: MPL-2.0

import XCTest
@testable import OXRSysStreaming

final class ProtocolLayoutTests: XCTestCase {
    func testThumbstickClickBitsMatchCppWireFormat() {
        XCTAssertEqual(ButtonFlags.leftThumbstick, 0x0020)
        XCTAssertEqual(ButtonFlags.rightThumbstick, 0x0040)
    }

    func testDiscoveryLayoutsMatchCppWireFormat() {
        XCTAssertEqual(OXRProtocol.serverAnnounceBaseSize, 92)
        XCTAssertEqual(OXRProtocol.clientConnectBaseSize, 80)
        XCTAssertEqual(OXRProtocol.latencyReportBaseSize, 20)
        XCTAssertEqual(MemoryLayout<ServerAnnounce>.size, 152)
        XCTAssertEqual(MemoryLayout<ServerAnnounce>.offset(of: \.serverFeatures), OXRProtocol.serverAnnounceBaseSize)
        XCTAssertEqual(MemoryLayout<ServerAnnounce>.offset(of: \.spatialPort), 144)
        XCTAssertEqual(MemoryLayout<ClientConnect>.size, 96)
        XCTAssertEqual(MemoryLayout<ClientConnect>.offset(of: \.clientCapabilities), OXRProtocol.clientConnectBaseSize)
        XCTAssertEqual(MemoryLayout<ClientConnect>.offset(of: \.supportedCodecs), 88)
        XCTAssertEqual(OXRProtocol.streamingMinBitrateMbps, 1)
        XCTAssertEqual(OXRProtocol.streamingMaxBitrateMbps, 200)
        XCTAssertEqual(OXRProtocol.clientMaxBitrateUseServerConfig, 0)
        XCTAssertEqual(OXRProtocol.spatialPort, 9948)
        XCTAssertEqual(MessageType.discoveryRequest.rawValue, 0x04)
        XCTAssertEqual(MessageType.streamIdle.rawValue, 0x05)
        XCTAssertEqual(MessageType.connectResult.rawValue, 0x06)
        XCTAssertEqual(ClientCapabilityFlags.controlReplies, 0x00001000)
        XCTAssertEqual(MemoryLayout<StreamIdle>.size, 2)
        XCTAssertEqual(MemoryLayout<StreamIdle>.offset(of: \.reason), 1)
        XCTAssertEqual(StreamIdleReason.noFramesSubmitted.rawValue, 0)
        XCTAssertEqual(MemoryLayout<ConnectResult>.size, 68)
        XCTAssertEqual(MemoryLayout<ConnectResult>.offset(of: \.result), 1)
        XCTAssertEqual(MemoryLayout<ConnectResult>.offset(of: \.ownerName), 4)
        XCTAssertEqual(ConnectResultCode.accepted.rawValue, 0)
        XCTAssertEqual(ConnectResultCode.busy.rawValue, 1)
        XCTAssertEqual(ConnectResultCode.encoderFailed.rawValue, 2)
        XCTAssertEqual(ServerFeatureFlags.streamReconfigure, 0x00000010)
        XCTAssertEqual(ClientCapabilityFlags.streamReconfigure, 0x00000010)
        XCTAssertEqual(ClientCapabilityFlags.tenBitEncoding, 0x00000400)
        XCTAssertEqual(VideoCodec.h264.rawValue, 1)
        XCTAssertEqual(ClientCodecCapability.h265, 0x00000001)
        XCTAssertEqual(ClientCodecCapability.h264, 0x00000002)
        XCTAssertEqual(ClientConnect().preferredCodec, VideoCodec.h265.rawValue)
        XCTAssertEqual(ClientConnect().maxBitrateMbps, OXRProtocol.clientMaxBitrateUseServerConfig)
    }

    func testHapticsCommandDecodesFromTheServerDatagram() {
        var command = HapticsCommand()
        command.hand = 1
        command.amplitude = 0.75
        command.durationMs = 40
        command.frequency = 160
        let decoded = withUnsafeBytes(of: command) { HapticsCommand.decode($0) }
        XCTAssertEqual(decoded?.hand, 1)
        XCTAssertEqual(decoded?.amplitude, 0.75)
        XCTAssertEqual(decoded?.durationMs, 40)
        XCTAssertEqual(decoded?.frequency, 160)

        // Other control messages and short datagrams are not haptics.
        XCTAssertNil([MessageType.serverDisconnect.rawValue].withUnsafeBytes { HapticsCommand.decode($0) })
        XCTAssertNil([ControlType.haptics.rawValue, 0, 0].withUnsafeBytes { HapticsCommand.decode($0) })
    }

    func testDirectDiscoveryHostValidation() {
        XCTAssertEqual(DiscoveryClient.normalizedDirectHost(" 192.168.1.20 "), "192.168.1.20")
        XCTAssertEqual(DiscoveryClient.normalizedDirectHost("studio-mac.local"), "studio-mac.local")
        XCTAssertEqual(DiscoveryClient.normalizedDirectHost("runtime.example."), "runtime.example")
        XCTAssertNil(DiscoveryClient.normalizedDirectHost(""))
        XCTAssertNil(DiscoveryClient.normalizedDirectHost("http://runtime.local"))
        XCTAssertNil(DiscoveryClient.normalizedDirectHost("runtime.local:9946"))
        XCTAssertNil(DiscoveryClient.normalizedDirectHost("bad host.local"))
        XCTAssertNil(DiscoveryClient.normalizedDirectHost("-runtime.local"))
    }

    func testDirectDiscoveryRequestsAndParsesCompleteAnnounce() throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(socket, 0)
        guard socket >= 0 else { return }
        defer { close(socket) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = OXRProtocol.controlPort.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(socket, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw XCTSkip("UDP control port \(OXRProtocol.controlPort) is already in use")
        }

        let serverFinished = expectation(description: "mock server replied")
        DispatchQueue.global(qos: .userInitiated).async {
            var request: UInt8 = 0
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    recvfrom(socket, &request, MemoryLayout<UInt8>.size, 0,
                             socketAddress, &senderLength)
                }
            }
            guard received == MemoryLayout<UInt8>.size,
                  request == MessageType.discoveryRequest.rawValue else { return }

            var announce = ServerAnnounce()
            announce.encodedWidth = 3_840
            announce.encodedHeight = 2_160
            announce.refreshRateHz = 90
            announce.serverFeatures = ServerFeatureFlags.foveatedEncoding
            withUnsafeBytes(of: &announce) { bytes in
                withUnsafePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        _ = sendto(socket, bytes.baseAddress, bytes.count, 0,
                                   socketAddress, senderLength)
                    }
                }
            }
            serverFinished.fulfill()
        }

        let clientFinished = expectation(description: "client parsed announce")
        let client = DiscoveryClient()
        client.requestServer(at: "127.0.0.1") { server in
            XCTAssertEqual(server.address, "127.0.0.1")
            XCTAssertEqual(server.announce.encodedWidth, 3_840)
            XCTAssertEqual(server.announce.encodedHeight, 2_160)
            XCTAssertEqual(server.announce.refreshRateHz, 90)
            XCTAssertEqual(server.announce.serverFeatures, ServerFeatureFlags.foveatedEncoding)
            clientFinished.fulfill()
        } onError: { message in
            XCTFail(message)
            clientFinished.fulfill()
        }

        wait(for: [serverFinished, clientFinished], timeout: 4)
        client.stop()
    }

    func testDiscoveryKeepsProbingKnownHostsUntilOneAnswers() throws {
        try checkDiscoveryProbeRetries(addAfterStarting: false)
    }

    func testDiscoveryProbesAHostResolvedWhileSearching() throws {
        try checkDiscoveryProbeRetries(addAfterStarting: true)
    }

    func testDiscoveryProbesImmediatelyWhenARouteBecomesReady() throws {
        try checkDiscoveryProbeRetries(addAfterStarting: false, announceReadyAfterFirstProbe: true)
    }

    private func checkDiscoveryProbeRetries(addAfterStarting: Bool, announceReadyAfterFirstProbe: Bool = false) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(socket, 0)
        guard socket >= 0 else { return }
        defer { close(socket) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = OXRProtocol.controlPort.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(socket, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw XCTSkip("UDP control port \(OXRProtocol.controlPort) is already in use")
        }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // Like a runtime that is still busy with a previous client, ignore the first request and
        // answer the next one.
        let serverFinished = expectation(description: "mock server answered the second probe")
        let client = DiscoveryClient()
        defer { client.stop() }
        DispatchQueue.global(qos: .userInitiated).async {
            var firstProbeAt = DispatchTime.now()
            for attempt in 0..<2 {
                var request: UInt8 = 0
                var sender = sockaddr_in()
                var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                let received = withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        recvfrom(socket, &request, MemoryLayout<UInt8>.size, 0,
                                 socketAddress, &senderLength)
                    }
                }
                guard received == MemoryLayout<UInt8>.size,
                      request == MessageType.discoveryRequest.rawValue else { return }
                if attempt == 0 {
                    firstProbeAt = .now()
                    if announceReadyAfterFirstProbe {
                        client.addProbeHost("127.0.0.1")
                    }
                    continue
                }
                if announceReadyAfterFirstProbe {
                    XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - firstProbeAt.uptimeNanoseconds,
                                      800_000_000)
                }

                var announce = ServerAnnounce()
                announce.refreshRateHz = 96
                withUnsafeBytes(of: &announce) { bytes in
                    withUnsafePointer(to: &sender) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                            _ = sendto(socket, bytes.baseAddress, bytes.count, 0,
                                       socketAddress, senderLength)
                        }
                    }
                }
                serverFinished.fulfill()
            }
        }

        let clientFinished = expectation(description: "client found the probed server")
        client.start(probeHosts: addAfterStarting ? [] : ["127.0.0.1"]) { server in
            guard server.announce.refreshRateHz == 96 else { return }
            XCTAssertEqual(server.address, "127.0.0.1")
            clientFinished.fulfill()
        }
        if addAfterStarting {
            client.addProbeHost("127.0.0.1")
        }

        wait(for: [serverFinished, clientFinished], timeout: 5)
    }

    func testVideoAndControlLayoutsMatchCppWireFormat() {
        XCTAssertEqual(MemoryLayout<VideoPacketHeader>.size, 24)
        XCTAssertEqual(MemoryLayout<VideoPacketHeader>.offset(of: \.fecGroupLastPacketPayloadSize), 12)
        XCTAssertEqual(MemoryLayout<VideoPacketHeader>.offset(of: \.reserved), 14)
        XCTAssertEqual(MemoryLayout<VideoPacketHeader>.offset(of: \.presentationTimeNs), 16)
        XCTAssertEqual(MemoryLayout<TcpRecordHeader>.size, 12)
        XCTAssertEqual(MemoryLayout<TcpVideoNalHeader>.size, 24)
        XCTAssertEqual(MemoryLayout<TcpRenderPose>.size, 48)
        XCTAssertEqual(MemoryLayout<TcpAudioHeader>.size, 24)
        XCTAssertEqual(OXRProtocol.tcpRecordMagic, 0x4f585255)
        XCTAssertEqual(MemoryLayout<AudioPacketHeader>.size, 32)
        XCTAssertEqual(MemoryLayout<LatencyReport>.size, 40)
        XCTAssertEqual(MemoryLayout<RequestKeyframe>.size, 12)
        XCTAssertEqual(MemoryLayout<HapticsCommand>.size, 16)
        XCTAssertEqual(MemoryLayout<NackRequest>.size, 24)
        XCTAssertEqual(MemoryLayout<NackRequest>.offset(of: \.frameIndex), 4)
        XCTAssertEqual(MemoryLayout<NackRequest>.offset(of: \.packetIndexStart), 8)
        XCTAssertEqual(MemoryLayout<NackRequest>.offset(of: \.totalPackets), 10)
        XCTAssertEqual(MemoryLayout<NackRequest>.offset(of: \.missingBitmask), 16)
        XCTAssertEqual(NackRequest().type, 0x85)
        XCTAssertEqual(MemoryLayout<StreamConfigUpdate>.size, 68)
        XCTAssertEqual(MemoryLayout<StreamConfigAck>.size, 16)
    }

    func testTrackingLayoutMatchesCppWireFormat() {
        XCTAssertEqual(MemoryLayout<TrackingPacket>.size, 1176)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.stride, 1176)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.headLinearVelocity), 152)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.headAngularVelocity), 164)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftHandJoints), 176)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightHandJoints), 592)
        // Aim pose appended after the hand-joint payload (must match C++ Protocol.h layout).
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftControllerAimPos), 1008)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftControllerAimRot), 1020)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightControllerAimPos), 1036)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightControllerAimRot), 1048)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.stageBoundsWidth), 1064)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.stageBoundsHeight), 1068)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftControllerLinearVelocity), 1072)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftControllerAngularVelocity), 1084)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightControllerLinearVelocity), 1096)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightControllerAngularVelocity), 1108)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftControllerAimLinearVelocity), 1120)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.leftControllerAimAngularVelocity), 1132)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightControllerAimLinearVelocity), 1144)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.rightControllerAimAngularVelocity), 1156)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.controllerProfile), 1168)
        XCTAssertEqual(MemoryLayout<TrackingPacket>.offset(of: \.touchState), 1172)
        XCTAssertEqual(TrackingFlagsValues.leftControllerActive, 0x0004)
        XCTAssertEqual(TrackingFlagsValues.rightControllerActive, 0x0008)
        XCTAssertEqual(TrackingFlagsValues.headLinearVelocityValid, 0x0010)
        XCTAssertEqual(TrackingFlagsValues.headAngularVelocityValid, 0x0020)
        XCTAssertEqual(TrackingFlagsValues.stageBoundsValid, 0x0040)
        XCTAssertEqual(TrackingFlagsValues.leftControllerLinearVelocityValid, 0x0080)
        XCTAssertEqual(TrackingFlagsValues.leftControllerAngularVelocityValid, 0x0100)
        XCTAssertEqual(TrackingFlagsValues.rightControllerLinearVelocityValid, 0x0200)
        XCTAssertEqual(TrackingFlagsValues.rightControllerAngularVelocityValid, 0x0400)
        XCTAssertEqual(TrackingFlagsValues.leftControllerAimLinearVelocityValid, 0x0800)
        XCTAssertEqual(TrackingFlagsValues.leftControllerAimAngularVelocityValid, 0x1000)
        XCTAssertEqual(TrackingFlagsValues.rightControllerAimLinearVelocityValid, 0x2000)
        XCTAssertEqual(TrackingFlagsValues.rightControllerAimAngularVelocityValid, 0x4000)
        XCTAssertEqual(VideoFlags.alphaBlend, 0x40)
        XCTAssertEqual(VideoFlags.packedAlpha, 0x80)
    }

    func testTrackingDefaultsDoNotAdvertiseBoundsOrVelocities() {
        let packet = TrackingPacket()
        XCTAssertEqual(packet.trackingFlags, 0)
        XCTAssertEqual(packet.stageBoundsWidth, 0)
        XCTAssertEqual(packet.stageBoundsHeight, 0)
        XCTAssertEqual(packet.controllerProfile, 0)
        XCTAssertEqual(packet.touchState, 0)
    }
}

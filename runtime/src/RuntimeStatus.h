// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstdint>
#include <string>

class RuntimeStatus
{
public:
    struct StreamingStats
    {
        int64_t sampleUnixMilliseconds = 0;
        uint32_t refreshRateHz = 0;
        uint32_t currentBitrateMbps = 0;
        uint32_t maxBitrateMbps = 0;
        uint32_t configuredBitrateMbps = 0;
        uint32_t renderWidth = 0;
        uint32_t renderHeight = 0;
        uint32_t encodedWidth = 0;
        uint32_t encodedHeight = 0;
        std::string videoCodec;
        std::string encoderPreset;
        bool encoder10BitActive = false;
        std::string foveatedEncodingPreset;
        std::string foveatedEncodingRequestedPreset;
        std::string foveatedEncodingStatus;
        bool foveatedEncodingActive = false;
        std::string clientFoveationPreset;
        bool clientUpscaling = false;
        std::string clientReprojectionMode;
        std::string abrMode;
        std::string abrState;
        std::string abrProfile;
        double resolutionScale = 0.0;
        double dynamicResolutionMinScale = 0.0;
        bool streamReconfigure = false;
        uint32_t streamConfigSequence = 0;
        bool passthroughEnabled = false;
        bool passthroughSupported = false;
        bool passthroughReady = false;
        std::string occlusionMode;
        bool spatialEnabled = false;
        bool headsetAudio = false;

        double serverPipelineLatencyMs = 0.0;
        double clientPipelineLatencyMs = 0.0;
        double clientReceiveToSubmitMs = 0.0;
        double clientDecodeMs = 0.0;
        double clientCompositorMs = 0.0;
        double predictionHorizonMs = 0.0;
        double displayedFrameAgeMs = 0.0;

        double encodeQueueAverageMs = 0.0;
        double encodeQueueP95Ms = 0.0;
        double encodeGpuAverageMs = 0.0;
        double encodeGpuP95Ms = 0.0;
        double encodeSubmitAverageMs = 0.0;
        double encodeSubmitP95Ms = 0.0;
        double encodeCallbackAverageMs = 0.0;
        double encodeCallbackP95Ms = 0.0;
        double encodeTotalAverageMs = 0.0;
        double encodeTotalP95Ms = 0.0;

        uint32_t encodedFramesTotal = 0;
        uint32_t encoderDroppedFramesTotal = 0;
        uint32_t replacedFramesDelta = 0;
        uint32_t keyframeRequestsDelta = 0;
        uint32_t pendingDepthMax = 0;
        uint32_t videoSendQueueDepthMax = 0;
        uint32_t videoSendDroppedFramesDelta = 0;
        uint32_t videoTcpSendFailuresDelta = 0;
        uint32_t videoUdpRetransmittedPacketsDelta = 0;
        uint32_t reprojectedFramesDelta = 0;
        uint32_t staleFrameReusesDelta = 0;
        uint32_t renderPoseFallbacksDelta = 0;
    };

    static void SetApplicationName(const std::string& applicationName);
    static void ClearApplicationName();
    static void SetIdle();
    static void SetStreaming(const std::string& transport, const std::string& clientName);
    static void SetStreamingStats(const StreamingStats& stats);

    // Connection diagnostics for Home. Each setter writes the file only when its value changes.
    // waiting_for_client: the streaming server is running and waiting for a headset.
    static void SetWaitingForClient(bool waiting);
    // Present only while a wired Link session owns the USB connection attempt.
    static void SetLinkPhase(const std::string& phase);
    // last_refused_client: the address (and device name) of the last refused ClientConnect.
    static void SetLastRefusedClient(const std::string& client);
    // last_disconnect_reason: why the last headset session ended, in short readable words.
    static void SetLastDisconnectReason(const std::string& reason);
    // last_error: the last streaming setup failure, such as an encoder initialization failure.
    static void SetLastError(const std::string& error);
    // local_network_error: set while discovery sends fail in a way that indicates the macOS
    // Local Network permission is denied for this app; empty otherwise.
    static void SetLocalNetworkError(const std::string& error);
    // peer_to_peer_link: the Wi-Fi peer-to-peer link (wifi_peer_to_peer): "off", "advertising",
    // or "connected:<interface>", such as "connected:awdl0".
    static void SetPeerToPeerLink(const std::string& link);
};

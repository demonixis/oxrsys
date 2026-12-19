// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "ClientAdmission.h"
#include "ClientLiveness.h"
#include "ControlReplies.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <chrono>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "PacketPacer.h"
#include "RuntimeSockets.h"
#include "GraphicsTypes.h"
#include "KeyframeRequestPolicy.h"
#include "NackRetransmitCache.h"
#include "StreamingAbr.h"
#include "StreamingBackend.h"
#include "StreamingFoveationSnapshot.h"
#include "StreamingFrameQueue.h"
#include "StreamingReconfigure.h"

// Shared protocol definitions
#include <Protocol.h>

class VideoEncoder;
class TrackingReceiver;
struct ConfigValues;
class PeerToPeerBridge;

namespace oxrsys::streaming_layout
{

inline oxr::protocol::FoveationPreset ParseFoveationPreset(const std::string& value)
{
    if (value == "light")
    {
        return oxr::protocol::FoveationPreset::Light;
    }
    // medium_plus travels as Medium: clients read the centre/edge parameters the
    // announce carries, and need only a non-Off preset.
    if (value == "medium" || value == "medium_plus")
    {
        return oxr::protocol::FoveationPreset::Medium;
    }
    if (value == "high")
    {
        return oxr::protocol::FoveationPreset::High;
    }
    return oxr::protocol::FoveationPreset::Off;
}

inline oxr::protocol::FoveationPresetParameters FoveationParametersForConfig(const std::string& value)
{
    if (value == "medium_plus")
    {
        return oxr::protocol::MediumPlusParameters();
    }
    return oxr::protocol::ParametersForPreset(ParseFoveationPreset(value));
}

inline oxr::protocol::FoveationLayout ConfiguredFoveationLayout(uint32_t targetEyeWidth,
                                                                uint32_t targetEyeHeight,
                                                                oxr::protocol::FoveationPreset preset,
                                                                const std::string& configPreset)
{
    return oxr::protocol::CalculateFoveationLayout(
        targetEyeWidth, targetEyeHeight, preset,
        preset == oxr::protocol::FoveationPreset::Off
            ? oxr::protocol::ParametersForPreset(preset)
            : FoveationParametersForConfig(configPreset));
}

struct StreamLayout
{
    float resolutionScale = 1.0f;
    uint32_t scaledWidth = 0;
    uint32_t scaledHeight = 0;
    uint32_t encodedWidth = 0;
    uint32_t encodedHeight = 0;
    uint32_t foveatedTargetEyeWidth = 0;
    uint32_t foveatedTargetEyeHeight = 0;
    bool foveatedEncodingActive = false;
    oxr::protocol::FoveationLayout foveationLayout = {};
    oxr::protocol::FoveationPreset foveationPreset = oxr::protocol::FoveationPreset::Off;

    uint64_t EncodedPixelCount() const
    {
        return static_cast<uint64_t>(encodedWidth) * static_cast<uint64_t>(encodedHeight);
    }
};

struct StreamLayoutState
{
    uint32_t scaledWidth = 0;
    uint32_t scaledHeight = 0;
    uint32_t encodedWidth = 0;
    uint32_t encodedHeight = 0;
    uint32_t foveatedTargetEyeWidth = 0;
    uint32_t foveatedTargetEyeHeight = 0;
    float activeResolutionScale = 0.75f;
    bool foveatedEncodingActive = false;
    oxrsys::streaming_foveation::Snapshot foveation;
    uint32_t streamConfigSequence = 0;

    uint64_t EncodedPixelCount() const
    {
        return static_cast<uint64_t>(encodedWidth) * static_cast<uint64_t>(encodedHeight);
    }
};

inline StreamLayout CalculateStreamLayout(uint32_t renderWidth,
                                          uint32_t renderHeight,
                                          float requestedScale,
                                          const std::string& foveatedEncodingPreset,
                                          bool foveatedEncodingSupported)
{
    StreamLayout layout = {};
    layout.resolutionScale = std::clamp(requestedScale, 0.25f, 1.0f);
    layout.scaledWidth = static_cast<uint32_t>(renderWidth * layout.resolutionScale);
    layout.scaledHeight = static_cast<uint32_t>(renderHeight * layout.resolutionScale);
    layout.scaledWidth = std::max((layout.scaledWidth + 15) & ~15u, 16u);
    layout.scaledHeight = std::max((layout.scaledHeight + 15) & ~15u, 16u);
    layout.encodedWidth = layout.scaledWidth * 2;
    layout.encodedHeight = layout.scaledHeight;
    layout.foveatedTargetEyeWidth = layout.scaledWidth;
    layout.foveatedTargetEyeHeight = layout.scaledHeight;

    layout.foveationPreset = ParseFoveationPreset(foveatedEncodingPreset);
    if (layout.foveationPreset != oxr::protocol::FoveationPreset::Off &&
        foveatedEncodingSupported)
    {
        const bool unscaledFoveationTarget =
            std::fabs(layout.resolutionScale - 1.0f) <= 0.001f;
        layout.foveatedTargetEyeWidth =
            unscaledFoveationTarget ? renderWidth : layout.scaledWidth;
        layout.foveatedTargetEyeHeight =
            unscaledFoveationTarget ? renderHeight : layout.scaledHeight;
        layout.foveationLayout = ConfiguredFoveationLayout(
            layout.foveatedTargetEyeWidth,
            layout.foveatedTargetEyeHeight,
            layout.foveationPreset,
            foveatedEncodingPreset);
        if (unscaledFoveationTarget &&
            oxr::protocol::IsFoveatedEncodingLayoutUsable(
                layout.foveationLayout, renderWidth, renderHeight))
        {
            layout.encodedWidth = layout.foveationLayout.optimizedEyeWidth * 2;
            layout.encodedHeight = layout.foveationLayout.optimizedEyeHeight;
            layout.foveatedEncodingActive = layout.encodedWidth < renderWidth * 2 ||
                                            layout.encodedHeight < renderHeight;
        }
        else
        {
            layout.foveatedTargetEyeWidth = layout.scaledWidth;
            layout.foveatedTargetEyeHeight = layout.scaledHeight;
            layout.foveationLayout = oxr::protocol::CalculateFoveationLayout(
                layout.foveatedTargetEyeWidth,
                layout.foveatedTargetEyeHeight,
                oxr::protocol::FoveationPreset::Off);
        }
    }
    else
    {
        layout.foveationPreset = oxr::protocol::FoveationPreset::Off;
        layout.foveationLayout = oxr::protocol::CalculateFoveationLayout(
            layout.foveatedTargetEyeWidth,
            layout.foveatedTargetEyeHeight,
            oxr::protocol::FoveationPreset::Off);
    }

    return layout;
}

inline StreamLayoutState MakeStreamLayoutState(const StreamLayout& layout,
                                               uint32_t streamConfigSequence = 0)
{
    StreamLayoutState state = {};
    state.activeResolutionScale = layout.resolutionScale;
    state.scaledWidth = layout.scaledWidth;
    state.scaledHeight = layout.scaledHeight;
    state.encodedWidth = layout.encodedWidth;
    state.encodedHeight = layout.encodedHeight;
    state.foveatedTargetEyeWidth = layout.foveatedTargetEyeWidth;
    state.foveatedTargetEyeHeight = layout.foveatedTargetEyeHeight;
    state.foveatedEncodingActive = layout.foveatedEncodingActive;
    state.foveation = oxrsys::streaming_foveation::TakeSnapshot(
        layout.foveatedEncodingActive, layout.foveationPreset, layout.foveationLayout);
    state.streamConfigSequence = streamConfigSequence;
    return state;
}

inline bool AllowAbrStreamReconfigure(const StreamLayoutState& currentLayout,
                                      const StreamLayout& candidateLayout,
                                      uint64_t baselineEncodedPixels)
{
    // Never disable active foveated encoding via ABR resolution scaling;
    // bitrate ABR continues to adapt while foveated geometry stays intact.
    if (currentLayout.foveatedEncodingActive && !candidateLayout.foveatedEncodingActive)
    {
        return false;
    }

    const uint64_t currentPixels = currentLayout.EncodedPixelCount();
    const uint64_t candidatePixels = candidateLayout.EncodedPixelCount();
    if (baselineEncodedPixels > 0 && candidatePixels > baselineEncodedPixels)
    {
        return false;
    }
    if (candidateLayout.resolutionScale < currentLayout.activeResolutionScale &&
        candidatePixels > currentPixels)
    {
        return false;
    }
    return true;
}

inline bool PendingLayoutMatchesUpdate(const StreamLayout& pendingLayout,
                                       const oxr::protocol::StreamConfigUpdate& update)
{
    return pendingLayout.encodedWidth > 0 &&
           pendingLayout.encodedHeight > 0 &&
           pendingLayout.encodedWidth == update.encodedWidth &&
           pendingLayout.encodedHeight == update.encodedHeight;
}

struct SessionConfigSnapshot
{
    oxrsys::streaming_abr::Mode abrMode = oxrsys::streaming_abr::Mode::Bitrate;
    float resolutionScale = 0.75f;
    float dynamicResolutionMinScale = 0.50f;
    std::string foveatedEncodingPreset = "off";
    bool clientUpscaling = false;
    bool liveReconfigureAllowed = false;
    uint64_t baselineEncodedPixels = 0;
    StreamLayout initialLayout = {};
    StreamLayoutState layoutState = {};
};

inline SessionConfigSnapshot BuildSessionSnapshot(
    uint32_t renderWidth,
    uint32_t renderHeight,
    float configuredResolutionScale,
    float configuredDynamicResolutionMinScale,
    const std::string& configuredAbrMode,
    const std::string& configuredFoveatedEncodingPreset,
    bool configuredClientUpscaling,
    bool foveatedEncodingSupported,
    bool reliableControlTransport,
    bool clientSupportsStreamReconfigure)
{
    SessionConfigSnapshot snapshot = {};
    snapshot.initialLayout = CalculateStreamLayout(
        renderWidth, renderHeight, configuredResolutionScale,
        configuredFoveatedEncodingPreset, foveatedEncodingSupported);
    snapshot.layoutState = MakeStreamLayoutState(snapshot.initialLayout, 0);
    snapshot.abrMode = oxrsys::streaming_abr::ParseMode(configuredAbrMode);
    snapshot.resolutionScale = snapshot.initialLayout.resolutionScale;
    snapshot.dynamicResolutionMinScale = std::clamp(
        configuredDynamicResolutionMinScale, 0.25f, snapshot.resolutionScale);
    snapshot.foveatedEncodingPreset = configuredFoveatedEncodingPreset;
    snapshot.clientUpscaling = configuredClientUpscaling;
    snapshot.baselineEncodedPixels = snapshot.initialLayout.EncodedPixelCount();
    snapshot.liveReconfigureAllowed =
        oxrsys::streaming_reconfigure::AllowsLiveReconfigure(
            reliableControlTransport, clientSupportsStreamReconfigure) &&
        !snapshot.initialLayout.foveatedEncodingActive;
    return snapshot;
}

} // namespace oxrsys::streaming_layout

namespace oxrsys::streaming_latency
{

inline bool HasFiniteFields(const oxr::protocol::LatencyReport& report)
{
    return std::isfinite(report.receiveToDecoderSubmitMs) &&
           std::isfinite(report.decodeLatencyMs) &&
           std::isfinite(report.compositorLatencyMs) &&
           std::isfinite(report.totalClientLatencyMs) &&
           std::isfinite(report.displayedFrameAgeMs);
}

inline bool UpdateClientPipelineLatencyEwma(float& pipelineLatencyMs,
                                            const oxr::protocol::LatencyReport& report)
{
    if (!HasFiniteFields(report))
    {
        return false;
    }

    const float previous = std::isfinite(pipelineLatencyMs) ? pipelineLatencyMs : 0.0f;
    const float smoothed = previous * 0.8f + report.totalClientLatencyMs * 0.2f;
    if (!std::isfinite(smoothed))
    {
        return false;
    }

    pipelineLatencyMs = smoothed;
    return true;
}

inline float ComputePredictionHorizonMs(float serverPipelineLatencyMs,
                                        float clientPipelineLatencyMs)
{
    if (!std::isfinite(serverPipelineLatencyMs) || !std::isfinite(clientPipelineLatencyMs))
    {
        return 0.0f;
    }

    const float horizonMs = serverPipelineLatencyMs + clientPipelineLatencyMs;
    if (!std::isfinite(horizonMs))
    {
        return std::signbit(horizonMs) ? 0.0f : 80.0f;
    }

    return std::clamp(horizonMs, 0.0f, 80.0f);
}

} // namespace oxrsys::streaming_latency

/**
 * Streaming server that broadcasts its presence and streams VR content
 * to a connected headset client (Quest, Pico, etc.).
 *
 * Lifecycle:
 * 1. Start() → begins broadcasting ServerAnnounce on UDP
 * 2. Client responds with ClientConnect → stops broadcasting, marks connected
 * 3. SendFrame() called each EndFrame → encodes and streams video
 * 4. TrackingReceiver feeds pose data into InputManager
 * 5. Stop() → cleans up
 */
class StreamingServer final : public StreamingBackend
{
public:
    enum class State
    {
        Stopped,
        Broadcasting,
        Connected,
    };

    StreamingServer();
    ~StreamingServer() override;

    // Non-copyable
    StreamingServer(const StreamingServer&) = delete;
    StreamingServer& operator=(const StreamingServer&) = delete;

    // Start broadcasting and listening for clients
    bool Start(uint32_t renderWidth, uint32_t renderHeight, uint32_t refreshRateHz) override;
    // Idempotent and retryable. False means an encoder callback still owns a
    // FrameSource; the server and encoder stay alive until a later retry.
    bool Stop(std::chrono::nanoseconds timeout = std::chrono::milliseconds(500)) override;

    // Queue a rendered frame for asynchronous latest-frame-only encoding.
    // The source owns backend graphics resources until the frame is encoded,
    // dropped, or replaced by a newer pending frame.
    //
    // renderHeadOrientation (xyzw) / renderHeadPosition (xyz) are the exact head pose the
    // application rendered this frame for (from xrLocateViews). When provided, the frame is tagged
    // with it so the headset client reprojects against the pose the pixels were drawn with, instead
    // of a later re-prediction. Pass nullptr to fall back to the latest predicted pose.
    void SendFrame(FrameSource frameSource,
                   const float* renderHeadOrientation = nullptr,
                   const float* renderHeadPosition = nullptr) override;

    // Set the platform graphics device for VideoEncoder initialization.
    void SetGraphicsContext(const GraphicsContext& graphicsContext) override { graphicsContext_ = graphicsContext; }
    void SetGraphicsDevice(void* graphicsDevice) { SetGraphicsContext(GraphicsContext::Metal(graphicsDevice)); }
    void SetMetalDevice(void* metalDevice) { SetGraphicsDevice(metalDevice); }

    // Check if a client is connected
    bool IsClientConnected() const override { return state_.load() == State::Connected; }
    bool SendHaptics(const oxr::protocol::HapticsCommand& command) override
    {
        return SendControlPayload(&command, sizeof(command));
    }
    State GetState() const { return state_.load(); }
    uint32_t GetTargetRefreshRateHz() const override { return targetRefreshRateHz_.load(); }

    // Get the connected client info
    std::string GetClientName() const override;

    // Access to tracking receiver (for InputManager integration)
    TrackingReceiver* GetTrackingReceiver() override { return trackingReceiver_.get(); }

private:
    using SocketHandle = oxrsys::runtime_socket::SocketHandle;

    struct EncodedNalUnit
    {
        std::vector<uint8_t> tcpPayload; // TcpVideoNalHeader followed by Annex-B NAL bytes
        bool isKeyframe = false;
    };

    struct EncodedVideoFrame
    {
        uint32_t frameIndex = 0;
        int64_t timestampNs = 0;
        oxr::protocol::VideoCodec codec = oxr::protocol::VideoCodec::H265;
        bool alphaBlend = false;
        bool packedAlpha = false;
        bool hasPose = false;
        float headPosition[3] = {};
        float headOrientation[4] = {0, 0, 0, 1};
        std::vector<EncodedNalUnit> nals;
    };

    struct CallbackAccess
    {
        std::mutex mutex;
        StreamingServer* server = nullptr;
        bool accepting = false;
    };

    using StreamLayout = oxrsys::streaming_layout::StreamLayout;
    using StreamLayoutState = oxrsys::streaming_layout::StreamLayoutState;

    struct ActiveSessionConfig
    {
        oxrsys::streaming_abr::Mode abrMode = oxrsys::streaming_abr::Mode::Bitrate;
        float resolutionScale = 0.75f;
        float dynamicResolutionMinScale = 0.50f;
        std::string foveatedEncodingPreset = "off";
        bool clientUpscaling = false;
        uint64_t baselineEncodedPixels = 0;
    };

    struct PacketDispatchState
    {
        std::mutex mutex;
        std::mutex sendMutex;
        std::string clientIp;
        SocketHandle videoSocket = oxrsys::runtime_socket::InvalidSocket;
        bool videoUsesTcp = false;
        bool acceptingPackets = false;

        // Recently sent packets for NACK retransmission
        oxrsys::NackRetransmitCache nackCache;
    };

    void BroadcastThread();
    void ControlThread();
    void EncodeThread();
    void VideoSendThread();
    void TcpControlThread();
    void TcpVideoThread();
    void TcpTrackingThread();
    void TcpSpatialThread();
    std::string GetLocalIpAddress() const;
    oxr::protocol::ServerAnnounce BuildServerAnnounce(bool reliableControlTransport) const;
    void ReleaseStreamingFrame(StreamingFrame& frame);
    void HandleClientConnect(const oxr::protocol::ClientConnect& clientConnect,
                             const sockaddr_in& clientAddr);
    void HandleUsbClientConnect(const oxr::protocol::ClientConnect& clientConnect);
    // A repeated ClientConnect from the connected client with unchanged parameters keeps the
    // running encoder and forces one IDR. Returns false when the normal connect must run.
    bool KeepStreamForRepeatedConnect(const oxr::protocol::ClientConnect& clientConnect,
                                      bool usbAdb, uint16_t clientPort, bool peerToPeer = false);
    // Called under disconnectMutex_ when encoder initialization fails after partial connect state
    // was installed, returning the server cleanly to Broadcasting (unless Stop() is in flight).
    void ResetFailedConnectLocked();
    // True when a UDP datagram on CONTROL_PORT came from the active PeerToPeerBridge socket.
    bool IsPeerToPeerSource(const sockaddr_in& clientAddr, std::string* interfaceName = nullptr) const;
    // reason is the short readable cause reported as last_disconnect_reason.
    void HandleClientDisconnect(const std::string& reason);
    // Watchdog: if a connected client stops sending tracking (e.g. killed abruptly on the
    // WiFi/UDP path, which sends no disconnect), resume broadcasting so a new client can find us.
    // Runs from the control thread, never from the frame path.
    void CheckClientLiveness(int64_t nowNs);
    // Control thread only: StreamIdle to a CLIENT_CAPABILITY_CONTROL_REPLIES client while no video
    // has been sent for kStreamIdleIntervalNs (see ControlReplies.h).
    void SendStreamIdleIfDue(int64_t nowNs);
    // Replies to a ClientConnect from a CLIENT_CAPABILITY_CONTROL_REPLIES client: to wifiAddr, or
    // over the USB ADB control socket when wifiAddr is null.
    void SendConnectResult(const oxr::protocol::ClientConnect& clientConnect,
                           oxr::protocol::ConnectResultCode result,
                           const std::string& ownerName,
                           const sockaddr_in* wifiAddr);
    void ResetClientLiveness();
    oxrsys::ClientLivenessMonitor clientLiveness_;
    // Guarded by clientMutex_ (WiFi control and USB control threads): which address was
    // last refused a ClientConnect and when that was last logged (see ClientAdmission.h).
    oxrsys::ClientAdmissionState clientAdmission_;
    void HandleLatencyReport(const oxr::protocol::LatencyReport& report);
    void HandleKeyframeRequest(const oxr::protocol::RequestKeyframe& request);
    void ResetKeyframeRequests();
    void HandleStreamConfigAck(const oxr::protocol::StreamConfigAck& ack);
    void HandleNackRequest(const oxr::protocol::NackRequest& request);
    void HandleControlPayload(const uint8_t* data, size_t size);
    void UpdatePredictionHorizon();
    void TickPendingStreamConfigTimeout(int64_t nowNs);
    void MaybeRequestStreamReconfigure(float targetResolutionScale);
    void ApplyPendingStreamConfigLocked(const oxr::protocol::StreamConfigUpdate& update,
                                        const StreamLayout& pendingLayout);
    void ResetPendingStreamConfigLocked();
    StreamLayout ResetStreamLayoutFromConfig(const ConfigValues& config);
    void ResetStreamLayoutIfBroadcasting();
    void SetActiveSessionConfig(const ActiveSessionConfig& config);
    ActiveSessionConfig GetActiveSessionConfig() const;
    StreamLayoutState GetStreamLayoutState() const;
    std::shared_ptr<CallbackAccess> GetCallbackAccess();
    std::shared_ptr<CallbackAccess> RenewCallbackAccess();
    void InvalidateCallbackAccess();
    static void InvalidateCallbackAccess(const std::shared_ptr<CallbackAccess>& access);
    bool SendControlPayload(const void* payload, size_t payloadSize);
    void QueueEncodedVideoFrame(EncodedVideoFrame frame);
    static bool HasKeyframeNal(const EncodedVideoFrame& frame);
    // An encoded P-frame was not sent: every later P-frame references it, so the next encoded
    // frame must be an IDR unless a keyframe newer than the dropped frame is already queued.
    void ForceKeyframeAfterDrop();
    void ClearVideoSendQueue();
    void SendEncodedVideoFrame(const EncodedVideoFrame& frame);
    void SendRenderPosePacket(const EncodedVideoFrame& frame);
    // Keeps the Mac from idle-sleeping while a headset is connected. Called from the control
    // threads and Stop, never from the frame path.
    void HoldIdleSleepAssertion();
    void ReleaseIdleSleepAssertion();
    bool StartUsbTcpListeners();
    void SendUsbDisconnectBestEffort();
    void SendWifiDisconnectBestEffort();
    bool WifiDiscoveryHeld() const;
    void StopUsbTcpSockets();

    std::atomic<State> state_{State::Stopped};
    bool localNetworkErrorLogged_ = false; // broadcast thread only

    // Server config
    uint32_t renderWidth_ = 0;
    uint32_t renderHeight_ = 0;
    bool foveatedEncodingSupported_ = false;
    mutable std::mutex streamLayoutMutex_;
    StreamLayoutState streamLayout_;
    uint32_t refreshRateHz_ = 90;
    std::atomic_bool clientFoveatedEncodingActive_{false};
    std::atomic_bool tenBitEncodingRequested_{false};
    std::atomic_bool tenBitEncodingActive_{false};
    std::atomic_bool packedAlphaActive_{false};
    std::atomic_bool clientSupportsFoveatedEncoding_{false};
    std::atomic_bool clientSupportsFoveationEyeCenter_{false};
    std::atomic_bool clientSupportsStreamReconfigure_{false};
    std::atomic_bool clientSupportsMixedRealityPassthrough_{false};
    std::atomic_bool clientSupportsMixedRealityAlpha_{false};
    std::atomic_bool clientSupportsSpatialEntity_{false};
    std::atomic_bool clientSupportsControlReplies_{false};
    std::atomic<int64_t> lastVideoSentNs_{0};
    int64_t lastStreamIdleSentNs_ = 0; // control thread only
    std::atomic_bool appSubmittedAlphaBlendFrame_{false};
    std::atomic<oxr::protocol::VideoCodec> activeVideoCodec_{oxr::protocol::VideoCodec::H265};
    std::atomic<uint32_t> targetRefreshRateHz_{90};
    std::atomic<float> clientPipelineLatencyMs_{18.0f};
    std::atomic<float> serverPipelineLatencyMs_{10.0f};
    std::atomic<float> clientReceiveToSubmitMs_{0.0f};
    std::atomic<float> clientDecodeLatencyMs_{0.0f};
    std::atomic<float> clientCompositorLatencyMs_{0.0f};

    // Adaptive bitrate state
    std::atomic<uint32_t> configMaxBitrateMbps_{50};
    std::atomic<uint32_t> currentBitrateMbps_{50};
    std::mutex abrMutex_;
    uint32_t lastKeyframeRequestCountForAbr_ = 0;
    uint32_t lastVideoSendDroppedFrameCountForAbr_ = 0;
    uint32_t lastEncoderDroppedFrameCountForAbr_ = 0;
    uint64_t lastUdpRetransmitsForAbr_ = 0;
    uint64_t lastSubmittedFrameCountForAbr_ = 0;
    int64_t lastAbrReportTimeNs_ = 0;
    oxrsys::streaming_abr::Controller abrController_;
    std::mutex abrStateMutex_;
    std::string abrModeName_ = "bitrate";
    std::string abrStateName_ = "stable";
    std::string abrProfileName_ = "bitrate_only";
    mutable std::mutex activeSessionConfigMutex_;
    ActiveSessionConfig activeSessionConfig_;
    std::atomic<uint32_t> pendingStreamConfigSequence_{0};
    std::mutex streamConfigMutex_;
    oxr::protocol::StreamConfigUpdate pendingStreamConfigUpdate_ = {};
    StreamLayout pendingStreamLayout_ = {};
    oxrsys::streaming_reconfigure::PendingState streamConfigPending_;
    std::atomic<float> clientDisplayedFrameAgeMs_{0.0f};
    std::atomic<uint32_t> clientReprojectedFramesDelta_{0};
    std::atomic<uint32_t> clientStaleFrameReusesDelta_{0};
    std::atomic<uint32_t> clientRenderPoseFallbacksDelta_{0};
    std::atomic<oxr::protocol::ClientReprojectionMode> clientReprojectionMode_{
        oxr::protocol::ClientReprojectionMode::Off};

    // Sockets
    SocketHandle broadcastSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle controlSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle videoSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpControlListenSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpVideoListenSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpTrackingListenSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpSpatialListenSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpControlClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpVideoClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpTrackingClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
    SocketHandle tcpSpatialClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
    std::mutex tcpSocketMutex_;
    std::mutex disconnectMutex_;
    std::mutex stopMutex_;
    std::mutex broadcastThreadMutex_;
    std::mutex callbackAccessMutex_;
    std::shared_ptr<CallbackAccess> callbackAccess_;
    bool wifiEnabled_ = true;
    bool usbAdbEnabled_ = true;
    std::atomic_bool clientUsesUsbAdb_{false};
    std::atomic_bool clientUsesUsbNetwork_{false};
    std::atomic_bool clientUsesAvpUsb_{false};
    std::atomic_bool clientUsesPeerToPeer_{false};

    // Client info
    std::string clientIp_;
    uint16_t clientPort_ = 0;
    std::string clientName_;
    oxr::protocol::ClientConnect connectedClientConnect_ = {}; // what the encoder was built for
    bool repeatedConnectLogged_ = false;
    mutable std::mutex clientMutex_;

    // Threads
    std::thread broadcastThread_;
    std::thread controlThread_;
    std::thread encodeThread_;
    std::thread videoSendThread_;
    std::thread tcpControlThread_;
    std::thread tcpVideoThread_;
    std::thread tcpTrackingThread_;
    std::thread tcpSpatialThread_;
    std::atomic<bool> running_{false};
    StreamingFrameQueue frameQueue_;
    std::shared_ptr<PacketDispatchState> packetDispatchState_;
    std::atomic<uint32_t> pendingFrameDepthMax_{0};
    std::atomic<uint32_t> replacedFrameCount_{0};
    std::atomic<uint32_t> requestKeyframeCount_{0};
    // Set when an IDR should be forced; the encode thread consumes it before the next frame.
    std::atomic<bool> keyframeForcePending_{false};
    std::mutex keyframeMutex_;
    oxrsys::KeyframeRequestCoalescer keyframeCoalescer_; // guarded by keyframeMutex_
    std::atomic<uint32_t> requestKeyframeTotalForAbr_{0};
    std::atomic<uint32_t> encoderDroppedFramesTotalForAbr_{0};
    std::atomic<uint64_t> submittedFramesTotalForAbr_{0};
    std::atomic<uint32_t> videoSendQueueDepthMax_{0};
    std::atomic<uint32_t> videoSendDroppedFrames_{0};
    std::atomic<uint32_t> videoSendDroppedFramesTotalForAbr_{0};
    std::atomic<uint32_t> videoTcpSendFailures_{0};
    std::atomic<uint32_t> videoUdpRetransmittedPackets_{0};
    std::atomic<uint64_t> videoUdpRetransmittedPacketsTotalForAbr_{0};
    // Packet pacing (send_pacing_ms): true while a frame newer than the one being
    // sent is queued, so the pacer sends the rest of the current frame at once.
    std::atomic<bool> videoSendNewerFrameQueued_{false};
    std::atomic<uint32_t> videoPacedFlushes_{0};
    std::atomic<uint32_t> videoUdpSendFailures_{0};
    std::atomic<uint32_t> videoPacingMaxLatenessUs_{0};
    oxrsys::streaming::PacketPacingConfig videoPacingConfig_; // video send thread only
    std::atomic<float> videoPacingWindowMsForLog_{0.0f};
    std::atomic<float> videoPacingKeyframeWindowMsForLog_{0.0f};
    uint32_t videoPacingConfigAge_ = 0;
    std::mutex videoSendMutex_;
    std::condition_variable videoSendCv_;
    std::deque<EncodedVideoFrame> videoSendQueue_;
    static constexpr size_t MaxVideoSendQueueFrames = 2;
    std::mutex encoderMutex_;
    std::mutex sleepAssertionMutex_;
    uint32_t sleepAssertionId_ = 0; // IOPMAssertionID; 0 while none is held

    void SendNalUnit(const std::shared_ptr<PacketDispatchState>& dispatchState,
                     uint32_t frameIndex, const uint8_t* data, size_t size,
                     bool isKeyframe, bool alphaBlend, bool packedAlpha, int64_t timestampNs,
                     oxr::protocol::VideoCodec codec,
                     oxrsys::streaming::PacketPacer* pacer = nullptr,
                     uint8_t eyes = oxr::protocol::VIDEO_FLAG_STEREO);
    // Sends one UDP datagram of the video stream after the pacer says it is due,
    // and counts a failed send (EAGAIN/ENOBUFS drops the packet before the radio).
    void SendPacedVideoDatagram(SocketHandle socket, const uint8_t* data, size_t size,
                                const sockaddr_in& destAddr,
                                oxrsys::streaming::PacketPacer* pacer);
    static bool SendTcpRecord(SocketHandle socket, oxr::protocol::TcpRecordType type,
                              const void* payload, size_t payloadSize);
    static bool SendTcpRecordParts(SocketHandle socket, oxr::protocol::TcpRecordType type,
                                   const void* firstPayload, size_t firstPayloadSize,
                                   const void* secondPayload, size_t secondPayloadSize);
    static void MarkTcpVideoSendFailed(const std::shared_ptr<PacketDispatchState>& dispatchState,
                                       SocketHandle socket);

    // Sub-components
    std::shared_ptr<VideoEncoder> encoder_;
    std::unique_ptr<TrackingReceiver> trackingReceiver_;
    // wifi_peer_to_peer with transport "wifi": relays a Wi-Fi peer-to-peer link over loopback.
    std::unique_ptr<PeerToPeerBridge> peerToPeerBridge_;
    std::atomic<bool> peerToPeerLinkReady_{false};
    std::atomic<int64_t> wifiDiscoveryHoldUntilNs_{0};
    GraphicsContext graphicsContext_ = {};

    // Frame sending state
    std::atomic<uint32_t> frameIndex_{0};
};

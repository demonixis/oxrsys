// SPDX-License-Identifier: MPL-2.0

#include "StreamingServer.h"
#include "CompositionLayerAlpha.h"
#include "Config.h"
#include "EncodedFrameStats.h"
#include "PeerToPeerBridge.h"
#include "PeerToPeerFraming.h"
#include "RuntimePlatform.h"
#include "RuntimeSockets.h"
#include "RuntimeStatus.h"
#include "StreamingTransportPolicy.h"
#include "Swapchain.h"
#include "TrackingReceiver.h"
#include "VideoCodecSelection.h"
#include "VideoEncoder.h"
#include <Foveation.h>
#include <FecCodec.h>

#include <spdlog/spdlog.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cerrno>
#include <cstddef>
#include <cstring>
#include <cstdlib>
#include <exception>
#include <limits>
#include <bit>
#include <numeric>
#include <system_error>
#include <thread>
#include <unordered_set>
#include <utility>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <ifaddrs.h>
#include <net/if.h>

namespace
{

using Clock = std::chrono::steady_clock;
using SocketHandle = oxrsys::runtime_socket::SocketHandle;

#if defined(MSG_DONTWAIT)
constexpr int kBestEffortSendFlags = MSG_DONTWAIT;
#else
constexpr int kBestEffortSendFlags = 0;
#endif

constexpr auto kTcpSendDeadline = std::chrono::milliseconds(100);
constexpr auto kTcpSendRetrySleep = std::chrono::milliseconds(1);
constexpr int64_t kStreamConfigAckTimeoutNs =
    std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::milliseconds(500)).count();
constexpr uint32_t kStreamConfigMaxRetries = 2;
// A refused ClientConnect is logged at most this often per address: the desktop
// simulator retries every second when it auto-connects.
constexpr int64_t kClientAdmissionLogIntervalNs =
    std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::seconds(5)).count();
// Treat a connected client as gone if it sends no tracking for this long (abrupt UDP kill).
constexpr int64_t kClientLivenessTimeoutNs =
    std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::seconds(3)).count();
// The control thread wakes at least this often to run the liveness check and send StreamIdle.
constexpr long kControlReceiveTimeoutUs = 100 * 1000;
// A USB reader waiting on a silent stream checks this often for a newer connection.
constexpr long kUsbReadPollTimeoutUs = 250 * 1000;

int64_t SteadyClockNowNs()
{
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        Clock::now().time_since_epoch()).count();
}

size_t BoundedStringLength(const char* value, size_t capacity)
{
    size_t length = 0;
    while (length < capacity && value[length] != '\0')
    {
        length++;
    }
    return length;
}

oxr::protocol::ClientFoveationPreset ParseClientFoveationPreset(const std::string& value)
{
    if (value == "light")
    {
        return oxr::protocol::ClientFoveationPreset::Light;
    }
    if (value == "medium")
    {
        return oxr::protocol::ClientFoveationPreset::Medium;
    }
    if (value == "high")
    {
        return oxr::protocol::ClientFoveationPreset::High;
    }
    return oxr::protocol::ClientFoveationPreset::Off;
}

oxr::protocol::ClientReprojectionMode ParseClientReprojectionMode(const std::string& value)
{
    if (value == "off")
    {
        return oxr::protocol::ClientReprojectionMode::Off;
    }
    if (value == "pose_warp")
    {
        return oxr::protocol::ClientReprojectionMode::PoseWarp;
    }
    return oxr::protocol::ClientReprojectionMode::Pose;
}

const char* ClientReprojectionModeName(oxr::protocol::ClientReprojectionMode mode)
{
    switch (mode)
    {
        case oxr::protocol::ClientReprojectionMode::Off:
            return "off";
        case oxr::protocol::ClientReprojectionMode::PoseWarp:
            return "pose_warp";
        case oxr::protocol::ClientReprojectionMode::Pose:
        default:
            return "pose";
    }
}

bool HasClientFoveationOverride(const std::string& value)
{
    return value == "off" || value == "light" || value == "medium" || value == "high";
}

bool PlatformSupportsFoveatedEncoding()
{
#if defined(__APPLE__)
    return true;
#else
    return false;
#endif
}

bool HasClientCapability(const oxr::protocol::ClientConnect& clientConnect, uint32_t flag)
{
    return (clientConnect.clientCapabilities & flag) != 0;
}

const char* VideoCodecName(oxr::protocol::VideoCodec codec)
{
    switch (codec)
    {
        case oxr::protocol::VideoCodec::H264:
            return "h264";
        case oxr::protocol::VideoCodec::AV1:
            return "av1";
        case oxr::protocol::VideoCodec::H265:
        default:
            return "h265";
    }
}

VideoEncoder::FoveationSettings BuildEncoderFoveationSettings(
    bool enabled,
    const oxr::protocol::FoveationLayout& layout)
{
    VideoEncoder::FoveationSettings settings = {};
    settings.enabled = enabled;
    settings.targetEyeWidth = layout.targetEyeWidth;
    settings.targetEyeHeight = layout.targetEyeHeight;
    settings.eyeWidthRatio = layout.eyeWidthRatio;
    settings.eyeHeightRatio = layout.eyeHeightRatio;
    settings.centerSizeX = layout.parameters.centerSizeX;
    settings.centerSizeY = layout.parameters.centerSizeY;
    settings.centerShiftX = layout.parameters.centerShiftX;
    settings.centerShiftY = layout.parameters.centerShiftY;
    settings.edgeRatioX = layout.parameters.edgeRatioX;
    settings.edgeRatioY = layout.parameters.edgeRatioY;
    return settings;
}

bool IsGraphicsContextValid(const GraphicsContext& context)
{
    switch (context.api)
    {
        case GraphicsApi::Metal:
            return context.metalDevice != nullptr;
        case GraphicsApi::Vulkan:
            return context.vulkan.device != nullptr;
    }
    return false;
}

bool SendAll(SocketHandle socket, const void* data, size_t size)
{
    const auto* bytes = static_cast<const uint8_t*>(data);
    size_t sentTotal = 0;
    auto sendDeadline = Clock::now() + kTcpSendDeadline;
    while (sentTotal < size)
    {
        int sent = oxrsys::runtime_socket::Send(socket, bytes + sentTotal, size - sentTotal, 0);
        if (sent < 0)
        {
            if (oxrsys::runtime_socket::IsInterruptedOrWouldBlock())
            {
                if (Clock::now() >= sendDeadline)
                {
                    return false;
                }
                std::this_thread::sleep_for(kTcpSendRetrySleep);
                continue;
            }
            return false;
        }
        if (sent == 0)
        {
            return false;
        }
        sentTotal += static_cast<size_t>(sent);
        sendDeadline = Clock::now() + kTcpSendDeadline;
    }
    return true;
}

// The USB reader sockets carry a receive timeout (kUsbReadPollTimeoutUs). Each time a read times
// out, a connection waiting on the listener supersedes this one: a half-open ADB stream from a
// headset that vanished must not keep its reader thread from accepting the next client.
bool ReadAll(SocketHandle socket, void* data, size_t size, SocketHandle supersedingListener)
{
    auto* bytes = static_cast<uint8_t*>(data);
    size_t receivedTotal = 0;
    while (receivedTotal < size)
    {
        int received = oxrsys::runtime_socket::Receive(
            socket, bytes + receivedTotal, size - receivedTotal, 0);
        if (received < 0)
        {
            if (oxrsys::runtime_socket::IsInterruptedOrWouldBlock())
            {
                if (oxrsys::runtime_socket::SelectOneReadable(supersedingListener, 0, 0) > 0)
                {
                    return false;
                }
                continue;
            }
            return false;
        }
        if (received == 0)
        {
            return false;
        }
        receivedTotal += static_cast<size_t>(received);
    }
    return true;
}

bool ReadTcpRecord(SocketHandle socket, oxr::protocol::TcpRecordHeader& header,
                   std::vector<uint8_t>& payload, SocketHandle supersedingListener)
{
    if (!ReadAll(socket, &header, sizeof(header), supersedingListener))
    {
        return false;
    }
    if (header.magic != oxr::protocol::TCP_RECORD_MAGIC ||
        header.version != oxr::protocol::TCP_RECORD_VERSION ||
        header.payloadSize > oxr::protocol::TCP_MAX_RECORD_PAYLOAD)
    {
        return false;
    }

    payload.clear();
    payload.resize(header.payloadSize);
    if (header.payloadSize == 0)
    {
        return true;
    }
    return ReadAll(socket, payload.data(), payload.size(), supersedingListener);
}

void ConfigureTcpSocket(SocketHandle socket)
{
    oxrsys::runtime_socket::SetTcpNoDelay(socket);
    oxrsys::runtime_socket::SetNoSigpipe(socket);
    oxrsys::runtime_socket::SetSendTimeout(socket, 0, 100000);
}

void CloseTcpSocket(SocketHandle& socket)
{
    oxrsys::runtime_socket::ShutdownAndClose(socket);
}

void JoinWorkerThread(std::thread& worker, const char* name)
{
    if (!worker.joinable())
    {
        return;
    }
    if (worker.get_id() == std::this_thread::get_id())
    {
        spdlog::warn("StreamingServer: {} thread requested its own shutdown; detaching", name);
        worker.detach();
        return;
    }
    try
    {
        worker.join();
    }
    catch (const std::system_error& error)
    {
        spdlog::warn("StreamingServer: failed to join {} thread: {}", name, error.what());
        if (worker.joinable())
        {
            worker.detach();
        }
    }
}

SocketHandle CreateLoopbackListener(uint16_t port)
{
    SocketHandle listenSocket = oxrsys::runtime_socket::Create(AF_INET, SOCK_STREAM, 0);
    if (!oxrsys::runtime_socket::IsValid(listenSocket))
    {
        return oxrsys::runtime_socket::InvalidSocket;
    }

    oxrsys::runtime_socket::SetReuseAddress(listenSocket);

    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listenSocket, (sockaddr*)&addr, sizeof(addr)) < 0)
    {
        oxrsys::runtime_socket::Close(listenSocket);
        return oxrsys::runtime_socket::InvalidSocket;
    }

    if (listen(listenSocket, 1) < 0)
    {
        oxrsys::runtime_socket::Close(listenSocket);
        return oxrsys::runtime_socket::InvalidSocket;
    }

    return listenSocket;
}

SocketHandle AcceptWithTimeout(SocketHandle listenSocket)
{
    int ready = oxrsys::runtime_socket::SelectOneReadable(listenSocket, 1, 0);
    if (ready <= 0)
    {
        return oxrsys::runtime_socket::InvalidSocket;
    }

    SocketHandle clientSocket = oxrsys::runtime_socket::Accept(listenSocket);
    if (oxrsys::runtime_socket::IsValid(clientSocket))
    {
        ConfigureTcpSocket(clientSocket);
    }
    return clientSocket;
}

struct MetricSummary
{
    double average = 0.0;
    double p50 = 0.0;
    double p95 = 0.0;
    size_t count = 0;
};

MetricSummary Summarize(std::vector<double>& values)
{
    MetricSummary summary = {};
    if (values.empty())
    {
        return summary;
    }

    std::sort(values.begin(), values.end());
    summary.count = values.size();
    summary.average = std::accumulate(values.begin(), values.end(), 0.0) / summary.count;

    auto percentile = [&values](double p) {
        size_t index = static_cast<size_t>(std::clamp(p, 0.0, 1.0) * (values.size() - 1));
        return values[index];
    };

    summary.p50 = percentile(0.50);
    summary.p95 = percentile(0.95);
    return summary;
}

class TelemetryWindow
{
public:
    void Add(double sample)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        samples_.push_back(sample);
    }

    MetricSummary Consume()
    {
        std::vector<double> samples;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            samples.swap(samples_);
        }
        return Summarize(samples);
    }

private:
    std::mutex mutex_;
    std::vector<double> samples_;
};

struct EncodeTelemetry
{
    TelemetryWindow queueWaitMs;
    TelemetryWindow gpuCopyMs;
    TelemetryWindow encodeSubmitMs;
    TelemetryWindow callbackLatencyMs;
    TelemetryWindow totalPipelineMs;
    std::mutex frameBytesMutex;
    std::vector<size_t> frameBytes;
    std::mutex logMutex;
    Clock::time_point lastLogTime = Clock::now();
};

bool HasUsbAncestor(io_registry_entry_t entry)
{
    io_registry_entry_t current = entry;
    IOObjectRetain(current);
    for (int depth = 0; depth < 64; ++depth)
    {
        if (IOObjectConformsTo(current, "IOUSBHostDevice") != 0 ||
            IOObjectConformsTo(current, "IOUSBDevice") != 0)
        {
            IOObjectRelease(current);
            return true;
        }
        io_registry_entry_t parent = IO_OBJECT_NULL;
        const kern_return_t status =
            IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent);
        IOObjectRelease(current);
        if (status != KERN_SUCCESS || parent == IO_OBJECT_NULL)
        {
            return false;
        }
        current = parent;
    }
    IOObjectRelease(current);
    return false;
}

std::unordered_set<std::string> EnumerateWiredUsbEthernetInterfaceNames()
{
    std::unordered_set<std::string> names;
    CFMutableDictionaryRef matching = IOServiceMatching("IOEthernetInterface");
    if (matching == nullptr)
    {
        return names;
    }

    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS)
    {
        return names;
    }

    io_object_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL)
    {
        // Exclude Wi-Fi interfaces (USB Wi-Fi dongles also conform to IOEthernetInterface).
        if (IOObjectConformsTo(service, "IO80211Interface") == 0 && HasUsbAncestor(service))
        {
            CFTypeRef bsdNameRef = IORegistryEntryCreateCFProperty(
                service, CFSTR("BSD Name"), kCFAllocatorDefault, 0);
            if (bsdNameRef != nullptr)
            {
                if (CFGetTypeID(bsdNameRef) == CFStringGetTypeID())
                {
                    char buffer[IFNAMSIZ] = {};
                    if (CFStringGetCString(static_cast<CFStringRef>(bsdNameRef),
                                           buffer, sizeof(buffer), kCFStringEncodingUTF8) &&
                        buffer[0] != '\0')
                    {
                        names.emplace(buffer);
                    }
                }
                CFRelease(bsdNameRef);
            }
        }
        IOObjectRelease(service);
    }

    IOObjectRelease(iterator);
    return names;
}

std::vector<oxrsys::streaming_transport::Ipv4Subnet> EnumerateWiredUsbIpv4Subnets()
{
    std::vector<oxrsys::streaming_transport::Ipv4Subnet> subnets;
    const std::unordered_set<std::string> usbInterfaces = EnumerateWiredUsbEthernetInterfaceNames();
    if (usbInterfaces.empty())
    {
        return subnets;
    }

    struct ifaddrs* ifas = nullptr;
    if (getifaddrs(&ifas) != 0 || ifas == nullptr)
    {
        return subnets;
    }

    for (struct ifaddrs* ifa = ifas; ifa != nullptr; ifa = ifa->ifa_next)
    {
        if (ifa->ifa_name == nullptr ||
            ifa->ifa_addr == nullptr ||
            ifa->ifa_netmask == nullptr ||
            ifa->ifa_addr->sa_family != AF_INET)
        {
            continue;
        }
        if (ifa->ifa_netmask->sa_family != AF_INET && ifa->ifa_netmask->sa_family != AF_UNSPEC)
        {
            continue;
        }
        if ((ifa->ifa_flags & IFF_LOOPBACK) != 0 ||
            (ifa->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING))
        {
            continue;
        }
        if (usbInterfaces.find(ifa->ifa_name) == usbInterfaces.end())
        {
            continue;
        }

        const auto* addr = reinterpret_cast<const sockaddr_in*>(ifa->ifa_addr);
        sockaddr_in netmask = {};
        const size_t maskCopyLen = std::min<size_t>(ifa->ifa_netmask->sa_len, sizeof(netmask));
        if (maskCopyLen <= offsetof(sockaddr_in, sin_addr))
        {
            continue;
        }
        memcpy(&netmask, ifa->ifa_netmask, maskCopyLen);

        const uint32_t addrHostOrder = ntohl(addr->sin_addr.s_addr);
        const uint32_t maskHostOrder = ntohl(netmask.sin_addr.s_addr);
        if (addrHostOrder == 0 || maskHostOrder == 0)
        {
            continue;
        }

        subnets.push_back({addrHostOrder & maskHostOrder, maskHostOrder});
    }

    freeifaddrs(ifas);
    return subnets;
}

} // namespace

StreamingServer::StreamingServer()
    : frameQueue_([this](StreamingFrame& frame) { ReleaseStreamingFrame(frame); }),
      packetDispatchState_(std::make_shared<PacketDispatchState>())
{
}

StreamingServer::~StreamingServer()
{
    if (!Stop())
    {
        // Stop() failure is retryable only while the owner retains this server.
        // Destruction would invalidate callback captures and is therefore fatal.
        std::terminate();
    }
}

std::shared_ptr<StreamingServer::CallbackAccess> StreamingServer::GetCallbackAccess()
{
    std::lock_guard<std::mutex> lock(callbackAccessMutex_);
    return callbackAccess_;
}

std::shared_ptr<StreamingServer::CallbackAccess> StreamingServer::RenewCallbackAccess()
{
    auto next = std::make_shared<CallbackAccess>();
    next->server = this;
    next->accepting = true;

    std::shared_ptr<CallbackAccess> previous;
    {
        std::lock_guard<std::mutex> lock(callbackAccessMutex_);
        previous = std::move(callbackAccess_);
        callbackAccess_ = next;
    }
    InvalidateCallbackAccess(previous);
    return next;
}

void StreamingServer::InvalidateCallbackAccess()
{
    std::shared_ptr<CallbackAccess> previous;
    {
        std::lock_guard<std::mutex> lock(callbackAccessMutex_);
        previous = std::move(callbackAccess_);
        callbackAccess_.reset();
    }
    InvalidateCallbackAccess(previous);
}

void StreamingServer::InvalidateCallbackAccess(const std::shared_ptr<CallbackAccess>& access)
{
    if (access == nullptr)
    {
        return;
    }

    std::lock_guard<std::mutex> lock(access->mutex);
    access->accepting = false;
    access->server = nullptr;
}

bool StreamingServer::Start(uint32_t renderWidth, uint32_t renderHeight, uint32_t refreshRateHz)
{
    (void)refreshRateHz;
    if (running_.load())
    {
        return false;
    }

    renderWidth_ = renderWidth;
    renderHeight_ = renderHeight;

    const ConfigValues config = Config::Get().GetValues();
    refreshRateHz_ = config.refreshRateHz;
    targetRefreshRateHz_.store(refreshRateHz_);
    const oxrsys::streaming_transport::TransportListenerPolicy listenerPolicy =
        oxrsys::streaming_transport::ResolveTransportListeners(config.streamingTransport);
    wifiEnabled_ = listenerPolicy.wifiEnabled;
    usbAdbEnabled_ = listenerPolicy.usbAdbEnabled;
    foveatedEncodingSupported_ =
        PlatformSupportsFoveatedEncoding() &&
        IsGraphicsContextValid(graphicsContext_) &&
        VideoEncoder::SupportsFoveatedEncoding(graphicsContext_);
    const StreamLayout streamLayout = ResetStreamLayoutFromConfig(config);
    SetActiveSessionConfig({});
    clientFoveatedEncodingActive_.store(false);
    tenBitEncodingRequested_.store(false);
    tenBitEncodingActive_.store(false);
    packedAlphaActive_.store(false);
    clientSupportsFoveatedEncoding_.store(false);
    clientSupportsFoveationEyeCenter_.store(false);
    clientSupportsStreamReconfigure_.store(false);
    clientSupportsMixedRealityPassthrough_.store(false);
    clientSupportsMixedRealityAlpha_.store(false);
    clientSupportsSpatialEntity_.store(false);
    clientSupportsControlReplies_.store(false);
    lastVideoSentNs_.store(0);
    lastStreamIdleSentNs_ = 0;
    localNetworkErrorLogged_ = false;
    appSubmittedAlphaBlendFrame_.store(false);
    clientUsesUsbAdb_.store(false);
    clientUsesUsbNetwork_.store(false);
    clientUsesAvpUsb_.store(false);
    clientUsesPeerToPeer_.store(false);
    activeVideoCodec_.store(oxr::protocol::VideoCodec::H265);
    frameIndex_.store(0, std::memory_order_relaxed);
    requestKeyframeTotalForAbr_.store(0);
    videoSendDroppedFramesTotalForAbr_.store(0);
    encoderDroppedFramesTotalForAbr_.store(0);
    submittedFramesTotalForAbr_.store(0);
    videoUdpRetransmittedPackets_.store(0);
    videoUdpRetransmittedPacketsTotalForAbr_.store(0);
    {
        std::lock_guard<std::mutex> abrLock(abrMutex_);
        lastKeyframeRequestCountForAbr_ = 0;
        lastVideoSendDroppedFrameCountForAbr_ = 0;
        lastEncoderDroppedFrameCountForAbr_ = 0;
        lastUdpRetransmitsForAbr_ = 0;
        lastSubmittedFrameCountForAbr_ = 0;
        lastAbrReportTimeNs_ = 0;
    }
    ResetKeyframeRequests();
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        clientIp_.clear();
        clientName_.clear();
        clientPort_ = 0;
        connectedClientConnect_ = {};
        repeatedConnectLogged_ = false;
        clientAdmission_ = {};
    }
    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        ResetPendingStreamConfigLocked();
    }

    if (oxrsys::streaming_layout::ParseFoveationPreset(config.foveatedEncodingPreset) !=
            oxr::protocol::FoveationPreset::Off &&
        !streamLayout.foveatedEncodingActive)
    {
        if (!foveatedEncodingSupported_)
        {
            spdlog::warn("StreamingServer: foveated encoding preset '{}' is configured but unavailable; advertising normal video",
                         config.foveatedEncodingPreset);
        }
        else
        {
            spdlog::warn("StreamingServer: foveated encoding preset '{}' is configured but resolution_scale={:.2f} cannot be announced coherently; advertising normal video",
                         config.foveatedEncodingPreset,
                         streamLayout.resolutionScale);
        }
    }

    spdlog::info("StreamingServer: Resolution scaling {:.0f}%: {}x{} -> {}x{} per eye, encoded {}x{}{}",
                  streamLayout.resolutionScale * 100.0f,
                  renderWidth,
                  renderHeight,
                  streamLayout.scaledWidth,
                  streamLayout.scaledHeight,
                  streamLayout.encodedWidth,
                  streamLayout.encodedHeight,
                  streamLayout.foveatedEncodingActive ? " with foveated encoding" : "");

    broadcastSocket_ = oxrsys::runtime_socket::Create(AF_INET, SOCK_DGRAM, 0);
    if (!oxrsys::runtime_socket::IsValid(broadcastSocket_))
    {
        spdlog::error("StreamingServer: Failed to create broadcast socket: {}",
                      oxrsys::runtime_socket::LastErrorText());
        return false;
    }

    oxrsys::runtime_socket::SetBroadcast(broadcastSocket_);
    oxrsys::runtime_socket::SetReuseAddress(broadcastSocket_);

    controlSocket_ = oxrsys::runtime_socket::Create(AF_INET, SOCK_DGRAM, 0);
    if (!oxrsys::runtime_socket::IsValid(controlSocket_))
    {
        spdlog::error("StreamingServer: Failed to create control socket: {}",
                      oxrsys::runtime_socket::LastErrorText());
        oxrsys::runtime_socket::Close(broadcastSocket_);
        return false;
    }

    oxrsys::runtime_socket::SetReuseAddress(controlSocket_);

    sockaddr_in controlAddr = {};
    controlAddr.sin_family = AF_INET;
    controlAddr.sin_port = htons(oxr::protocol::CONTROL_PORT);
    controlAddr.sin_addr.s_addr = INADDR_ANY;
    if (bind(controlSocket_, (sockaddr*)&controlAddr, sizeof(controlAddr)) < 0)
    {
        spdlog::error("StreamingServer: Failed to bind control socket on port {}",
                       oxr::protocol::CONTROL_PORT);
        oxrsys::runtime_socket::Close(broadcastSocket_);
        oxrsys::runtime_socket::Close(controlSocket_);
        return false;
    }

    videoSocket_ = oxrsys::runtime_socket::Create(AF_INET, SOCK_DGRAM, 0);
    if (!oxrsys::runtime_socket::IsValid(videoSocket_))
    {
        spdlog::error("StreamingServer: Failed to create video socket: {}",
                      oxrsys::runtime_socket::LastErrorText());
        oxrsys::runtime_socket::Close(broadcastSocket_);
        oxrsys::runtime_socket::Close(controlSocket_);
        return false;
    }

    oxrsys::runtime_socket::SetSendBuffer(videoSocket_, 4 * 1024 * 1024);
    // Video sends are best effort and carry MSG_DONTWAIT; the timeout bounds any send that still
    // blocks in the kernel, so Stop's join of the video send thread cannot wait on one forever.
    oxrsys::runtime_socket::SetSendTimeout(videoSocket_, 0, 100 * 1000);
    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->videoSocket = videoSocket_;
        packetDispatchState_->acceptingPackets = true;
    }

    trackingReceiver_ = std::make_unique<TrackingReceiver>();
    if (!trackingReceiver_->Start())
    {
        spdlog::error("StreamingServer: Failed to start tracking receiver");
        oxrsys::runtime_socket::Close(broadcastSocket_);
        oxrsys::runtime_socket::Close(controlSocket_);
        oxrsys::runtime_socket::Close(videoSocket_);
        trackingReceiver_.reset();
        return false;
    }

    frameQueue_.Start();
    running_.store(true);
    state_.store(State::Broadcasting);
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetWaitingForClient(true);

    if (usbAdbEnabled_ && !StartUsbTcpListeners())
    {
        if (!wifiEnabled_)
        {
            spdlog::error("StreamingServer: Failed to start required USB ADB TCP listeners");
            RuntimeStatus::SetWaitingForClient(false);
            RuntimeStatus::SetLastError("USB ADB listeners could not start on localhost ports 9944-9946");
            running_.store(false);
            frameQueue_.Stop();
            oxrsys::runtime_socket::Close(broadcastSocket_);
            oxrsys::runtime_socket::Close(controlSocket_);
            oxrsys::runtime_socket::Close(videoSocket_);
            trackingReceiver_->Stop();
            trackingReceiver_.reset();
            return false;
        }
        spdlog::warn("StreamingServer: USB ADB TCP listeners unavailable; continuing with WiFi");
        usbAdbEnabled_ = false;
    }

    // Started before discovery, which holds back its Wi-Fi answers until a headset's link is ready.
    peerToPeerLinkReady_.store(false);
    wifiDiscoveryHoldUntilNs_.store(0);
    if (config.wifiPeerToPeer &&
        oxrsys::streaming_transport::AllowsPeerToPeer(config.streamingTransport))
    {
        peerToPeerBridge_ = std::make_unique<PeerToPeerBridge>();
        if (peerToPeerBridge_->Start([this] { peerToPeerLinkReady_.store(true); }))
        {
            wifiDiscoveryHoldUntilNs_.store(SteadyClockNowNs() + oxrsys::peer_to_peer::kWifiDiscoveryHoldNs);
        }
        else
        {
            spdlog::warn("StreamingServer: Wi-Fi peer-to-peer link unavailable; continuing with WiFi");
            peerToPeerBridge_.reset();
        }
    }

    if (wifiEnabled_ && running_.load() && state_.load() == State::Broadcasting)
    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        if (!broadcastThread_.joinable() && state_.load() == State::Broadcasting)
        {
            broadcastThread_ = std::thread(&StreamingServer::BroadcastThread, this);
        }
    }
    controlThread_ = std::thread(&StreamingServer::ControlThread, this);
    videoSendThread_ = std::thread(&StreamingServer::VideoSendThread, this);
    encodeThread_ = std::thread(&StreamingServer::EncodeThread, this);

    std::string ip = GetLocalIpAddress();
    spdlog::info("StreamingServer: Started transport={} wifi={} usb_adb={} on {} ({}x{} @ {}Hz)",
                  config.streamingTransport, wifiEnabled_, usbAdbEnabled_,
                  ip, renderWidth_, renderHeight_, refreshRateHz_);
    return true;
}

bool StreamingServer::Stop(std::chrono::nanoseconds timeout)
{
    std::lock_guard<std::mutex> stopLock(stopMutex_);

    const bool wasConnected = state_.load() == State::Connected;
    InvalidateCallbackAccess();
    running_.store(false);
    state_.store(State::Stopped);
    frameQueue_.Stop();
    {
        // Taking the queue lock orders the running_ store against
        // VideoSendThread's predicate check; a notify issued between the
        // check and the wait would otherwise be lost and the join below
        // would block forever.
        std::lock_guard<std::mutex> videoSendLock(videoSendMutex_);
    }
    videoSendCv_.notify_all();
    SendUsbDisconnectBestEffort();
    if (wasConnected)
    {
        SendWifiDisconnectBestEffort();
    }
    StopUsbTcpSockets();

    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->acceptingPackets = false;
        packetDispatchState_->clientIp.clear();
        packetDispatchState_->videoSocket = oxrsys::runtime_socket::InvalidSocket;
        packetDispatchState_->videoUsesTcp = false;
    }
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        clientIp_.clear();
        clientName_.clear();
        clientPort_ = 0;
        connectedClientConnect_ = {};
        repeatedConnectLogged_ = false;
        clientUsesUsbAdb_.store(false);
        clientUsesUsbNetwork_.store(false);
        clientUsesAvpUsb_.store(false);
        clientUsesPeerToPeer_.store(false);
    }

    oxrsys::runtime_socket::Close(broadcastSocket_);
    oxrsys::runtime_socket::Close(controlSocket_);
    // The video send thread (render poses, NAL units and FEC parity) and the control thread
    // (NACK retransmits) copy this handle under the dispatch mutex, then send a run of
    // datagrams through the copy. Closing it here released a sender blocked in sendto(), which
    // the joins below depend on, but freed the number while a run could still be using it. So
    // the socket is released now and the number is kept, holding /dev/null, until the joins.
    // If that fails, the socket stays open until the joins; the send timeout set in Start bounds
    // a sender blocked in it.
    if (!oxrsys::runtime_socket::RetireKeepingDescriptor(videoSocket_))
    {
        spdlog::warn("StreamingServer: could not release the video socket early; it stays open "
                     "until its senders are joined");
    }

    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        JoinWorkerThread(broadcastThread_, "broadcast");
    }
    JoinWorkerThread(controlThread_, "control");
    JoinWorkerThread(encodeThread_, "encode");
    JoinWorkerThread(videoSendThread_, "video send");
    JoinWorkerThread(tcpControlThread_, "USB control");
    JoinWorkerThread(tcpVideoThread_, "USB video");
    JoinWorkerThread(tcpTrackingThread_, "USB tracking");
    JoinWorkerThread(tcpSpatialThread_, "USB spatial");
    if (peerToPeerBridge_ != nullptr)
    {
        peerToPeerBridge_->Stop();
        peerToPeerBridge_.reset();
    }
    // Enforce stopped state, release the display-sleep assertion, and update RuntimeStatus
    // only after every worker thread has joined so an in-flight connect/disconnect cannot
    // re-acquire the assertion or overwrite runtime_status.json afterwards.
    state_.store(State::Stopped);
    ReleaseIdleSleepAssertion();
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetWaitingForClient(false);
    RuntimeStatus::SetLastRefusedClient("");
    oxrsys::runtime_socket::Close(videoSocket_);
    frameQueue_.Clear();
    ClearVideoSendQueue();

    if (trackingReceiver_ != nullptr)
    {
        trackingReceiver_->Stop();
        trackingReceiver_.reset();
    }

    {
        std::lock_guard<std::mutex> lock(encoderMutex_);
        if (encoder_ != nullptr && !encoder_->Shutdown(timeout))
        {
            spdlog::warn("StreamingServer: encoder drain incomplete; Stop can be retried");
            return false;
        }
        encoder_.reset();
    }

    spdlog::info("StreamingServer: Stopped");
    return true;
}

bool StreamingServer::WifiDiscoveryHeld() const
{
    return oxrsys::peer_to_peer::WifiDiscoveryHeld(peerToPeerLinkReady_.load(), SteadyClockNowNs(),
                                                   wifiDiscoveryHoldUntilNs_.load());
}

bool StreamingServer::IsPeerToPeerSource(const sockaddr_in& clientAddr,
                                         std::string* interfaceName) const
{
    if (peerToPeerBridge_ == nullptr)
    {
        return false;
    }
    const PeerToPeerBridge::ActiveLinkInfo link = peerToPeerBridge_->GetActiveLinkInfo();
    const bool matches = oxrsys::IsPeerToPeerControlSource(
        link.ready, link.controlPort, ntohl(clientAddr.sin_addr.s_addr),
        ntohs(clientAddr.sin_port));
    if (matches && interfaceName != nullptr)
    {
        *interfaceName = link.interfaceName;
    }
    return matches;
}

void StreamingServer::BroadcastThread()
{
    // Beacon to the limited broadcast, to loopback, and to every interface's subnet broadcast.
    // macOS does not loop a 255.255.255.255 broadcast back to local listeners, so a same-machine
    // client (e.g. the simulator) needs the explicit loopback copy, and it sends that broadcast out
    // of one interface only, so a headset on another interface needs the subnet-directed copy.
    auto makeTarget = [](uint32_t addr) {
        sockaddr_in sa = {};
        sa.sin_family = AF_INET;
        sa.sin_port = htons(oxr::protocol::DISCOVERY_PORT);
        sa.sin_addr.s_addr = addr;
        return sa;
    };
    const sockaddr_in loopbackTarget = makeTarget(htonl(INADDR_LOOPBACK));
    std::vector<sockaddr_in> lanTargets;
    // The interface list is read again every few beacons, so a network that comes up later
    // is found without restarting the server.
    constexpr uint32_t kInterfaceRefreshBeacons = 5;
    uint32_t beaconCount = 0;

    while (running_.load() && state_.load() == State::Broadcasting)
    {
        if (beaconCount++ % kInterfaceRefreshBeacons == 0)
        {
            lanTargets.assign(1, makeTarget(INADDR_BROADCAST));
            ifaddrs* interfaces = nullptr;
            if (getifaddrs(&interfaces) == 0)
            {
                for (uint32_t address :
                     oxrsys::streaming_transport::SubnetBroadcastAddresses(interfaces))
                {
                    lanTargets.push_back(makeTarget(address));
                }
                freeifaddrs(interfaces);
            }
        }

        if (WifiDiscoveryHeld())
        {
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            continue;
        }

        ResetStreamLayoutIfBroadcasting();
        const oxr::protocol::ServerAnnounce announce = BuildServerAnnounce(false);

        oxrsys::runtime_socket::SendTo(broadcastSocket_, &announce, sizeof(announce), 0,
                                       (const sockaddr*)&loopbackTarget, sizeof(loopbackTarget));
        bool lanSendSucceeded = false;
        int deniedError = 0;
        for (const sockaddr_in& target : lanTargets)
        {
            if (oxrsys::runtime_socket::SendTo(broadcastSocket_,
                                               &announce,
                                               sizeof(announce),
                                               0,
                                               (const sockaddr*)&target,
                                               sizeof(target)) >= 0)
            {
                lanSendSucceeded = true;
            }
            else if (oxrsys::streaming_transport::SuggestsLocalNetworkDenied(errno))
            {
                deniedError = errno;
            }
        }
        std::string localNetworkError;
        if (!lanSendSucceeded && deniedError != 0)
        {
            localNetworkError = std::string("Discovery broadcasts to the local network fail (") +
                                std::strerror(deniedError) +
                                "). Allow Local Network access for this app in System Settings > "
                                "Privacy & Security > Local Network.";
            if (!localNetworkErrorLogged_)
            {
                spdlog::warn("StreamingServer: {}", localNetworkError);
            }
        }
        localNetworkErrorLogged_ = !localNetworkError.empty();
        RuntimeStatus::SetLocalNetworkError(localNetworkError);

        for (int i = 0; i < 10 && running_.load() && state_.load() == State::Broadcasting; i++)
        {
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }

    spdlog::info("StreamingServer: Broadcast thread ended");
}

StreamingServer::StreamLayout StreamingServer::ResetStreamLayoutFromConfig(const ConfigValues& config)
{
    const StreamLayout layout = oxrsys::streaming_layout::CalculateStreamLayout(
        renderWidth_, renderHeight_, config.resolutionScale,
        config.foveatedEncodingPreset, foveatedEncodingSupported_);
    std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
    streamLayout_ = oxrsys::streaming_layout::MakeStreamLayoutState(layout, 0);
    return layout;
}

void StreamingServer::ResetStreamLayoutIfBroadcasting()
{
    if (state_.load() != State::Broadcasting)
    {
        return;
    }
    const ConfigValues config = Config::Get().GetValues();
    const StreamLayout layout = oxrsys::streaming_layout::CalculateStreamLayout(
        renderWidth_, renderHeight_, config.resolutionScale,
        config.foveatedEncodingPreset, foveatedEncodingSupported_);
    std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
    if (state_.load() != State::Broadcasting)
    {
        return;
    }
    streamLayout_ = oxrsys::streaming_layout::MakeStreamLayoutState(layout, 0);
}

void StreamingServer::SetActiveSessionConfig(const ActiveSessionConfig& config)
{
    std::lock_guard<std::mutex> lock(activeSessionConfigMutex_);
    activeSessionConfig_ = config;
}

StreamingServer::ActiveSessionConfig StreamingServer::GetActiveSessionConfig() const
{
    std::lock_guard<std::mutex> lock(activeSessionConfigMutex_);
    return activeSessionConfig_;
}

StreamingServer::StreamLayoutState StreamingServer::GetStreamLayoutState() const
{
    std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
    return streamLayout_;
}

oxr::protocol::ServerAnnounce StreamingServer::BuildServerAnnounce(
    bool reliableControlTransport) const
{
    oxr::protocol::ServerAnnounce announce = {};
    const StreamLayoutState layoutState = GetStreamLayoutState();
    announce.type = oxr::protocol::MessageType::ServerAnnounce;
    announce.versionMajor = 1;
    announce.versionMinor = 2;
    announce.videoPort = oxr::protocol::VIDEO_PORT;
    announce.trackingPort = oxr::protocol::TRACKING_PORT;
    announce.renderWidth = renderWidth_ * 2;
    announce.renderHeight = renderHeight_;
    announce.refreshRateHz = refreshRateHz_;
    announce.encodedWidth = layoutState.encodedWidth;
    announce.encodedHeight = layoutState.encodedHeight;
    strncpy(announce.serverName, "OXRSys Runtime", sizeof(announce.serverName) - 1);

    const ConfigValues config = Config::Get().GetValues();
    const oxr::protocol::FoveationPreset foveationPreset = layoutState.foveation.preset;
    const oxr::protocol::FoveationLayout& layout = layoutState.foveation.layout;

    if (layoutState.foveatedEncodingActive)
    {
        announce.serverFeatures |= oxr::protocol::SERVER_FEATURE_FOVEATED_ENCODING;
        announce.serverFeatures |= oxr::protocol::SERVER_FEATURE_FOVEATION_EYE_CENTER;
    }
    oxr::protocol::ClientFoveationPreset clientFoveationPreset =
        ParseClientFoveationPreset(config.clientFoveationPreset);
    if (HasClientFoveationOverride(config.clientFoveationPreset))
    {
        announce.serverFeatures |= oxr::protocol::SERVER_FEATURE_CLIENT_FOVEATION;
    }
    if (config.clientUpscaling)
    {
        announce.serverFeatures |= oxr::protocol::SERVER_FEATURE_CLIENT_UPSCALING;
    }
    if (config.abrMode == "full" && reliableControlTransport)
    {
        announce.serverFeatures |= oxr::protocol::SERVER_FEATURE_STREAM_RECONFIGURE;
    }
    if (config.passthroughEnabled)
    {
        announce.serverFeatures |= oxr::protocol::SERVER_FEATURE_MIXED_REALITY_PASSTHROUGH;
    }
    // Occlusion is configured separately from support advertisement. Keep it
    // fail-closed until a valid app depth layer, headset depth, or scene mesh
    // source is connected to the compositor path.
    // Spatial flags remain fail-closed until a real backend is attached.
    // Headset audio is part of the wire protocol, but the stream is advertised
    // only once an actual capture/playback path is attached.

    announce.audioPort = oxr::protocol::AUDIO_PORT;
    announce.foveatedEncodingPreset = foveationPreset;
    announce.clientFoveationPreset = clientFoveationPreset;
    announce.clientUpscalingMode = config.clientUpscaling
        ? oxr::protocol::ClientUpscalingMode::SnapdragonGsr
        : oxr::protocol::ClientUpscalingMode::Off;
    announce.clientReprojectionMode = ParseClientReprojectionMode(config.clientReprojectionMode);
    announce.audioSampleRateHz = 48000;
    announce.foveationCenterSizeX = layout.parameters.centerSizeX;
    announce.foveationCenterSizeY = layout.parameters.centerSizeY;
    announce.foveationCenterShiftX = layout.parameters.centerShiftX;
    announce.foveationCenterShiftY = layout.parameters.centerShiftY;
    announce.foveationEdgeRatioX = layout.parameters.edgeRatioX;
    announce.foveationEdgeRatioY = layout.parameters.edgeRatioY;
    announce.spatialPort = oxr::protocol::SPATIAL_PORT;
    announce.clientSharpeningPercent = static_cast<uint32_t>(
        std::lround(std::clamp(config.clientSharpening, 0.0f, 1.0f) * 100.0f));
    return announce;
}

void StreamingServer::ControlThread()
{
    uint8_t buffer[512];

    while (running_.load())
    {
        const int64_t nowNs = SteadyClockNowNs();
        CheckClientLiveness(nowNs);
        SendStreamIdleIfDue(nowNs);
        oxrsys::runtime_socket::SetReceiveTimeout(controlSocket_, 0, kControlReceiveTimeoutUs);

        sockaddr_in clientAddr = {};
        oxrsys::runtime_socket::SocketLength addrLen = sizeof(clientAddr);
        int received = oxrsys::runtime_socket::ReceiveFrom(controlSocket_,
                                                           buffer,
                                                           sizeof(buffer),
                                                           0,
                                                           (sockaddr*)&clientAddr,
                                                           &addrLen);
        if (received < 1)
        {
            continue;
        }

        uint8_t type = buffer[0];
        if (type == static_cast<uint8_t>(oxr::protocol::MessageType::DiscoveryRequest) &&
            received == static_cast<int>(sizeof(uint8_t)))
        {
            // Direct discovery is the unicast fallback for Apple clients that cannot receive the
            // UDP broadcast beacon. Keep it append-only and side-effect-free: the normal
            // ClientConnect handshake still selects codecs, capabilities, and stream state.
            if (wifiEnabled_ && state_.load() == State::Broadcasting && !WifiDiscoveryHeld())
            {
                ResetStreamLayoutIfBroadcasting();
                const oxr::protocol::ServerAnnounce announce = BuildServerAnnounce(false);
                oxrsys::runtime_socket::SendTo(controlSocket_,
                                               &announce,
                                               sizeof(announce),
                                               0,
                                               reinterpret_cast<const sockaddr*>(&clientAddr),
                                               addrLen);
            }
        }
        else if (type == static_cast<uint8_t>(oxr::protocol::MessageType::ClientConnect) &&
            received >= static_cast<int>(oxr::protocol::CLIENT_CONNECT_BASE_SIZE))
        {
            if (wifiEnabled_)
            {
                oxr::protocol::ClientConnect clientConnect = {};
                memcpy(&clientConnect, buffer, std::min<size_t>(
                    static_cast<size_t>(received), sizeof(clientConnect)));
                HandleClientConnect(clientConnect, clientAddr);
            }
        }
        else if (type == static_cast<uint8_t>(oxr::protocol::MessageType::ServerDisconnect))
        {
            char ipStr[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &clientAddr.sin_addr, ipStr, sizeof(ipStr));
            const bool sourceUsesPeerToPeer = IsPeerToPeerSource(clientAddr);
            std::string connectedIp;
            bool usbClient = false;
            bool peerToPeerClient = false;
            {
                std::lock_guard<std::mutex> lock(clientMutex_);
                connectedIp = clientIp_;
                usbClient = clientUsesUsbAdb_.load();
                peerToPeerClient = clientUsesPeerToPeer_.load();
            }
            if (oxrsys::ShouldHonorWifiDisconnect(state_.load() == State::Connected, usbClient,
                                                  connectedIp, ipStr, peerToPeerClient,
                                                  sourceUsesPeerToPeer))
            {
                HandleClientDisconnect("Headset disconnected");
            }
        }
        else
        {
            char ipStr[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &clientAddr.sin_addr, ipStr, sizeof(ipStr));
            const bool sourceUsesPeerToPeer = IsPeerToPeerSource(clientAddr);
            std::string connectedIp;
            bool usbClient = false;
            bool peerToPeerClient = false;
            {
                std::lock_guard<std::mutex> lock(clientMutex_);
                connectedIp = clientIp_;
                usbClient = clientUsesUsbAdb_.load();
                peerToPeerClient = clientUsesPeerToPeer_.load();
            }
            if (oxrsys::ShouldAcceptWifiControlPayload(state_.load() == State::Connected, usbClient,
                                                       connectedIp, ipStr, peerToPeerClient,
                                                       sourceUsesPeerToPeer))
            {
                HandleControlPayload(buffer, static_cast<size_t>(received));
            }
        }
    }

    spdlog::info("StreamingServer: Control thread ended");
}

bool StreamingServer::StartUsbTcpListeners()
{
    tcpControlListenSocket_ = CreateLoopbackListener(oxr::protocol::CONTROL_PORT);
    tcpVideoListenSocket_ = CreateLoopbackListener(oxr::protocol::VIDEO_PORT);
    tcpTrackingListenSocket_ = CreateLoopbackListener(oxr::protocol::TRACKING_PORT);
    tcpSpatialListenSocket_ = CreateLoopbackListener(oxr::protocol::SPATIAL_PORT);
    const bool spatialBackendAttached = false;
    if (!oxrsys::streaming_transport::UsbAdbTcpListenersReady(
            oxrsys::runtime_socket::IsValid(tcpControlListenSocket_),
            oxrsys::runtime_socket::IsValid(tcpVideoListenSocket_),
            oxrsys::runtime_socket::IsValid(tcpTrackingListenSocket_),
            oxrsys::runtime_socket::IsValid(tcpSpatialListenSocket_),
            spatialBackendAttached))
    {
        StopUsbTcpSockets();
        return false;
    }

    tcpControlThread_ = std::thread(&StreamingServer::TcpControlThread, this);
    tcpVideoThread_ = std::thread(&StreamingServer::TcpVideoThread, this);
    tcpTrackingThread_ = std::thread(&StreamingServer::TcpTrackingThread, this);
    if (oxrsys::runtime_socket::IsValid(tcpSpatialListenSocket_))
    {
        tcpSpatialThread_ = std::thread(&StreamingServer::TcpSpatialThread, this);
    }
    else
    {
        spdlog::warn("StreamingServer: optional USB ADB spatial listener on localhost port {} unavailable; continuing without spatial channel",
                     oxr::protocol::SPATIAL_PORT);
    }
    spdlog::info("StreamingServer: USB ADB TCP listeners active on localhost ports {}/{}/{}{}",
                  oxr::protocol::CONTROL_PORT,
                  oxr::protocol::VIDEO_PORT,
                  oxr::protocol::TRACKING_PORT,
                  oxrsys::runtime_socket::IsValid(tcpSpatialListenSocket_) ? "/9948" : "");
    return true;
}

void StreamingServer::SendUsbDisconnectBestEffort()
{
    std::lock_guard<std::mutex> lock(tcpSocketMutex_);
    if (oxrsys::runtime_socket::IsValid(tcpControlClientSocket_))
    {
        SendTcpRecord(tcpControlClientSocket_, oxr::protocol::TcpRecordType::Disconnect, nullptr, 0);
    }
}

void StreamingServer::SendWifiDisconnectBestEffort()
{
    sockaddr_in clientAddr = {};
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        if (clientUsesUsbAdb_.load() || clientIp_.empty() || clientPort_ == 0 ||
            inet_pton(AF_INET, clientIp_.c_str(), &clientAddr.sin_addr) != 1)
        {
            return;
        }
        clientAddr.sin_family = AF_INET;
        clientAddr.sin_port = htons(clientPort_);
    }

    // The Wi-Fi client sends ClientConnect from its control socket, so a one-byte ServerDisconnect
    // to that source lets it return to discovery at once instead of waiting for its video timeout.
    // Three non-blocking copies cover a single lost datagram without delaying the stop.
    const uint8_t message = static_cast<uint8_t>(oxr::protocol::MessageType::ServerDisconnect);
    for (int attempt = 0; attempt < 3; ++attempt)
    {
        oxrsys::runtime_socket::SendTo(controlSocket_, &message, sizeof(message), kBestEffortSendFlags,
                                       reinterpret_cast<const sockaddr*>(&clientAddr),
                                       sizeof(clientAddr));
    }
}

void StreamingServer::StopUsbTcpSockets()
{
    std::lock_guard<std::mutex> lock(tcpSocketMutex_);
    SocketHandle* sockets[] = {
        &tcpControlListenSocket_,
        &tcpVideoListenSocket_,
        &tcpTrackingListenSocket_,
        &tcpSpatialListenSocket_,
        &tcpControlClientSocket_,
        &tcpVideoClientSocket_,
        &tcpTrackingClientSocket_,
        &tcpSpatialClientSocket_,
    };
    for (SocketHandle* socketPtr : sockets)
    {
        CloseTcpSocket(*socketPtr);
    }
}

void StreamingServer::TcpControlThread()
{
    while (running_.load() && usbAdbEnabled_)
    {
        SocketHandle clientSocket = AcceptWithTimeout(tcpControlListenSocket_);
        if (!oxrsys::runtime_socket::IsValid(clientSocket))
        {
            continue;
        }

        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (oxrsys::runtime_socket::IsValid(tcpControlClientSocket_))
            {
                CloseTcpSocket(tcpControlClientSocket_);
            }
            tcpControlClientSocket_ = clientSocket;
        }

        ResetStreamLayoutIfBroadcasting();
        oxr::protocol::ServerAnnounce announce = BuildServerAnnounce(true);
        if (!SendTcpRecord(clientSocket, oxr::protocol::TcpRecordType::ServerAnnounce,
                           &announce, sizeof(announce)))
        {
            {
                std::lock_guard<std::mutex> lock(tcpSocketMutex_);
                if (tcpControlClientSocket_ == clientSocket)
                {
                    tcpControlClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
                }
            }
            CloseTcpSocket(clientSocket);
            continue;
        }

        spdlog::info("StreamingServer: USB ADB control client connected");
        oxrsys::runtime_socket::SetReceiveTimeout(clientSocket, 0, kUsbReadPollTimeoutUs);
        while (running_.load())
        {
            oxr::protocol::TcpRecordHeader header = {};
            std::vector<uint8_t> payload;
            if (!ReadTcpRecord(clientSocket, header, payload, tcpControlListenSocket_))
            {
                break;
            }

            if (header.type == oxr::protocol::TcpRecordType::ClientConnect &&
                payload.size() >= oxr::protocol::CLIENT_CONNECT_BASE_SIZE)
            {
                oxr::protocol::ClientConnect clientConnect = {};
                memcpy(&clientConnect, payload.data(),
                       std::min(payload.size(), sizeof(clientConnect)));
                HandleUsbClientConnect(clientConnect);
            }
            else if (header.type == oxr::protocol::TcpRecordType::Control)
            {
                if (state_.load() == State::Connected && clientUsesUsbAdb_.load())
                {
                    HandleControlPayload(payload.data(), payload.size());
                }
            }
            else if (header.type == oxr::protocol::TcpRecordType::Disconnect)
            {
                // Only the USB ADB session owner may end the session; a WiFi owner stays.
                if (clientUsesUsbAdb_.load())
                {
                    HandleClientDisconnect("Headset disconnected");
                }
                break;
            }
        }

        bool shouldClose = true;
        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (tcpControlClientSocket_ == clientSocket)
            {
                tcpControlClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
            }
            else
            {
                shouldClose = false;
            }
        }
        if (shouldClose)
        {
            CloseTcpSocket(clientSocket);
        }
        if (clientUsesUsbAdb_.load())
        {
            HandleClientDisconnect("USB connection closed");
        }
        spdlog::info("StreamingServer: USB ADB control client disconnected");
    }
    spdlog::info("StreamingServer: USB ADB control thread ended");
}

void StreamingServer::TcpVideoThread()
{
    while (running_.load() && usbAdbEnabled_)
    {
        SocketHandle clientSocket = AcceptWithTimeout(tcpVideoListenSocket_);
        if (!oxrsys::runtime_socket::IsValid(clientSocket))
        {
            continue;
        }

        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (oxrsys::runtime_socket::IsValid(tcpVideoClientSocket_))
            {
                CloseTcpSocket(tcpVideoClientSocket_);
            }
            tcpVideoClientSocket_ = clientSocket;
        }
        {
            std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
            if (clientUsesUsbAdb_.load())
            {
                packetDispatchState_->videoSocket = clientSocket;
                packetDispatchState_->videoUsesTcp = true;
                packetDispatchState_->acceptingPackets = true;
            }
        }

        spdlog::info("StreamingServer: USB ADB video client connected");
    }
    spdlog::info("StreamingServer: USB ADB video thread ended");
}

void StreamingServer::TcpTrackingThread()
{
    while (running_.load() && usbAdbEnabled_)
    {
        SocketHandle clientSocket = AcceptWithTimeout(tcpTrackingListenSocket_);
        if (!oxrsys::runtime_socket::IsValid(clientSocket))
        {
            continue;
        }

        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (oxrsys::runtime_socket::IsValid(tcpTrackingClientSocket_))
            {
                CloseTcpSocket(tcpTrackingClientSocket_);
            }
            tcpTrackingClientSocket_ = clientSocket;
        }

        spdlog::info("StreamingServer: USB ADB tracking client connected");
        oxrsys::runtime_socket::SetReceiveTimeout(clientSocket, 0, kUsbReadPollTimeoutUs);
        while (running_.load())
        {
            oxr::protocol::TcpRecordHeader header = {};
            std::vector<uint8_t> payload;
            if (!ReadTcpRecord(clientSocket, header, payload, tcpTrackingListenSocket_))
            {
                break;
            }
            // Only the USB ADB session owner may send tracking, as UDP tracking is limited
            // to the admitted WiFi address.
            if (header.type == oxr::protocol::TcpRecordType::Tracking &&
                payload.size() >= oxr::protocol::TRACKING_PACKET_BASE_SIZE &&
                trackingReceiver_ != nullptr && clientUsesUsbAdb_.load())
            {
                trackingReceiver_->InjectPacket(payload.data(), payload.size());
            }
        }

        bool shouldClose = true;
        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (tcpTrackingClientSocket_ == clientSocket)
            {
                tcpTrackingClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
            }
            else
            {
                shouldClose = false;
            }
        }
        if (shouldClose)
        {
            CloseTcpSocket(clientSocket);
        }
        spdlog::info("StreamingServer: USB ADB tracking client disconnected");
    }
    spdlog::info("StreamingServer: USB ADB tracking thread ended");
}

void StreamingServer::TcpSpatialThread()
{
    while (running_.load() && usbAdbEnabled_)
    {
        SocketHandle clientSocket = AcceptWithTimeout(tcpSpatialListenSocket_);
        if (!oxrsys::runtime_socket::IsValid(clientSocket))
        {
            continue;
        }

        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (oxrsys::runtime_socket::IsValid(tcpSpatialClientSocket_))
            {
                CloseTcpSocket(tcpSpatialClientSocket_);
            }
            tcpSpatialClientSocket_ = clientSocket;
        }

        spdlog::info("StreamingServer: USB ADB spatial client connected");
        oxrsys::runtime_socket::SetReceiveTimeout(clientSocket, 0, kUsbReadPollTimeoutUs);
        while (running_.load())
        {
            oxr::protocol::TcpRecordHeader header = {};
            std::vector<uint8_t> payload;
            if (!ReadTcpRecord(clientSocket, header, payload, tcpSpatialListenSocket_))
            {
                break;
            }
            if (header.type == oxr::protocol::TcpRecordType::Disconnect)
            {
                break;
            }
            if (header.type != oxr::protocol::TcpRecordType::Spatial)
            {
                continue;
            }
            // Spatial payloads are reserved for anchors/scene data. Keep this
            // channel alive independently from video/tracking until a backend is attached.
        }

        bool shouldClose = true;
        {
            std::lock_guard<std::mutex> lock(tcpSocketMutex_);
            if (tcpSpatialClientSocket_ == clientSocket)
            {
                tcpSpatialClientSocket_ = oxrsys::runtime_socket::InvalidSocket;
            }
            else
            {
                shouldClose = false;
            }
        }
        if (shouldClose)
        {
            CloseTcpSocket(clientSocket);
        }
        spdlog::info("StreamingServer: USB ADB spatial client disconnected");
    }
    spdlog::info("StreamingServer: USB ADB spatial thread ended");
}

void StreamingServer::EncodeThread()
{
    oxrsys::runtime_platform::SetCurrentThreadTimeSensitive();
    auto telemetry = std::make_shared<EncodeTelemetry>();
    std::shared_ptr<PacketDispatchState> packetDispatchState = packetDispatchState_;

    while (running_.load())
    {
        StreamingFrame frame = {};
        if (!frameQueue_.WaitPop(running_, frame))
        {
            if (!running_.load())
            {
                break;
            }
            continue;
        }

        if (!frame.valid)
        {
            continue;
        }

        double queueWaitMs = (double)(SteadyClockNowNs() - frame.timestampNs) / 1.0e6;
        telemetry->queueWaitMs.Add(queueWaitMs);

        uint32_t currentRefreshHz = std::max(targetRefreshRateHz_.load(), 1u);
        const ConfigValues config = Config::Get().GetValues();
        uint32_t keyframeFrames = std::max(config.keyframeIntervalSec * currentRefreshHz, 1u);
        bool forceKeyframe = frame.frameIndex < 5 || (frame.frameIndex % keyframeFrames == 0);

        if (frame.alphaBlend)
        {
            appSubmittedAlphaBlendFrame_.store(true);
            if (!packedAlphaActive_.load() &&
                oxrsys::runtime::ShouldEnablePackedAlpha(
                    config.passthroughEnabled,
                    config.appAlphaBlendPassthrough,
                    clientSupportsMixedRealityAlpha_.load(),
                    true) &&
                IsGraphicsContextValid(graphicsContext_))
            {
                const StreamLayoutState layoutState = GetStreamLayoutState();
                auto newEncoder = std::make_shared<VideoEncoder>();
                const bool useFoveatedEncoding =
                    layoutState.foveatedEncodingActive && clientSupportsFoveatedEncoding_.load();
                VideoEncoder::FoveationSettings foveationSettings =
                    BuildEncoderFoveationSettings(useFoveatedEncoding, layoutState.foveation.layout);
                foveationSettings.eyeCentered = clientSupportsFoveationEyeCenter_.load();
                newEncoder->SetFoveationSettings(foveationSettings);
                newEncoder->SetTenBitEncoding(tenBitEncodingRequested_.load());
                newEncoder->SetPackedAlpha(true);
                const uint32_t bitrateMbps = currentBitrateMbps_.load();
                const oxr::protocol::VideoCodec codec = activeVideoCodec_.load();
                if (newEncoder->Initialize(layoutState.encodedWidth, layoutState.encodedHeight,
                                           currentRefreshHz, bitrateMbps, graphicsContext_, codec))
                {
                    newEncoder->ForceKeyframe();
                    std::lock_guard<std::mutex> lock(encoderMutex_);
                    if (encoder_ != nullptr && state_.load() == State::Connected)
                    {
                        InvalidateCallbackAccess();
                        if (encoder_->Shutdown())
                        {
                            encoder_.reset();
                            RenewCallbackAccess();
                            encoder_ = std::move(newEncoder);
                            tenBitEncodingActive_.store(encoder_->IsTenBitActive());
                            packedAlphaActive_.store(true);
                            spdlog::info("StreamingServer: enabled packed alpha on first alpha-blend frame");
                        }
                        else
                        {
                            RenewCallbackAccess();
                            spdlog::warn("StreamingServer: deferred packed-alpha encoder upgrade while draining");
                        }
                    }
                }
            }
        }

        std::shared_ptr<VideoEncoder> encoder;
        std::shared_ptr<CallbackAccess> callbackAccess;
        {
            std::lock_guard<std::mutex> lock(encoderMutex_);
            if (encoder_ != nullptr)
            {
                encoder = encoder_;
            }
            callbackAccess = GetCallbackAccess();
        }

        if (!encoder || !encoder->IsInitialized())
        {
            ReleaseStreamingFrame(frame);
            continue;
        }
        if (callbackAccess == nullptr)
        {
            ReleaseStreamingFrame(frame);
            continue;
        }

        if (keyframeForcePending_.exchange(false) || forceKeyframe)
        {
            encoder->ForceKeyframe();
        }

        auto encodedFrame = std::make_shared<EncodedVideoFrame>();
        encodedFrame->frameIndex = frame.frameIndex;
        encodedFrame->timestampNs = frame.timestampNs;
        encodedFrame->codec = activeVideoCodec_.load();
        encodedFrame->alphaBlend = frame.alphaBlend;
        encodedFrame->packedAlpha = encoder->UsesPackedAlpha();
        encodedFrame->hasPose = frame.hasPose;
        if (frame.hasPose)
        {
            memcpy(encodedFrame->headPosition, frame.headPosition, sizeof(float) * 3);
            memcpy(encodedFrame->headOrientation, frame.headOrientation, sizeof(float) * 4);
        }

        const uint32_t submittedFrameIndex = frame.frameIndex;
        bool encoded = encoder->EncodeStereo(
            std::move(frame.source),
            frame.timestampNs,
            [encodedFrame](const uint8_t* nalData, size_t nalSize, bool isKeyframe, int64_t /*pts*/)
            {
                if (nalData == nullptr || nalSize == 0 ||
                    nalSize > oxr::protocol::TCP_MAX_RECORD_PAYLOAD - sizeof(oxr::protocol::TcpVideoNalHeader))
                {
                    return;
                }

                EncodedNalUnit nal = {};
                nal.isKeyframe = isKeyframe;
                nal.tcpPayload.resize(sizeof(oxr::protocol::TcpVideoNalHeader) + nalSize);

                oxr::protocol::TcpVideoNalHeader nalHeader = {};
                nalHeader.presentationTimeNs = encodedFrame->timestampNs;
                nalHeader.frameIndex = encodedFrame->frameIndex;
                nalHeader.payloadSize = static_cast<uint32_t>(nalSize);
                nalHeader.flags = oxr::protocol::VIDEO_FLAG_STEREO;
                if (encodedFrame->alphaBlend)
                {
                    nalHeader.flags |= oxr::protocol::VIDEO_FLAG_ALPHA_BLEND;
                }
                if (encodedFrame->packedAlpha)
                {
                    nalHeader.flags |= oxr::protocol::VIDEO_FLAG_PACKED_ALPHA;
                }
                if (isKeyframe)
                {
                    nalHeader.flags |= oxr::protocol::VIDEO_FLAG_KEYFRAME;
                }
                nalHeader.codec = static_cast<uint8_t>(encodedFrame->codec);

                memcpy(nal.tcpPayload.data(), &nalHeader, sizeof(nalHeader));
                memcpy(nal.tcpPayload.data() + sizeof(nalHeader), nalData, nalSize);
                encodedFrame->nals.push_back(std::move(nal));
            },
            [callbackAccess, telemetry, queueWaitMs, encoder, config, encodedFrame](
                const VideoEncoder::FrameMetrics& metrics)
            {
                std::lock_guard<std::mutex> callbackLock(callbackAccess->mutex);
                StreamingServer* server = callbackAccess->accepting
                    ? callbackAccess->server
                    : nullptr;
                if (server == nullptr)
                {
                    return;
                }

                if (!metrics.frameDropped && !encodedFrame->nals.empty())
                {
                    size_t encodedBytes = 0;
                    for (const EncodedNalUnit& nal : encodedFrame->nals)
                    {
                        if (nal.tcpPayload.size() > sizeof(oxr::protocol::TcpVideoNalHeader))
                        {
                            encodedBytes += nal.tcpPayload.size() - sizeof(oxr::protocol::TcpVideoNalHeader);
                        }
                    }
                    {
                        std::lock_guard<std::mutex> bytesLock(telemetry->frameBytesMutex);
                        telemetry->frameBytes.push_back(encodedBytes);
                    }
                    server->QueueEncodedVideoFrame(std::move(*encodedFrame));
                }
                else if (metrics.frameDropped)
                {
                    server->encoderDroppedFramesTotalForAbr_.fetch_add(1);
                }

                telemetry->gpuCopyMs.Add(metrics.gpuCopyMs);
                telemetry->encodeSubmitMs.Add(metrics.encodeSubmitMs);
                telemetry->callbackLatencyMs.Add(metrics.callbackLatencyMs);
                telemetry->totalPipelineMs.Add(queueWaitMs + metrics.totalLatencyMs);

                if (!metrics.frameDropped)
                {
                    float smoothed = static_cast<float>(queueWaitMs + metrics.totalLatencyMs);
                    float previous = server->serverPipelineLatencyMs_.load();
                    server->serverPipelineLatencyMs_.store(previous * 0.85f + smoothed * 0.15f);
                    server->UpdatePredictionHorizon();
                }

                std::lock_guard<std::mutex> logLock(telemetry->logMutex);
                auto now = Clock::now();
                if (now - telemetry->lastLogTime >= std::chrono::seconds(1))
                {
                    MetricSummary queueSummary = telemetry->queueWaitMs.Consume();
                    MetricSummary gpuSummary = telemetry->gpuCopyMs.Consume();
                    MetricSummary submitSummary = telemetry->encodeSubmitMs.Consume();
                    MetricSummary callbackSummary = telemetry->callbackLatencyMs.Consume();
                    MetricSummary totalSummary = telemetry->totalPipelineMs.Consume();
                    std::vector<size_t> frameBytes;
                    {
                        std::lock_guard<std::mutex> bytesLock(telemetry->frameBytesMutex);
                        frameBytes.swap(telemetry->frameBytes);
                    }
                    const EncodedFrameBytesSummary bytesSummary =
                        SummarizeEncodedFrameBytes(std::move(frameBytes));

                    const uint32_t replacedFrames = server->replacedFrameCount_.exchange(0);
                    const uint32_t encoderDrops = encoder->GetDroppedFrameCount();
                    const uint32_t keyframeRequests = server->requestKeyframeCount_.exchange(0);
                    const uint32_t pendingDepthMax = server->pendingFrameDepthMax_.exchange(0);
                    const uint32_t videoSendDepthMax = server->videoSendQueueDepthMax_.exchange(0);
                    const uint32_t videoSendDrops = server->videoSendDroppedFrames_.exchange(0);
                    const uint32_t videoTcpFailures = server->videoTcpSendFailures_.exchange(0);
                    const uint32_t pacedFlushes = server->videoPacedFlushes_.exchange(0);
                    const uint32_t udpSendFailures = server->videoUdpSendFailures_.exchange(0);
                    const uint32_t pacingLateUs = server->videoPacingMaxLatenessUs_.exchange(0);
                    const uint32_t udpRetransmits =
                        server->videoUdpRetransmittedPackets_.exchange(0);
                    std::string abrModeName;
                    std::string abrStateName;
                    std::string abrProfileName;
                    {
                        std::lock_guard<std::mutex> abrLock(server->abrStateMutex_);
                        abrModeName = server->abrModeName_;
                        abrStateName = server->abrStateName_;
                        abrProfileName = server->abrProfileName_;
                    }

                    const StreamLayoutState layoutState = server->GetStreamLayoutState();
                    const ActiveSessionConfig sessionConfig = server->GetActiveSessionConfig();
                    const bool tenBitActive = encoder->IsTenBitActive();
                    server->tenBitEncodingActive_.store(tenBitActive);
                    const bool liveReconfigureReady =
                        oxrsys::streaming_reconfigure::AllowsLiveReconfigure(
                            server->clientUsesUsbAdb_.load(),
                            server->clientSupportsStreamReconfigure_.load());
                    RuntimeStatus::StreamingStats stats = {};
                    stats.refreshRateHz = server->targetRefreshRateHz_.load();
                    stats.currentBitrateMbps = server->currentBitrateMbps_.load();
                    stats.maxBitrateMbps = server->configMaxBitrateMbps_.load();
                    stats.configuredBitrateMbps = config.bitrateMbps;
                    stats.renderWidth = server->renderWidth_ * 2;
                    stats.renderHeight = server->renderHeight_;
                    stats.encodedWidth = layoutState.encodedWidth;
                    stats.encodedHeight = layoutState.encodedHeight;
                    stats.videoCodec = VideoCodecName(server->activeVideoCodec_.load());
                    stats.encoderPreset = config.encoderPreset;
                    stats.encoder10BitActive = tenBitActive;
                    const bool foveatedEncodingActive =
                        server->clientFoveatedEncodingActive_.load();
                    stats.foveatedEncodingPreset = foveatedEncodingActive
                        ? sessionConfig.foveatedEncodingPreset
                        : "off";
                    stats.foveatedEncodingRequestedPreset = sessionConfig.foveatedEncodingPreset;
                    stats.foveatedEncodingActive = foveatedEncodingActive;
                    if (sessionConfig.foveatedEncodingPreset == "off")
                    {
                        stats.foveatedEncodingStatus = "off";
                    }
                    else if (foveatedEncodingActive)
                    {
                        stats.foveatedEncodingStatus = "active";
                    }
                    else if (!layoutState.foveatedEncodingActive &&
                             layoutState.activeResolutionScale < 0.999f)
                    {
                        stats.foveatedEncodingStatus = "inactive_resolution_scale";
                    }
                    else if (!layoutState.foveatedEncodingActive)
                    {
                        stats.foveatedEncodingStatus = "unavailable";
                    }
                    else if (!server->clientSupportsFoveatedEncoding_.load())
                    {
                        stats.foveatedEncodingStatus = "client_unsupported";
                    }
                    else
                    {
                        stats.foveatedEncodingStatus = "inactive";
                    }
                    stats.clientFoveationPreset = config.clientFoveationPreset;
                    stats.clientUpscaling = sessionConfig.clientUpscaling;
                    stats.clientReprojectionMode =
                        ClientReprojectionModeName(server->clientReprojectionMode_.load());
                    stats.abrMode = abrModeName;
                    stats.abrState = abrStateName;
                    stats.abrProfile = abrProfileName;
                    stats.resolutionScale = layoutState.activeResolutionScale;
                    stats.dynamicResolutionMinScale = sessionConfig.dynamicResolutionMinScale;
                    stats.streamReconfigure = liveReconfigureReady;
                    stats.streamConfigSequence = layoutState.streamConfigSequence;
                    stats.passthroughEnabled = config.passthroughEnabled;
                    stats.passthroughSupported =
                        server->clientSupportsMixedRealityPassthrough_.load();
                    stats.passthroughReady =
                        stats.passthroughEnabled && stats.passthroughSupported;
                    stats.occlusionMode = "off";
                    stats.spatialEnabled = false;
                    stats.headsetAudio = false;
                    stats.serverPipelineLatencyMs = server->serverPipelineLatencyMs_.load();
                    stats.clientPipelineLatencyMs = server->clientPipelineLatencyMs_.load();
                    stats.clientReceiveToSubmitMs = server->clientReceiveToSubmitMs_.load();
                    stats.clientDecodeMs = server->clientDecodeLatencyMs_.load();
                    stats.clientCompositorMs = server->clientCompositorLatencyMs_.load();
                    stats.predictionHorizonMs = server->trackingReceiver_
                        ? server->trackingReceiver_->GetPredictionHorizonMs()
                        : 0.0f;
                    stats.displayedFrameAgeMs = server->clientDisplayedFrameAgeMs_.load();
                    stats.encodeQueueAverageMs = queueSummary.average;
                    stats.encodeQueueP95Ms = queueSummary.p95;
                    stats.encodeGpuAverageMs = gpuSummary.average;
                    stats.encodeGpuP95Ms = gpuSummary.p95;
                    stats.encodeSubmitAverageMs = submitSummary.average;
                    stats.encodeSubmitP95Ms = submitSummary.p95;
                    stats.encodeCallbackAverageMs = callbackSummary.average;
                    stats.encodeCallbackP95Ms = callbackSummary.p95;
                    stats.encodeTotalAverageMs = totalSummary.average;
                    stats.encodeTotalP95Ms = totalSummary.p95;
                    stats.encodedFramesTotal = encoder->GetEncodedFrameCount();
                    stats.encoderDroppedFramesTotal = encoderDrops;
                    stats.replacedFramesDelta = replacedFrames;
                    stats.keyframeRequestsDelta = keyframeRequests;
                    stats.pendingDepthMax = pendingDepthMax;
                    stats.videoSendQueueDepthMax = videoSendDepthMax;
                    stats.videoSendDroppedFramesDelta = videoSendDrops;
                    stats.videoTcpSendFailuresDelta = videoTcpFailures;
                    stats.videoUdpRetransmittedPacketsDelta = udpRetransmits;
                    stats.reprojectedFramesDelta = server->clientReprojectedFramesDelta_.load();
                    stats.staleFrameReusesDelta = server->clientStaleFrameReusesDelta_.load();
                    stats.renderPoseFallbacksDelta =
                        server->clientRenderPoseFallbacksDelta_.load();
                    RuntimeStatus::SetStreamingStats(stats);

                    spdlog::info(
                        "StreamingServer: encode queue(avg/p95={:.2f}/{:.2f}ms) gpu({:.2f}/{:.2f}) "
                        "submit({:.3f}/{:.3f}) callback({:.2f}/{:.2f}) total({:.2f}/{:.2f}) "
                        "replaced={} encDrops={} keyframeReq={} depthMax={} sendDepth={} sendDrops={} "
                        "tcpFail={} udpRetrans={} abr={}/{} profile={} displayedAge={:.2f}ms reproj={} stale={} poseFallbacks={} "
                        "pacing={:.1f}/{:.1f}ms pacedFlush={} udpSendFail={} pacingLateMax={}us "
                        "frameBytes(min/med/max)={}/{}/{} small={}/{}",
                        queueSummary.average, queueSummary.p95,
                        gpuSummary.average, gpuSummary.p95,
                        submitSummary.average, submitSummary.p95,
                        callbackSummary.average, callbackSummary.p95,
                        totalSummary.average, totalSummary.p95,
                        replacedFrames,
                        encoderDrops,
                        keyframeRequests,
                        pendingDepthMax,
                        videoSendDepthMax,
                        videoSendDrops,
                        videoTcpFailures,
                        udpRetransmits,
                        abrModeName,
                        abrStateName,
                        abrProfileName,
                        server->clientDisplayedFrameAgeMs_.load(),
                        server->clientReprojectedFramesDelta_.load(),
                        server->clientStaleFrameReusesDelta_.load(),
                        server->clientRenderPoseFallbacksDelta_.load(),
                        server->videoPacingWindowMsForLog_.load(),
                        server->videoPacingKeyframeWindowMsForLog_.load(),
                        pacedFlushes, udpSendFailures, pacingLateUs,
                        bytesSummary.min, bytesSummary.median, bytesSummary.max,
                        bytesSummary.small, bytesSummary.count);

                    telemetry->lastLogTime = now;
                }
            },
            [this]
            {
                // A newer frame finished while this one was waited for: encode that one instead.
                if (!frameQueue_.HasFinishedPendingFrame())
                {
                    return false;
                }
                replacedFrameCount_.fetch_add(1);
                return true;
            });

        ReleaseStreamingFrame(frame);

        if (!encoded)
        {
            pendingFrameDepthMax_.store(std::max(
                pendingFrameDepthMax_.load(), encoder->GetInFlightFrameCount()));
        }

        static uint32_t logFrameCounter = 0;
        if (++logFrameCounter <= 5 || logFrameCounter % 300 == 0)
        {
            spdlog::info("StreamingServer: queued frame #{} encodeSubmitted={} queueWait={:.2f}ms inflight={}",
                          submittedFrameIndex, encoded, queueWaitMs, encoder->GetInFlightFrameCount());
        }
    }

    spdlog::info("StreamingServer: Encode thread ended");
}

void StreamingServer::HandleClientConnect(const oxr::protocol::ClientConnect& clientConnect,
                                          const sockaddr_in& clientAddr)
{
    std::lock_guard<std::mutex> transitionLock(disconnectMutex_);
    if (!running_.load())
    {
        return;
    }

    char ipStr[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &clientAddr.sin_addr, ipStr, sizeof(ipStr));
    std::string p2pInterfaceName;
    const bool candidateUsesPeerToPeer = IsPeerToPeerSource(clientAddr, &p2pInterfaceName);

    // One client at a time. A ClientConnect from a second address while a client is
    // streaming would take the session over and rebuild its encoder underneath it,
    // and two tracking clocks interleaved in one TrackingReceiver make the rendered head
    // pose jump. The connected address may always reconnect (a resent ClientConnect, or a
    // restart on a new port before the liveness watchdog has noticed).
    {
        std::string connectedIp;
        std::string connectedName;
        oxrsys::ClientAdmissionDecision admission;
        {
            std::lock_guard<std::mutex> lock(clientMutex_);
            connectedIp = clientIp_;
            connectedName = clientName_;
            admission = oxrsys::EvaluateClientAdmission(
                clientAdmission_, state_.load() == State::Connected, connectedIp, ipStr,
                SteadyClockNowNs(), kClientAdmissionLogIntervalNs, clientUsesUsbAdb_.load(),
                /*candidateUsesUsbAdb=*/false, clientUsesPeerToPeer_.load(),
                candidateUsesPeerToPeer);
        }
        if (!admission.accept)
        {
            if (admission.log)
            {
                spdlog::warn("StreamingServer: refusing ClientConnect from {} while '{}' ({}) is "
                             "connected; disconnect it first",
                             ipStr, connectedName, connectedIp);
            }
            const std::string refusedName(
                clientConnect.deviceName,
                BoundedStringLength(clientConnect.deviceName, sizeof(clientConnect.deviceName)));
            RuntimeStatus::SetLastRefusedClient(
                refusedName.empty() ? ipStr : std::string(ipStr) + " (" + refusedName + ")");
            SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::Busy, connectedName,
                              &clientAddr);
            return;
        }
    }
    if (KeepStreamForRepeatedConnect(clientConnect, /*usbAdb=*/false, ntohs(clientAddr.sin_port),
                                     candidateUsesPeerToPeer))
    {
        SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::Accepted, {}, &clientAddr);
        return;
    }

    // A new client brings a new clock; drop the previous client's tracking history so its
    // last timestamp cannot shadow every packet of this one (see TrackingReceiver::ResetHistory).
    // From here on only this address may send tracking.
    if (trackingReceiver_)
    {
        trackingReceiver_->SetClientAddress(clientAddr.sin_addr.s_addr);
        trackingReceiver_->ResetHistory();
    }

    std::string clientName(clientConnect.deviceName,
        BoundedStringLength(clientConnect.deviceName, sizeof(clientConnect.deviceName)));

    const uint32_t peerAddrHostOrder = ntohl(clientAddr.sin_addr.s_addr);
    const bool isVisionPro = oxrsys::streaming_transport::IsVisionProClientName(clientName);
    bool peerToPeerOnWiredUsbInterface = false;
    if (isVisionPro && candidateUsesPeerToPeer && !p2pInterfaceName.empty())
    {
        const std::unordered_set<std::string> usbInterfaces =
            EnumerateWiredUsbEthernetInterfaceNames();
        peerToPeerOnWiredUsbInterface =
            usbInterfaces.find(p2pInterfaceName) != usbInterfaces.end();
    }
    const std::vector<oxrsys::streaming_transport::Ipv4Subnet> wiredUsbSubnets =
        isVisionPro && !candidateUsesPeerToPeer &&
            !oxrsys::streaming_transport::IsUsbNetworkClientAddress(peerAddrHostOrder)
            ? EnumerateWiredUsbIpv4Subnets()
            : std::vector<oxrsys::streaming_transport::Ipv4Subnet>{};
    const oxrsys::streaming_transport::UdpTransport udpTransport =
        oxrsys::streaming_transport::ClassifyUdpTransport(
            peerAddrHostOrder, wiredUsbSubnets, isVisionPro, peerToPeerOnWiredUsbInterface);

    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        clientIp_ = ipStr;
        clientPort_ = ntohs(clientAddr.sin_port);
        clientName_ = clientName;
        clientUsesUsbAdb_.store(false);
        clientUsesUsbNetwork_.store(
            udpTransport == oxrsys::streaming_transport::UdpTransport::UsbNcm);
        clientUsesAvpUsb_.store(
            udpTransport == oxrsys::streaming_transport::UdpTransport::AvpUsb);
        clientUsesPeerToPeer_.store(candidateUsesPeerToPeer);
    }
    clientSupportsControlReplies_.store(false);
    clientSupportsStreamReconfigure_.store(
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_STREAM_RECONFIGURE));
    const bool clientSupportsPassthrough =
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_MIXED_REALITY_PASSTHROUGH);
    clientSupportsMixedRealityPassthrough_.store(clientSupportsPassthrough);
    const bool clientSupportsMixedRealityAlpha =
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_MIXED_REALITY_ALPHA);
    clientSupportsMixedRealityAlpha_.store(clientSupportsMixedRealityAlpha);
    appSubmittedAlphaBlendFrame_.store(false);
    clientSupportsSpatialEntity_.store(
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_SPATIAL_ENTITY));
    if (Config::Get().GetValues().passthroughEnabled && !clientSupportsPassthrough)
    {
        spdlog::warn("StreamingServer: client '{}' did not advertise passthrough support; app alpha/source-alpha frames will be streamed without headset passthrough",
                     clientName);
    }
    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->nackCache.Clear();
        packetDispatchState_->clientIp = ipStr;
        packetDispatchState_->videoSocket = videoSocket_;
        packetDispatchState_->videoUsesTcp = false;
        packetDispatchState_->acceptingPackets = true;
    }
    uint32_t negotiatedRefresh = clientConnect.refreshRateHz > 0
        ? clientConnect.refreshRateHz
        : refreshRateHz_;
    spdlog::info("StreamingServer: WiFi client '{}' refresh report={}Hz server_target={}Hz negotiated={}Hz",
                 clientName,
                 clientConnect.refreshRateHz,
                 refreshRateHz_,
                 negotiatedRefresh);
    targetRefreshRateHz_.store(negotiatedRefresh);
    UpdatePredictionHorizon();

    {
        State expected = state_.load();
        while (expected != State::Stopped && running_.load() &&
               !state_.compare_exchange_weak(expected, State::Connected))
        {
        }
        if (!running_.load() || state_.load() == State::Stopped)
        {
            return;
        }
    }
    ResetClientLiveness();

    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        JoinWorkerThread(broadcastThread_, "broadcast");
    }
    if (!running_.load())
    {
        return;
    }

    bool encoderReady = false;
    std::string connectError;
    {
        std::lock_guard<std::mutex> lock(encoderMutex_);
        bool encoderReplacementDeferred = false;
        if (encoder_ != nullptr)
        {
            InvalidateCallbackAccess();
            if (!encoder_->Shutdown())
            {
                encoderReplacementDeferred = true;
                spdlog::warn(
                    "StreamingServer: previous encoder is still draining; rejecting WiFi reconnect");
            }
            else
            {
                encoder_.reset();
            }
        }
        if (!encoderReplacementDeferred && encoder_ == nullptr)
        {
            encoder_ = std::make_shared<VideoEncoder>();
        }
        else if (encoderReplacementDeferred)
        {
            // Leave encoderReady false. The common failure path below resumes
            // discovery; a later connection retries the bounded drain.
            spdlog::warn("StreamingServer: WiFi encoder replacement deferred");
            connectError = "The previous video encoder is still shutting down";
        }
        if (encoderReplacementDeferred)
        {
            // Retain the previous generation for the next bounded retry.
        }
        else if (IsGraphicsContextValid(graphicsContext_))
        {
            RenewCallbackAccess();
            const ConfigValues config = Config::Get().GetValues();
            const VideoEncoder::BackendCapabilities backendCapabilities =
                VideoEncoder::QueryBackendCapabilities(&graphicsContext_);
            const std::vector<oxr::protocol::VideoCodec> codecCandidates =
                oxrsys::video_codec_selection::BuildCodecCandidates(
                    config.videoCodec, clientConnect, backendCapabilities);
            if (codecCandidates.empty())
            {
                spdlog::error("StreamingServer: client '{}' has no compatible video codec for {} ({})",
                              clientName,
                              backendCapabilities.backendName,
                              backendCapabilities.unsupportedReason.empty()
                                  ? "no matching client/backend codec"
                                  : backendCapabilities.unsupportedReason);
                connectError = "No video codec is supported by both '" + clientName +
                               "' and " + backendCapabilities.backendName;
                encoder_.reset();
            }
            else
            {
                uint32_t bitrateMbps =
                    (clientConnect.maxBitrateMbps != oxr::protocol::CLIENT_MAX_BITRATE_USE_SERVER_CONFIG)
                    ? std::min(config.bitrateMbps, clientConnect.maxBitrateMbps)
                    : config.bitrateMbps;
                configMaxBitrateMbps_.store(bitrateMbps);
                currentBitrateMbps_.store(bitrateMbps);
                requestKeyframeTotalForAbr_.store(0);
                videoSendDroppedFramesTotalForAbr_.store(0);
                encoderDroppedFramesTotalForAbr_.store(0);
                submittedFramesTotalForAbr_.store(0);
                videoUdpRetransmittedPacketsTotalForAbr_.store(0);
                {
                    std::lock_guard<std::mutex> streamConfigLock(streamConfigMutex_);
                    ResetPendingStreamConfigLocked();
                }
                const oxrsys::streaming_layout::SessionConfigSnapshot sessionSnapshot =
                    oxrsys::streaming_layout::BuildSessionSnapshot(
                        renderWidth_, renderHeight_,
                        config.resolutionScale, config.dynamicResolutionMinScale,
                        config.abrMode, config.foveatedEncodingPreset,
                        config.clientUpscaling, foveatedEncodingSupported_,
                        /*reliableControlTransport=*/false,
                        clientSupportsStreamReconfigure_.load());
                {
                    std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
                    streamLayout_ = sessionSnapshot.layoutState;
                }
                const StreamLayoutState& layoutState = sessionSnapshot.layoutState;
                const oxr::protocol::FoveationLayout& layout = layoutState.foveation.layout;
                const bool clientSupportsFoveatedEncoding =
                    HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_FOVEATED_ENCODING);
                clientSupportsFoveatedEncoding_.store(clientSupportsFoveatedEncoding);
                // BuildServerAnnounce sets SERVER_FEATURE_FOVEATION_EYE_CENTER from this same stored layout.
                clientSupportsFoveationEyeCenter_.store(oxrsys::streaming_reconfigure::UsesFoveationEyeCenter(
                    layoutState.foveatedEncodingActive,
                    HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_FOVEATION_EYE_CENTER)));
                const bool useFoveatedEncoding =
                    layoutState.foveatedEncodingActive && clientSupportsFoveatedEncoding;
                clientFoveatedEncodingActive_.store(useFoveatedEncoding);

                ActiveSessionConfig sessionConfig = {};
                sessionConfig.abrMode = sessionSnapshot.abrMode;
                sessionConfig.resolutionScale = sessionSnapshot.resolutionScale;
                sessionConfig.dynamicResolutionMinScale = sessionSnapshot.dynamicResolutionMinScale;
                sessionConfig.foveatedEncodingPreset = sessionSnapshot.foveatedEncodingPreset;
                sessionConfig.clientUpscaling = sessionSnapshot.clientUpscaling;
                sessionConfig.baselineEncodedPixels = sessionSnapshot.baselineEncodedPixels;
                SetActiveSessionConfig(sessionConfig);

                std::string initialAbrProfile;
                {
                    std::lock_guard<std::mutex> abrLock(abrMutex_);
                    lastKeyframeRequestCountForAbr_ = 0;
                    lastVideoSendDroppedFrameCountForAbr_ = 0;
                    lastEncoderDroppedFrameCountForAbr_ = 0;
                    lastUdpRetransmitsForAbr_ = 0;
                    lastSubmittedFrameCountForAbr_ = 0;
                    lastAbrReportTimeNs_ = 0;
                    abrController_.Reset(sessionConfig.abrMode,
                                         bitrateMbps,
                                         bitrateMbps,
                                         sessionConfig.resolutionScale,
                                         sessionConfig.dynamicResolutionMinScale,
                                         sessionSnapshot.liveReconfigureAllowed);
                    initialAbrProfile = abrController_.CurrentProfile();
                }
                {
                    std::lock_guard<std::mutex> abrLock(abrStateMutex_);
                    abrModeName_ = oxrsys::streaming_abr::ToString(sessionConfig.abrMode);
                    abrStateName_ = "stable";
                    abrProfileName_ = initialAbrProfile;
                }

                VideoEncoder::FoveationSettings foveationSettings =
                    BuildEncoderFoveationSettings(useFoveatedEncoding, layout);
                foveationSettings.eyeCentered = clientSupportsFoveationEyeCenter_.load();
                encoder_->SetFoveationSettings(foveationSettings);
                if (layoutState.foveatedEncodingActive && !clientSupportsFoveatedEncoding)
                {
                    spdlog::warn("StreamingServer: client '{}' did not advertise foveated encoding support; sending reduced normal video",
                                 clientName);
                }
                for (const oxr::protocol::VideoCodec selectedCodec : codecCandidates)
                {
                    const bool requestTenBit = backendCapabilities.supportsTenBitH265 &&
                        config.encoder10Bit &&
                        selectedCodec == oxr::protocol::VideoCodec::H265 &&
                        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_TEN_BIT_ENCODING);
                    tenBitEncodingRequested_.store(requestTenBit);
                    encoder_->SetTenBitEncoding(requestTenBit);
                    const bool usePackedAlpha = oxrsys::runtime::ShouldEnablePackedAlpha(
                        config.passthroughEnabled,
                        config.appAlphaBlendPassthrough,
                        clientSupportsMixedRealityAlpha,
                        appSubmittedAlphaBlendFrame_.load());
                    packedAlphaActive_.store(usePackedAlpha);
                    encoder_->SetPackedAlpha(usePackedAlpha);
                    if (encoder_->Initialize(layoutState.encodedWidth, layoutState.encodedHeight, negotiatedRefresh,
                                             bitrateMbps, graphicsContext_, selectedCodec))
                    {
                        const bool activeTenBit = encoder_->IsTenBitActive();
                        tenBitEncodingActive_.store(activeTenBit);
                        if (config.videoCodec != "auto" &&
                            selectedCodec != oxrsys::video_codec_selection::ParseConfiguredVideoCodec(config.videoCodec))
                        {
                            spdlog::warn("StreamingServer: configured video_codec='{}' failed or is unavailable for client '{}' on {}; using {}",
                                         config.videoCodec,
                                         clientName,
                                         backendCapabilities.backendName,
                                         VideoCodecName(selectedCodec));
                        }
                        activeVideoCodec_.store(selectedCodec);
                        encoder_->ForceKeyframe();
                        ResetKeyframeRequests();
                        {
                            std::lock_guard<std::mutex> clientLock(clientMutex_);
                            connectedClientConnect_ = clientConnect;
                            repeatedConnectLogged_ = false;
                        }
                        frameIndex_.store(0, std::memory_order_relaxed);
                        encoderReady = true;
                        const char* transportLabel =
                            udpTransport == oxrsys::streaming_transport::UdpTransport::UsbNcm ? "USB network" :
                            udpTransport == oxrsys::streaming_transport::UdpTransport::AvpUsb ? "AVP USB Ethernet" :
                            "WiFi";
                        spdlog::info("StreamingServer: Client connected via {}: {} ({}:{}) refresh={}Hz codec={} tenBit={} backend={}",
                                      transportLabel,
                                      clientName, ipStr, ntohs(clientAddr.sin_port), negotiatedRefresh,
                                      VideoCodecName(selectedCodec), activeTenBit, backendCapabilities.backendName);
                        break;
                    }
                    spdlog::warn("StreamingServer: {} failed to initialize {}; trying fallback codec if available",
                                 backendCapabilities.backendName,
                                 VideoCodecName(selectedCodec));
                }
                if (!encoderReady)
                {
                    tenBitEncodingRequested_.store(false);
                    tenBitEncodingActive_.store(false);
                    packedAlphaActive_.store(false);
                    spdlog::error("StreamingServer: Failed to initialize VideoEncoder for any compatible WiFi codec");
                    connectError = "The video encoder failed to initialize for every compatible codec";
                    encoder_.reset();
                }
            }
        }
        else
        {
            spdlog::warn("StreamingServer: No graphics device set, cannot encode video");
            connectError = "No graphics device is available to encode video";
            encoder_.reset();
        }
    }

    if (!running_.load())
    {
        InvalidateCallbackAccess();
        return;
    }

    RuntimeStatus::SetLastError(connectError);
    if (encoderReady)
    {
        const char* transportName = oxrsys::streaming_transport::UdpTransportName(udpTransport);
        RuntimeStatus::SetStreaming(transportName, clientName);
        HoldIdleSleepAssertion();
        lastVideoSentNs_.store(SteadyClockNowNs());
        clientSupportsControlReplies_.store(oxrsys::SupportsControlReplies(clientConnect));
        SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::Accepted, {}, &clientAddr);
    }
    else
    {
        SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::EncoderFailed, {},
                          &clientAddr);
        ResetFailedConnectLocked();
    }

}

void StreamingServer::HandleUsbClientConnect(const oxr::protocol::ClientConnect& clientConnect)
{
    std::lock_guard<std::mutex> transitionLock(disconnectMutex_);
    if (!running_.load())
    {
        return;
    }

    // Same one-client rule as HandleClientConnect: a USB client may not take over a WiFi
    // session. A USB client owning the session may reconnect.
    {
        std::string connectedIp;
        std::string connectedName;
        oxrsys::ClientAdmissionDecision admission;
        {
            std::lock_guard<std::mutex> lock(clientMutex_);
            connectedIp = clientIp_;
            connectedName = clientName_;
            admission = oxrsys::EvaluateClientAdmission(
                clientAdmission_, state_.load() == State::Connected, connectedIp, "USB ADB",
                SteadyClockNowNs(), kClientAdmissionLogIntervalNs, clientUsesUsbAdb_.load(),
                /*candidateUsesUsbAdb=*/true, clientUsesPeerToPeer_.load(),
                /*candidateUsesPeerToPeer=*/false);
        }
        if (!admission.accept)
        {
            if (admission.log)
            {
                spdlog::warn("StreamingServer: refusing USB ADB ClientConnect while '{}' ({}) is "
                             "connected; disconnect it first",
                             connectedName, connectedIp);
            }
            const std::string refusedName(
                clientConnect.deviceName,
                BoundedStringLength(clientConnect.deviceName, sizeof(clientConnect.deviceName)));
            RuntimeStatus::SetLastRefusedClient(
                refusedName.empty() ? "USB ADB" : "USB ADB (" + refusedName + ")");
            SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::Busy, connectedName,
                              nullptr);
            return;
        }
    }
    if (KeepStreamForRepeatedConnect(clientConnect, /*usbAdb=*/true, oxr::protocol::CONTROL_PORT,
                                     /*peerToPeer=*/false))
    {
        SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::Accepted, {}, nullptr);
        return;
    }

    // Same as HandleClientConnect: a new client brings a new clock. USB tracking arrives over
    // TCP, so no UDP sender is the client.
    if (trackingReceiver_)
    {
        trackingReceiver_->SetClientAddress(0);
        trackingReceiver_->ResetHistory();
    }

    std::string clientName(clientConnect.deviceName,
        BoundedStringLength(clientConnect.deviceName, sizeof(clientConnect.deviceName)));
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        clientIp_ = "127.0.0.1";
        clientPort_ = oxr::protocol::CONTROL_PORT;
        clientName_ = clientName;
        clientUsesUsbAdb_.store(true);
        clientUsesUsbNetwork_.store(false);
        clientUsesAvpUsb_.store(false);
        clientUsesPeerToPeer_.store(false);
    }
    clientSupportsControlReplies_.store(false);
    clientSupportsStreamReconfigure_.store(
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_STREAM_RECONFIGURE));
    const bool clientSupportsPassthrough =
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_MIXED_REALITY_PASSTHROUGH);
    clientSupportsMixedRealityPassthrough_.store(clientSupportsPassthrough);
    const bool clientSupportsMixedRealityAlpha =
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_MIXED_REALITY_ALPHA);
    clientSupportsMixedRealityAlpha_.store(clientSupportsMixedRealityAlpha);
    appSubmittedAlphaBlendFrame_.store(false);
    clientSupportsSpatialEntity_.store(
        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_SPATIAL_ENTITY));
    if (Config::Get().GetValues().passthroughEnabled && !clientSupportsPassthrough)
    {
        spdlog::warn("StreamingServer: USB client '{}' did not advertise passthrough support; app alpha/source-alpha frames will be streamed without headset passthrough",
                     clientName);
    }
    {
        std::lock_guard<std::mutex> tcpLock(tcpSocketMutex_);
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->clientIp.clear();
        packetDispatchState_->videoSocket = tcpVideoClientSocket_;
        packetDispatchState_->videoUsesTcp = true;
        packetDispatchState_->acceptingPackets = true;
    }
    uint32_t negotiatedRefresh = clientConnect.refreshRateHz > 0
        ? clientConnect.refreshRateHz
        : refreshRateHz_;
    spdlog::info("StreamingServer: USB client '{}' refresh report={}Hz server_target={}Hz negotiated={}Hz",
                 clientName,
                 clientConnect.refreshRateHz,
                 refreshRateHz_,
                 negotiatedRefresh);
    targetRefreshRateHz_.store(negotiatedRefresh);
    UpdatePredictionHorizon();

    {
        State expected = state_.load();
        while (expected != State::Stopped && running_.load() &&
               !state_.compare_exchange_weak(expected, State::Connected))
        {
        }
        if (!running_.load() || state_.load() == State::Stopped)
        {
            return;
        }
    }
    ResetClientLiveness();

    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        JoinWorkerThread(broadcastThread_, "broadcast");
    }
    if (!running_.load())
    {
        return;
    }

    bool encoderReady = false;
    std::string connectError;
    {
        std::lock_guard<std::mutex> lock(encoderMutex_);
        bool encoderReplacementDeferred = false;
        if (encoder_ != nullptr)
        {
            InvalidateCallbackAccess();
            if (!encoder_->Shutdown())
            {
                encoderReplacementDeferred = true;
                spdlog::warn(
                    "StreamingServer: previous encoder is still draining; rejecting USB reconnect");
            }
            else
            {
                encoder_.reset();
            }
        }
        if (!encoderReplacementDeferred && encoder_ == nullptr)
        {
            encoder_ = std::make_shared<VideoEncoder>();
        }
        else if (encoderReplacementDeferred)
        {
            spdlog::warn("StreamingServer: USB encoder replacement deferred");
            connectError = "The previous video encoder is still shutting down";
        }
        if (encoderReplacementDeferred)
        {
            // Retain the previous generation for the next bounded retry.
        }
        else if (IsGraphicsContextValid(graphicsContext_))
        {
            RenewCallbackAccess();
            const ConfigValues config = Config::Get().GetValues();
            const VideoEncoder::BackendCapabilities backendCapabilities =
                VideoEncoder::QueryBackendCapabilities(&graphicsContext_);
            const std::vector<oxr::protocol::VideoCodec> codecCandidates =
                oxrsys::video_codec_selection::BuildCodecCandidates(
                    config.videoCodec, clientConnect, backendCapabilities);
            if (codecCandidates.empty())
            {
                spdlog::error("StreamingServer: USB client '{}' has no compatible video codec for {} ({})",
                              clientName,
                              backendCapabilities.backendName,
                              backendCapabilities.unsupportedReason.empty()
                                  ? "no matching client/backend codec"
                                  : backendCapabilities.unsupportedReason);
                connectError = "No video codec is supported by both '" + clientName +
                               "' and " + backendCapabilities.backendName;
                encoder_.reset();
            }
            else
            {
                uint32_t bitrateMbps =
                    (clientConnect.maxBitrateMbps != oxr::protocol::CLIENT_MAX_BITRATE_USE_SERVER_CONFIG)
                    ? std::min(config.bitrateMbps, clientConnect.maxBitrateMbps)
                    : config.bitrateMbps;
                configMaxBitrateMbps_.store(bitrateMbps);
                currentBitrateMbps_.store(bitrateMbps);
                requestKeyframeTotalForAbr_.store(0);
                videoSendDroppedFramesTotalForAbr_.store(0);
                encoderDroppedFramesTotalForAbr_.store(0);
                submittedFramesTotalForAbr_.store(0);
                videoUdpRetransmittedPacketsTotalForAbr_.store(0);
                {
                    std::lock_guard<std::mutex> streamConfigLock(streamConfigMutex_);
                    ResetPendingStreamConfigLocked();
                }
                const oxrsys::streaming_layout::SessionConfigSnapshot sessionSnapshot =
                    oxrsys::streaming_layout::BuildSessionSnapshot(
                        renderWidth_, renderHeight_,
                        config.resolutionScale, config.dynamicResolutionMinScale,
                        config.abrMode, config.foveatedEncodingPreset,
                        config.clientUpscaling, foveatedEncodingSupported_,
                        /*reliableControlTransport=*/true,
                        clientSupportsStreamReconfigure_.load());
                {
                    std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
                    streamLayout_ = sessionSnapshot.layoutState;
                }
                const StreamLayoutState& layoutState = sessionSnapshot.layoutState;
                const oxr::protocol::FoveationLayout& layout = layoutState.foveation.layout;
                const bool clientSupportsFoveatedEncoding =
                    HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_FOVEATED_ENCODING);
                clientSupportsFoveatedEncoding_.store(clientSupportsFoveatedEncoding);
                // BuildServerAnnounce sets SERVER_FEATURE_FOVEATION_EYE_CENTER from this same stored layout.
                clientSupportsFoveationEyeCenter_.store(oxrsys::streaming_reconfigure::UsesFoveationEyeCenter(
                    layoutState.foveatedEncodingActive,
                    HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_FOVEATION_EYE_CENTER)));
                const bool useFoveatedEncoding =
                    layoutState.foveatedEncodingActive && clientSupportsFoveatedEncoding;
                clientFoveatedEncodingActive_.store(useFoveatedEncoding);

                ActiveSessionConfig sessionConfig = {};
                sessionConfig.abrMode = sessionSnapshot.abrMode;
                sessionConfig.resolutionScale = sessionSnapshot.resolutionScale;
                sessionConfig.dynamicResolutionMinScale = sessionSnapshot.dynamicResolutionMinScale;
                sessionConfig.foveatedEncodingPreset = sessionSnapshot.foveatedEncodingPreset;
                sessionConfig.clientUpscaling = sessionSnapshot.clientUpscaling;
                sessionConfig.baselineEncodedPixels = sessionSnapshot.baselineEncodedPixels;
                SetActiveSessionConfig(sessionConfig);

                std::string initialAbrProfile;
                {
                    std::lock_guard<std::mutex> abrLock(abrMutex_);
                    lastKeyframeRequestCountForAbr_ = 0;
                    lastVideoSendDroppedFrameCountForAbr_ = 0;
                    lastEncoderDroppedFrameCountForAbr_ = 0;
                    lastUdpRetransmitsForAbr_ = 0;
                    lastSubmittedFrameCountForAbr_ = 0;
                    lastAbrReportTimeNs_ = 0;
                    abrController_.Reset(sessionConfig.abrMode,
                                         bitrateMbps,
                                         bitrateMbps,
                                         sessionConfig.resolutionScale,
                                         sessionConfig.dynamicResolutionMinScale,
                                         sessionSnapshot.liveReconfigureAllowed);
                    initialAbrProfile = abrController_.CurrentProfile();
                }
                {
                    std::lock_guard<std::mutex> abrLock(abrStateMutex_);
                    abrModeName_ = oxrsys::streaming_abr::ToString(sessionConfig.abrMode);
                    abrStateName_ = "stable";
                    abrProfileName_ = initialAbrProfile;
                }

                VideoEncoder::FoveationSettings foveationSettings =
                    BuildEncoderFoveationSettings(useFoveatedEncoding, layout);
                foveationSettings.eyeCentered = clientSupportsFoveationEyeCenter_.load();
                encoder_->SetFoveationSettings(foveationSettings);
                if (layoutState.foveatedEncodingActive && !clientSupportsFoveatedEncoding)
                {
                    spdlog::warn("StreamingServer: USB client '{}' did not advertise foveated encoding support; sending reduced normal video",
                                 clientName);
                }
                for (const oxr::protocol::VideoCodec selectedCodec : codecCandidates)
                {
                    const bool requestTenBit = backendCapabilities.supportsTenBitH265 &&
                        config.encoder10Bit &&
                        selectedCodec == oxr::protocol::VideoCodec::H265 &&
                        HasClientCapability(clientConnect, oxr::protocol::CLIENT_CAPABILITY_TEN_BIT_ENCODING);
                    tenBitEncodingRequested_.store(requestTenBit);
                    encoder_->SetTenBitEncoding(requestTenBit);
                    const bool usePackedAlpha = oxrsys::runtime::ShouldEnablePackedAlpha(
                        config.passthroughEnabled,
                        config.appAlphaBlendPassthrough,
                        clientSupportsMixedRealityAlpha,
                        appSubmittedAlphaBlendFrame_.load());
                    packedAlphaActive_.store(usePackedAlpha);
                    encoder_->SetPackedAlpha(usePackedAlpha);
                    if (encoder_->Initialize(layoutState.encodedWidth, layoutState.encodedHeight, negotiatedRefresh,
                                             bitrateMbps, graphicsContext_, selectedCodec))
                    {
                        const bool activeTenBit = encoder_->IsTenBitActive();
                        tenBitEncodingActive_.store(activeTenBit);
                        if (config.videoCodec != "auto" &&
                            selectedCodec != oxrsys::video_codec_selection::ParseConfiguredVideoCodec(config.videoCodec))
                        {
                            spdlog::warn("StreamingServer: configured video_codec='{}' failed or is unavailable for USB client '{}' on {}; using {}",
                                         config.videoCodec,
                                         clientName,
                                         backendCapabilities.backendName,
                                         VideoCodecName(selectedCodec));
                        }
                        activeVideoCodec_.store(selectedCodec);
                        encoder_->ForceKeyframe();
                        ResetKeyframeRequests();
                        {
                            std::lock_guard<std::mutex> clientLock(clientMutex_);
                            connectedClientConnect_ = clientConnect;
                            repeatedConnectLogged_ = false;
                        }
                        frameIndex_.store(0, std::memory_order_relaxed);
                        encoderReady = true;
                        spdlog::info("StreamingServer: Client connected via usb_adb: {} refresh={}Hz codec={} tenBit={} backend={}",
                                      clientName, negotiatedRefresh,
                                      VideoCodecName(selectedCodec), activeTenBit, backendCapabilities.backendName);
                        break;
                    }
                    spdlog::warn("StreamingServer: {} failed to initialize {}; trying fallback codec if available",
                                 backendCapabilities.backendName,
                                 VideoCodecName(selectedCodec));
                }
                if (!encoderReady)
                {
                    tenBitEncodingRequested_.store(false);
                    tenBitEncodingActive_.store(false);
                    packedAlphaActive_.store(false);
                    spdlog::error("StreamingServer: Failed to initialize VideoEncoder for any compatible USB ADB codec");
                    connectError = "The video encoder failed to initialize for every compatible codec";
                    encoder_.reset();
                }
            }
        }
        else
        {
            spdlog::warn("StreamingServer: No graphics device set, cannot encode video");
            connectError = "No graphics device is available to encode video";
            encoder_.reset();
        }
    }

    if (!running_.load())
    {
        InvalidateCallbackAccess();
        return;
    }

    RuntimeStatus::SetLastError(connectError);
    if (encoderReady)
    {
        RuntimeStatus::SetStreaming("usb_adb", clientName);
        HoldIdleSleepAssertion();
        lastVideoSentNs_.store(SteadyClockNowNs());
        clientSupportsControlReplies_.store(oxrsys::SupportsControlReplies(clientConnect));
        SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::Accepted, {}, nullptr);
    }
    else
    {
        SendConnectResult(clientConnect, oxr::protocol::ConnectResultCode::EncoderFailed, {}, nullptr);
        ResetFailedConnectLocked();
    }
}

void StreamingServer::ResetFailedConnectLocked()
{
    ReleaseIdleSleepAssertion();
    InvalidateCallbackAccess();
    if (trackingReceiver_ != nullptr)
    {
        trackingReceiver_->SetClientAddress(0);
        trackingReceiver_->Reset();
    }
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        clientIp_.clear();
        clientName_.clear();
        clientPort_ = 0;
        connectedClientConnect_ = {};
        repeatedConnectLogged_ = false;
        clientUsesUsbAdb_.store(false);
        clientUsesUsbNetwork_.store(false);
        clientUsesAvpUsb_.store(false);
        clientUsesPeerToPeer_.store(false);
    }
    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->nackCache.Clear();
        packetDispatchState_->clientIp.clear();
        packetDispatchState_->videoSocket = videoSocket_;
        packetDispatchState_->videoUsesTcp = false;
    }
    clientFoveatedEncodingActive_.store(false);
    tenBitEncodingRequested_.store(false);
    tenBitEncodingActive_.store(false);
    packedAlphaActive_.store(false);
    clientSupportsControlReplies_.store(false);
    clientSupportsFoveatedEncoding_.store(false);
    clientSupportsFoveationEyeCenter_.store(false);
    clientSupportsStreamReconfigure_.store(false);
    clientSupportsMixedRealityPassthrough_.store(false);
    clientSupportsMixedRealityAlpha_.store(false);
    clientSupportsSpatialEntity_.store(false);
    lastVideoSentNs_.store(0);
    appSubmittedAlphaBlendFrame_.store(false);
    activeVideoCodec_.store(oxr::protocol::VideoCodec::H265);
    targetRefreshRateHz_.store(refreshRateHz_);
    SetActiveSessionConfig({});
    {
        std::lock_guard<std::mutex> abrLock(abrStateMutex_);
        abrStateName_ = "stable";
        abrProfileName_ = "bitrate_only";
    }
    requestKeyframeTotalForAbr_.store(0);
    videoSendDroppedFramesTotalForAbr_.store(0);
    encoderDroppedFramesTotalForAbr_.store(0);
    submittedFramesTotalForAbr_.store(0);
    videoUdpRetransmittedPacketsTotalForAbr_.store(0);
    {
        std::lock_guard<std::mutex> abrLock(abrMutex_);
        lastKeyframeRequestCountForAbr_ = 0;
        lastVideoSendDroppedFrameCountForAbr_ = 0;
        lastEncoderDroppedFrameCountForAbr_ = 0;
        lastUdpRetransmitsForAbr_ = 0;
        lastSubmittedFrameCountForAbr_ = 0;
        lastAbrReportTimeNs_ = 0;
    }
    UpdatePredictionHorizon();

    if (!running_.load())
    {
        return;
    }
    State expected = State::Connected;
    state_.compare_exchange_strong(expected, State::Broadcasting);
    ResetStreamLayoutIfBroadcasting();
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetWaitingForClient(true);
    if (wifiEnabled_ && running_.load())
    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        if (running_.load() && state_.load() == State::Broadcasting &&
            !broadcastThread_.joinable())
        {
            broadcastThread_ = std::thread(&StreamingServer::BroadcastThread, this);
        }
    }
}

bool StreamingServer::KeepStreamForRepeatedConnect(
    const oxr::protocol::ClientConnect& clientConnect, bool usbAdb, uint16_t clientPort,
    bool peerToPeer)
{
    // A pending live reconfigure changes what the client must decode; let the full connect
    // path rebuild instead.
    if (state_.load() != State::Connected || pendingStreamConfigSequence_.load() != 0)
    {
        return false;
    }
    {
        std::lock_guard<std::mutex> lock(encoderMutex_);
        if (encoder_ == nullptr || !encoder_->IsInitialized())
        {
            return false;
        }
    }

    bool newSourcePort = false;
    bool log = false;
    std::string clientName;
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        if (clientUsesUsbAdb_.load() != usbAdb ||
            clientUsesPeerToPeer_.load() != peerToPeer ||
            !oxrsys::IsSameClientConnect(connectedClientConnect_, clientConnect))
        {
            return false;
        }
        // The admission check already matched the address. A new source port is a restarted
        // client process: control replies go to its new socket.
        newSourcePort = clientPort_ != clientPort;
        clientPort_ = clientPort;
        log = !repeatedConnectLogged_;
        repeatedConnectLogged_ = true;
        clientName = clientName_;
    }

    // A restarted client brings a new clock (see HandleClientConnect). A resend from the same
    // socket keeps its tracking history.
    if (newSourcePort && trackingReceiver_)
    {
        trackingReceiver_->ResetHistory();
    }
    ResetClientLiveness();
    if (newSourcePort)
    {
        // A restarted client has a fresh decoder that missed any recent keyframe sent to the
        // previous process, so do not let the coalesce window suppress its initial IDR.
        ForceKeyframeAfterDrop();
    }
    else
    {
        bool force = false;
        {
            std::lock_guard<std::mutex> lock(keyframeMutex_);
            force = keyframeCoalescer_.OnRequest(SteadyClockNowNs());
        }
        if (force)
        {
            keyframeForcePending_.store(true);
        }
    }
    if (log)
    {
        spdlog::info("StreamingServer: '{}' repeated ClientConnect with unchanged parameters; "
                     "keeping the encoder and forcing a keyframe",
                     clientName);
    }
    return true;
}

void StreamingServer::HoldIdleSleepAssertion()
{
    std::lock_guard<std::mutex> lock(sleepAssertionMutex_);
    if (sleepAssertionId_ != 0)
    {
        return;
    }
    IOPMAssertionID assertionId = kIOPMNullAssertionID;
    // Display sleep too, not only system sleep: a sleeping display locks the Mac, which takes
    // focus from the streamed app and blanks Mac Virtual Display during a long session.
    const IOReturn result = IOPMAssertionCreateWithName(
        kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
        CFSTR("OXRSys streaming to headset"), &assertionId);
    if (result != kIOReturnSuccess)
    {
        spdlog::warn("StreamingServer: could not hold the idle sleep assertion (0x{:x}); "
                     "the Mac may sleep while streaming",
                     static_cast<uint32_t>(result));
        return;
    }
    sleepAssertionId_ = assertionId;
}

void StreamingServer::ReleaseIdleSleepAssertion()
{
    std::lock_guard<std::mutex> lock(sleepAssertionMutex_);
    if (sleepAssertionId_ == 0)
    {
        return;
    }
    IOPMAssertionRelease(sleepAssertionId_);
    sleepAssertionId_ = 0;
}

void StreamingServer::HandleClientDisconnect(const std::string& reason)
{
    std::lock_guard<std::mutex> disconnectLock(disconnectMutex_);
    if (!running_.load())
    {
        return;
    }

    State previousState = state_.load();
    if (previousState == State::Connected)
    {
        state_.compare_exchange_strong(previousState, State::Broadcasting);
    }
    clientSupportsControlReplies_.store(false);
    lastVideoSentNs_.store(0);
    bool hadClient = false;
    bool wasUsbClient = false;
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        const bool usbClient = clientUsesUsbAdb_.load();
        hadClient = usbClient || !clientIp_.empty() ||
                    !clientName_.empty() || clientPort_ != 0;
        wasUsbClient = usbClient;
        clientIp_.clear();
        clientName_.clear();
        clientPort_ = 0;
        connectedClientConnect_ = {};
        repeatedConnectLogged_ = false;
        clientUsesUsbAdb_.store(false);
        clientUsesPeerToPeer_.store(false);
    }
    if (previousState != State::Connected && !hadClient)
    {
        return;
    }
    if (trackingReceiver_ != nullptr)
    {
        trackingReceiver_->SetClientAddress(0);
        trackingReceiver_->Reset();
    }
    InvalidateCallbackAccess();

    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->nackCache.Clear();
        packetDispatchState_->clientIp.clear();
        packetDispatchState_->videoSocket = videoSocket_;
        packetDispatchState_->videoUsesTcp = false;
    }
    if (wasUsbClient)
    {
        std::lock_guard<std::mutex> lock(tcpSocketMutex_);
        CloseTcpSocket(tcpControlClientSocket_);
        CloseTcpSocket(tcpVideoClientSocket_);
        CloseTcpSocket(tcpTrackingClientSocket_);
        CloseTcpSocket(tcpSpatialClientSocket_);
    }

    {
        frameQueue_.Clear();
        ClearVideoSendQueue();
    }

    {
        std::lock_guard<std::mutex> lock(encoderMutex_);
        if (encoder_ != nullptr)
        {
            if (encoder_->Shutdown())
            {
                encoder_.reset();
            }
            else
            {
                // Retain ownership. The next reconnect or Stop() retries after
                // outstanding Metal/VideoToolbox callbacks release their frame
                // sources; allowing shared_ptr destruction on a callback thread
                // would be unsafe.
                spdlog::warn("StreamingServer: disconnected encoder drain deferred");
            }
        }
    }

    ResetKeyframeRequests();
    targetRefreshRateHz_.store(refreshRateHz_);
    clientFoveatedEncodingActive_.store(false);
    tenBitEncodingRequested_.store(false);
    tenBitEncodingActive_.store(false);
    packedAlphaActive_.store(false);
    clientSupportsFoveatedEncoding_.store(false);
    clientSupportsFoveationEyeCenter_.store(false);
    clientSupportsStreamReconfigure_.store(false);
    clientSupportsMixedRealityPassthrough_.store(false);
    clientSupportsMixedRealityAlpha_.store(false);
    clientSupportsSpatialEntity_.store(false);
    appSubmittedAlphaBlendFrame_.store(false);
    clientUsesUsbNetwork_.store(false);
    clientUsesAvpUsb_.store(false);
    activeVideoCodec_.store(oxr::protocol::VideoCodec::H265);
    SetActiveSessionConfig({});
    {
        std::lock_guard<std::mutex> abrLock(abrStateMutex_);
        abrStateName_ = "stable";
        abrProfileName_ = "bitrate_only";
    }
    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        ResetPendingStreamConfigLocked();
    }
    ResetStreamLayoutIfBroadcasting();
    clientDisplayedFrameAgeMs_.store(0.0f);
    clientReprojectedFramesDelta_.store(0);
    clientStaleFrameReusesDelta_.store(0);
    clientRenderPoseFallbacksDelta_.store(0);
    clientReprojectionMode_.store(oxr::protocol::ClientReprojectionMode::Off);
    requestKeyframeTotalForAbr_.store(0);
    videoSendDroppedFramesTotalForAbr_.store(0);
    encoderDroppedFramesTotalForAbr_.store(0);
    submittedFramesTotalForAbr_.store(0);
    videoUdpRetransmittedPacketsTotalForAbr_.store(0);
    {
        std::lock_guard<std::mutex> abrLock(abrMutex_);
        lastKeyframeRequestCountForAbr_ = 0;
        lastVideoSendDroppedFrameCountForAbr_ = 0;
        lastEncoderDroppedFrameCountForAbr_ = 0;
        lastUdpRetransmitsForAbr_ = 0;
        lastSubmittedFrameCountForAbr_ = 0;
        lastAbrReportTimeNs_ = 0;
    }
    UpdatePredictionHorizon();

    if (previousState == State::Connected)
    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        JoinWorkerThread(broadcastThread_, "broadcast");
    }

    if (previousState == State::Connected && wifiEnabled_ && running_.load())
    {
        std::lock_guard<std::mutex> broadcastLock(broadcastThreadMutex_);
        if (running_.load() && state_.load() == State::Broadcasting &&
            !broadcastThread_.joinable())
        {
            broadcastThread_ = std::thread(&StreamingServer::BroadcastThread, this);
        }
    }

    ReleaseIdleSleepAssertion();
    if (!running_.load())
    {
        return;
    }
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetLastDisconnectReason(reason);
    RuntimeStatus::SetLastRefusedClient("");
    RuntimeStatus::SetWaitingForClient(true);
    spdlog::info("StreamingServer: Client disconnected ({}), resuming broadcast", reason);
}

void StreamingServer::HandleLatencyReport(const oxr::protocol::LatencyReport& report)
{
    float smoothed = clientPipelineLatencyMs_.load();
    if (!oxrsys::streaming_latency::UpdateClientPipelineLatencyEwma(smoothed, report))
    {
        static std::atomic<int64_t> lastRejectLogNs{0};
        const int64_t nowNs = SteadyClockNowNs();
        int64_t previousLogNs = lastRejectLogNs.load(std::memory_order_relaxed);
        if (nowNs - previousLogNs >= 5'000'000'000LL &&
            lastRejectLogNs.compare_exchange_strong(
                previousLogNs, nowNs, std::memory_order_relaxed))
        {
            spdlog::warn("StreamingServer: rejecting LatencyReport with non-finite fields");
        }
        return;
    }

    clientReceiveToSubmitMs_.store(report.receiveToDecoderSubmitMs);
    clientDecodeLatencyMs_.store(report.decodeLatencyMs);
    clientCompositorLatencyMs_.store(report.compositorLatencyMs);
    clientDisplayedFrameAgeMs_.store(report.displayedFrameAgeMs);
    clientReprojectedFramesDelta_.store(report.reprojectedFrames);
    clientStaleFrameReusesDelta_.store(report.staleFrameReuses);
    clientRenderPoseFallbacksDelta_.store(report.renderPoseFallbacks);
    clientReprojectionMode_.store(report.reprojectionMode);

    clientPipelineLatencyMs_.store(smoothed);
    UpdatePredictionHorizon();

    // Adaptive bitrate: use sliding-window client health signals with fast downshift
    // and slow recovery to avoid oscillation.
    {
        uint32_t currentBitrate = currentBitrateMbps_.load();
        oxrsys::streaming_abr::Decision decision = {};
        {
            std::lock_guard<std::mutex> abrLock(abrMutex_);
            uint32_t keyframeRequests = requestKeyframeTotalForAbr_.load();
            uint32_t newKeyframeRequests = keyframeRequests - lastKeyframeRequestCountForAbr_;
            lastKeyframeRequestCountForAbr_ = keyframeRequests;
            uint32_t videoSendDroppedFrames = videoSendDroppedFramesTotalForAbr_.load();
            uint32_t newVideoSendDrops =
                videoSendDroppedFrames - lastVideoSendDroppedFrameCountForAbr_;
            lastVideoSendDroppedFrameCountForAbr_ = videoSendDroppedFrames;
            uint32_t encoderDroppedFrames = encoderDroppedFramesTotalForAbr_.load();
            uint32_t newEncoderDrops =
                encoderDroppedFrames - lastEncoderDroppedFrameCountForAbr_;
            lastEncoderDroppedFrameCountForAbr_ = encoderDroppedFrames;
            const uint64_t udpRetransmits = videoUdpRetransmittedPacketsTotalForAbr_.load();
            const uint32_t newUdpRetransmits = static_cast<uint32_t>(
                udpRetransmits >= lastUdpRetransmitsForAbr_ ? udpRetransmits - lastUdpRetransmitsForAbr_ : 0);
            lastUdpRetransmitsForAbr_ = udpRetransmits;

            const int64_t reportNowNs = SteadyClockNowNs();
            float reportIntervalSeconds = 1.0f;
            if (lastAbrReportTimeNs_ > 0 && reportNowNs > lastAbrReportTimeNs_)
            {
                reportIntervalSeconds = std::clamp(
                    static_cast<float>(reportNowNs - lastAbrReportTimeNs_) / 1.0e9f,
                    0.25f, 5.0f);
            }
            lastAbrReportTimeNs_ = reportNowNs;
            const uint64_t submittedFrames = submittedFramesTotalForAbr_.load();
            const uint64_t newSubmittedFrames =
                submittedFrames >= lastSubmittedFrameCountForAbr_ ? submittedFrames - lastSubmittedFrameCountForAbr_ : 0;
            lastSubmittedFrameCountForAbr_ = submittedFrames;
            const float appSubmittedFps =
                newSubmittedFrames > 0 ? static_cast<float>(newSubmittedFrames) / reportIntervalSeconds : 0.0f;

            oxrsys::streaming_abr::Sample sample = {};
            sample.totalClientLatencyMs = smoothed;
            sample.displayedFrameAgeMs = report.displayedFrameAgeMs;
            sample.keyframeRequestsDelta = newKeyframeRequests;
            sample.videoSendDroppedFramesDelta = newVideoSendDrops;
            sample.encoderDroppedFramesDelta = newEncoderDrops;
            sample.reprojectedFramesDelta = report.reprojectedFrames;
            sample.staleFrameReusesDelta = report.staleFrameReuses;
            sample.renderPoseFallbacksDelta = report.renderPoseFallbacks;
            sample.udpRetransmitsDelta = newUdpRetransmits;
            sample.appSubmittedFps = appSubmittedFps;
            sample.targetRefreshRateHz = targetRefreshRateHz_.load();
            sample.reportIntervalSeconds = reportIntervalSeconds;
            sample.isUsbTransport =
                clientUsesUsbAdb_.load() || clientUsesUsbNetwork_.load() || clientUsesAvpUsb_.load();

            decision = abrController_.Update(sample);
        }
        {
            std::lock_guard<std::mutex> abrLock(abrStateMutex_);
            abrStateName_ = oxrsys::streaming_abr::ToString(decision.state);
            abrProfileName_ = decision.profile;
        }

        if (decision.bitrateChanged && decision.targetBitrateMbps != currentBitrate)
        {
            currentBitrateMbps_.store(decision.targetBitrateMbps);
            std::lock_guard<std::mutex> lock(encoderMutex_);
            if (encoder_ != nullptr)
            {
                encoder_->SetBitrate(decision.targetBitrateMbps);
            }
        }
        MaybeRequestStreamReconfigure(decision.targetResolutionScale);
    }

    static auto lastLogTime = Clock::now();
    auto now = Clock::now();
    if (now - lastLogTime >= std::chrono::seconds(1))
    {
        spdlog::info("StreamingServer: client latency receive->submit={:.2f}ms decode={:.2f}ms compositor={:.2f}ms total={:.2f}ms displayedAge={:.2f}ms reproj={} stale={} poseFallbacks={} horizon={:.2f}ms bitrate={}Mbps",
                      report.receiveToDecoderSubmitMs,
                      report.decodeLatencyMs,
                      report.compositorLatencyMs,
                      report.totalClientLatencyMs,
                      report.displayedFrameAgeMs,
                      report.reprojectedFrames,
                      report.staleFrameReuses,
                      report.renderPoseFallbacks,
                      trackingReceiver_ ? trackingReceiver_->GetPredictionHorizonMs() : 0.0f,
                      currentBitrateMbps_.load());
        lastLogTime = now;
    }
}

void StreamingServer::HandleKeyframeRequest(const oxr::protocol::RequestKeyframe& request)
{
    requestKeyframeCount_.fetch_add(1);
    requestKeyframeTotalForAbr_.fetch_add(1);

    bool force = false;
    {
        std::lock_guard<std::mutex> lock(keyframeMutex_);
        force = keyframeCoalescer_.OnRequest(SteadyClockNowNs());
    }
    if (!force)
    {
        spdlog::debug("StreamingServer: Keyframe request coalesced (reasons=0x{:x}, detail={})",
                      request.reasonFlags, request.detail);
        return;
    }
    keyframeForcePending_.store(true);

    spdlog::info("StreamingServer: Keyframe requested (reasons=0x{:x}, detail={})",
                  request.reasonFlags, request.detail);
}

void StreamingServer::ResetKeyframeRequests()
{
    keyframeForcePending_.store(false);
    std::lock_guard<std::mutex> lock(keyframeMutex_);
    keyframeCoalescer_.Reset();
}

bool StreamingServer::SendControlPayload(const void* payload, size_t payloadSize)
{
    if (payload == nullptr || payloadSize == 0)
    {
        return false;
    }

    if (clientUsesUsbAdb_.load())
    {
        // Haptics come from the application thread while TcpControlThread and VideoSendThread
        // send stream config updates: one lock across the record keeps it whole and keeps the
        // descriptor open until it is written.
        std::lock_guard<std::mutex> lock(tcpSocketMutex_);
        return oxrsys::runtime_socket::IsValid(tcpControlClientSocket_) &&
               SendTcpRecord(tcpControlClientSocket_, oxr::protocol::TcpRecordType::Control,
                             payload, payloadSize);
    }

    std::string clientIp;
    uint16_t clientPort = 0;
    {
        std::lock_guard<std::mutex> lock(clientMutex_);
        clientIp = clientIp_;
        clientPort = clientPort_;
    }
    if (clientIp.empty() || clientPort == 0 ||
        !oxrsys::runtime_socket::IsValid(controlSocket_))
    {
        return false;
    }

    sockaddr_in destAddr = {};
    destAddr.sin_family = AF_INET;
    destAddr.sin_port = htons(clientPort);
    inet_pton(AF_INET, clientIp.c_str(), &destAddr.sin_addr);
    const int sent = oxrsys::runtime_socket::SendTo(
        controlSocket_, payload, payloadSize, kBestEffortSendFlags,
        reinterpret_cast<sockaddr*>(&destAddr), sizeof(destAddr));
    return sent == static_cast<int>(payloadSize);
}

void StreamingServer::ResetPendingStreamConfigLocked()
{
    pendingStreamConfigUpdate_ = {};
    pendingStreamLayout_ = {};
    pendingStreamConfigSequence_.store(0);
    streamConfigPending_.Reset();
}

void StreamingServer::TickPendingStreamConfigTimeout(int64_t nowNs)
{
    oxr::protocol::StreamConfigUpdate retryUpdate = {};
    bool retryPendingUpdate = false;
    bool disconnectAfterTimeout = false;
    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        const oxrsys::streaming_reconfigure::TickAction action =
            streamConfigPending_.Tick(nowNs, kStreamConfigAckTimeoutNs, kStreamConfigMaxRetries);
        if (action == oxrsys::streaming_reconfigure::TickAction::Retry)
        {
            retryUpdate = pendingStreamConfigUpdate_;
            retryPendingUpdate = true;
        }
        else if (action == oxrsys::streaming_reconfigure::TickAction::Timeout)
        {
            spdlog::warn("StreamingServer: stream config seq={} timed out after {} retries; disconnecting client to recover decoder/encoder sync",
                         pendingStreamConfigUpdate_.sequence,
                         kStreamConfigMaxRetries);
            ResetPendingStreamConfigLocked();
            disconnectAfterTimeout = true;
        }
        if (pendingStreamConfigSequence_.load() != 0 && !retryPendingUpdate)
        {
            return;
        }
    }

    if (disconnectAfterTimeout)
    {
        HandleClientDisconnect("Stream reconfiguration timed out");
        return;
    }

    if (retryPendingUpdate)
    {
        if (!SendControlPayload(&retryUpdate, sizeof(retryUpdate)))
        {
            {
                std::lock_guard<std::mutex> lock(streamConfigMutex_);
                ResetPendingStreamConfigLocked();
            }
            spdlog::warn("StreamingServer: failed to retry stream config update seq={}",
                         retryUpdate.sequence);
            HandleClientDisconnect("Stream reconfiguration could not be sent");
        }
        else
        {
            spdlog::info("StreamingServer: retried stream config update seq={} encoded={}x{}",
                         retryUpdate.sequence,
                         retryUpdate.encodedWidth,
                         retryUpdate.encodedHeight);
        }
    }
}

void StreamingServer::MaybeRequestStreamReconfigure(float targetResolutionScale)
{
    const ActiveSessionConfig sessionConfig = GetActiveSessionConfig();
    const bool reliableControlTransport = clientUsesUsbAdb_.load();
    if (sessionConfig.abrMode != oxrsys::streaming_abr::Mode::Full ||
        !oxrsys::streaming_reconfigure::AllowsLiveReconfigure(
            reliableControlTransport, clientSupportsStreamReconfigure_.load()) ||
        state_.load() != State::Connected)
    {
        return;
    }

    const int64_t nowNs = SteadyClockNowNs();
    TickPendingStreamConfigTimeout(nowNs);
    if (pendingStreamConfigSequence_.load() != 0)
    {
        return;
    }

    const StreamLayoutState currentLayout = GetStreamLayoutState();
    const float minScale = std::clamp(
        sessionConfig.dynamicResolutionMinScale, 0.25f, sessionConfig.resolutionScale);
    const float clampedScale = std::clamp(targetResolutionScale, minScale, sessionConfig.resolutionScale);
    if (std::fabs(clampedScale - currentLayout.activeResolutionScale) < 0.025f)
    {
        return;
    }

    const StreamLayout layout = oxrsys::streaming_layout::CalculateStreamLayout(
        renderWidth_, renderHeight_, clampedScale,
        sessionConfig.foveatedEncodingPreset, foveatedEncodingSupported_);
    if (!oxrsys::streaming_layout::AllowAbrStreamReconfigure(
            currentLayout, layout, sessionConfig.baselineEncodedPixels))
    {
        return;
    }
    if (layout.encodedWidth == currentLayout.encodedWidth &&
        layout.encodedHeight == currentLayout.encodedHeight)
    {
        std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
        streamLayout_.activeResolutionScale = layout.resolutionScale;
        return;
    }

    oxr::protocol::StreamConfigUpdate update = {};
    update.sequence = currentLayout.streamConfigSequence + 1;
    update.renderWidth = renderWidth_ * 2;
    update.renderHeight = renderHeight_;
    update.encodedWidth = layout.encodedWidth;
    update.encodedHeight = layout.encodedHeight;
    update.targetBitrateMbps = currentBitrateMbps_.load();
    update.refreshRateHz = targetRefreshRateHz_.load();
    update.flags = oxr::protocol::STREAM_CONFIG_FLAG_RECONFIGURE_DECODER |
                   oxr::protocol::STREAM_CONFIG_FLAG_FORCE_KEYFRAME;
    if (layout.foveatedEncodingActive && clientSupportsFoveatedEncoding_.load())
    {
        update.flags |= oxr::protocol::STREAM_CONFIG_FLAG_FOVEATED_ENCODING;
        update.foveatedEncodingPreset = layout.foveationPreset;
    }
    if (sessionConfig.clientUpscaling)
    {
        update.flags |= oxr::protocol::STREAM_CONFIG_FLAG_CLIENT_UPSCALING;
        update.clientUpscalingMode = oxr::protocol::ClientUpscalingMode::SnapdragonGsr;
    }
    update.foveationCenterSizeX = layout.foveationLayout.parameters.centerSizeX;
    update.foveationCenterSizeY = layout.foveationLayout.parameters.centerSizeY;
    update.foveationCenterShiftX = layout.foveationLayout.parameters.centerShiftX;
    update.foveationCenterShiftY = layout.foveationLayout.parameters.centerShiftY;
    update.foveationEdgeRatioX = layout.foveationLayout.parameters.edgeRatioX;
    update.foveationEdgeRatioY = layout.foveationLayout.parameters.edgeRatioY;

    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        pendingStreamConfigUpdate_ = update;
        pendingStreamLayout_ = layout;
        pendingStreamConfigSequence_.store(update.sequence);
        streamConfigPending_.Begin(update.sequence, nowNs);
    }

    if (!SendControlPayload(&update, sizeof(update)))
    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        ResetPendingStreamConfigLocked();
        spdlog::warn("StreamingServer: failed to send stream config update seq={} scale={:.2f}",
                     update.sequence, layout.resolutionScale);
        return;
    }

    spdlog::info("StreamingServer: requested stream config update seq={} scale={:.2f} encoded={}x{}",
                 update.sequence, layout.resolutionScale,
                 update.encodedWidth, update.encodedHeight);
}

void StreamingServer::ApplyPendingStreamConfigLocked(
    const oxr::protocol::StreamConfigUpdate& update,
    const StreamLayout& pendingLayout)
{
    if (!oxrsys::streaming_layout::PendingLayoutMatchesUpdate(pendingLayout, update))
    {
        {
            std::lock_guard<std::mutex> lock(streamConfigMutex_);
            ResetPendingStreamConfigLocked();
        }
        spdlog::warn("StreamingServer: pending stream config seq={} layout mismatch ({}x{} vs {}x{}); reconnecting client",
                     update.sequence,
                     pendingLayout.encodedWidth, pendingLayout.encodedHeight,
                     update.encodedWidth, update.encodedHeight);
        HandleClientDisconnect("Stream configuration changed; reconnecting");
        return;
    }

    auto newEncoder = std::make_shared<VideoEncoder>();
    const bool useFoveatedEncoding =
        pendingLayout.foveatedEncodingActive && clientSupportsFoveatedEncoding_.load();
    VideoEncoder::FoveationSettings foveationSettings =
        BuildEncoderFoveationSettings(useFoveatedEncoding, pendingLayout.foveationLayout);
    foveationSettings.eyeCentered = clientSupportsFoveationEyeCenter_.load();
    newEncoder->SetFoveationSettings(foveationSettings);
    newEncoder->SetTenBitEncoding(tenBitEncodingRequested_.load());
    newEncoder->SetPackedAlpha(packedAlphaActive_.load());

    const uint32_t bitrateMbps = currentBitrateMbps_.load();
    const uint32_t refreshHz = std::max(targetRefreshRateHz_.load(), 1u);
    const oxr::protocol::VideoCodec codec = activeVideoCodec_.load();
    if (!newEncoder->Initialize(pendingLayout.encodedWidth, pendingLayout.encodedHeight,
                                refreshHz, bitrateMbps, graphicsContext_, codec))
    {
        {
            std::lock_guard<std::mutex> lock(streamConfigMutex_);
            ResetPendingStreamConfigLocked();
        }
        spdlog::error("StreamingServer: failed to initialize encoder for stream config seq={} encoded={}x{}",
                      update.sequence, pendingLayout.encodedWidth, pendingLayout.encodedHeight);
        return;
    }

    frameQueue_.Clear();
    ClearVideoSendQueue();
    newEncoder->ForceKeyframe();

    bool previousEncoderDrained = true;
    const bool activeTenBit = newEncoder->IsTenBitActive();
    {
        std::lock_guard<std::mutex> lock(encoderMutex_);
        // Do not let the last old-generation shared_ptr disappear from a VT
        // callback. First revoke server access, then perform the bounded drain
        // while encoder_ retains ownership. Only a fully drained generation can
        // be replaced; on timeout HandleClientDisconnect keeps it for retry.
        InvalidateCallbackAccess();
        if (encoder_ != nullptr && !encoder_->Shutdown())
        {
            previousEncoderDrained = false;
        }
        else
        {
            encoder_.reset();
            RenewCallbackAccess();
            encoder_ = std::move(newEncoder);
        }
    }
    if (!previousEncoderDrained)
    {
        {
            std::lock_guard<std::mutex> lock(streamConfigMutex_);
            ResetPendingStreamConfigLocked();
        }
        spdlog::warn(
            "StreamingServer: stream config seq={} deferred because the previous encoder is still draining",
            update.sequence);
        HandleClientDisconnect("Encoder reconfiguration did not finish; reconnecting");
        return;
    }

    {
        std::lock_guard<std::mutex> layoutLock(streamLayoutMutex_);
        streamLayout_ = oxrsys::streaming_layout::MakeStreamLayoutState(
            pendingLayout, update.sequence);
    }
    clientFoveatedEncodingActive_.store(useFoveatedEncoding);
    tenBitEncodingActive_.store(activeTenBit);
    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        ResetPendingStreamConfigLocked();
    }

    spdlog::info("StreamingServer: applied stream config seq={} scale={:.2f} encoded={}x{} bitrate={}Mbps",
                 update.sequence, pendingLayout.resolutionScale,
                 pendingLayout.encodedWidth, pendingLayout.encodedHeight, bitrateMbps);
}

void StreamingServer::HandleStreamConfigAck(const oxr::protocol::StreamConfigAck& ack)
{
    oxr::protocol::StreamConfigUpdate update = {};
    StreamLayout pendingLayout = {};
    bool accepted = false;
    {
        std::lock_guard<std::mutex> lock(streamConfigMutex_);
        const uint32_t pendingSequence = pendingStreamConfigSequence_.load();
        if (pendingSequence == 0 || ack.sequence != pendingSequence)
        {
            return;
        }
        update = pendingStreamConfigUpdate_;
        pendingLayout = pendingStreamLayout_;
        accepted = ack.status == oxr::protocol::STREAM_CONFIG_ACK_OK &&
                   ack.encodedWidth == update.encodedWidth &&
                   ack.encodedHeight == update.encodedHeight &&
                   streamConfigPending_.AcceptAck(ack.sequence, true);
        if (!accepted)
        {
            streamConfigPending_.AcceptAck(ack.sequence, false);
            ResetPendingStreamConfigLocked();
        }
    }

    if (!accepted)
    {
        spdlog::warn("StreamingServer: stream config seq={} rejected by client status={} ack={}x{} expected={}x{}",
                     ack.sequence,
                     static_cast<uint32_t>(ack.status),
                     ack.encodedWidth,
                     ack.encodedHeight,
                     update.encodedWidth,
                     update.encodedHeight);
        return;
    }

    ApplyPendingStreamConfigLocked(update, pendingLayout);
}

void StreamingServer::HandleControlPayload(const uint8_t* data, size_t size)
{
    if (data == nullptr || size < 1)
    {
        return;
    }

    uint8_t type = data[0];
    if (type == static_cast<uint8_t>(oxr::protocol::ControlType::LatencyReport) &&
        size >= oxr::protocol::LATENCY_REPORT_BASE_SIZE)
    {
        oxr::protocol::LatencyReport report = {};
        std::memcpy(&report, data, std::min(size, sizeof(report)));
        HandleLatencyReport(report);
    }
    else if (type == static_cast<uint8_t>(oxr::protocol::ControlType::RequestKeyframe) &&
             size >= sizeof(oxr::protocol::RequestKeyframe))
    {
        oxr::protocol::RequestKeyframe request = {};
        std::memcpy(&request, data, sizeof(request));
        HandleKeyframeRequest(request);
    }
    else if (type == static_cast<uint8_t>(oxr::protocol::ControlType::NackRequest) &&
             size >= sizeof(oxr::protocol::NackRequest))
    {
        if (!clientUsesUsbAdb_.load())
        {
            oxr::protocol::NackRequest request = {};
            std::memcpy(&request, data, sizeof(request));
            HandleNackRequest(request);
        }
    }
    else if (type == static_cast<uint8_t>(oxr::protocol::ControlType::StreamConfigAck) &&
             size >= sizeof(oxr::protocol::StreamConfigAck))
    {
        oxr::protocol::StreamConfigAck ack = {};
        std::memcpy(&ack, data, sizeof(ack));
        HandleStreamConfigAck(ack);
    }
}

void StreamingServer::UpdatePredictionHorizon()
{
    if (trackingReceiver_ == nullptr)
    {
        return;
    }

    const float horizonMs = oxrsys::streaming_latency::ComputePredictionHorizonMs(
        serverPipelineLatencyMs_.load(), clientPipelineLatencyMs_.load());
    trackingReceiver_->SetPredictionHorizonMs(horizonMs);
}

void StreamingServer::ResetClientLiveness()
{
    clientLiveness_.Reset(trackingReceiver_ ? trackingReceiver_->GetPacketCount() : 0,
                          SteadyClockNowNs());
}

void StreamingServer::CheckClientLiveness(int64_t nowNs)
{
    if (state_.load() != State::Connected)
    {
        return;
    }
    const uint64_t count = trackingReceiver_ ? trackingReceiver_->GetPacketCount() : 0;
    int64_t silentNs = 0;
    if (clientLiveness_.Check(count, nowNs, kClientLivenessTimeoutNs, silentNs))
    {
        spdlog::warn("StreamingServer: no client tracking for {} ms; treating client as "
                     "disconnected and resuming broadcast",
                     silentNs / 1'000'000);
        HandleClientDisconnect("Headset stopped responding (3 s without tracking)");
    }
}

void StreamingServer::SendStreamIdleIfDue(int64_t nowNs)
{
    if (state_.load() != State::Connected || !clientSupportsControlReplies_.load() ||
        !oxrsys::ShouldSendStreamIdle(lastVideoSentNs_.load(), lastStreamIdleSentNs_, nowNs))
    {
        return;
    }
    lastStreamIdleSentNs_ = nowNs;
    const oxr::protocol::StreamIdle idle;
    SendControlPayload(&idle, sizeof(idle));
}

void StreamingServer::SendConnectResult(const oxr::protocol::ClientConnect& clientConnect,
                                        oxr::protocol::ConnectResultCode result,
                                        const std::string& ownerName,
                                        const sockaddr_in* wifiAddr)
{
    if (!oxrsys::SupportsControlReplies(clientConnect))
    {
        return;
    }
    const oxr::protocol::ConnectResult message = oxrsys::BuildConnectResult(result, ownerName);
    if (wifiAddr == nullptr)
    {
        // A refused USB client is the newest control connection, so this reaches it and not a
        // Wi-Fi session owner.
        std::lock_guard<std::mutex> lock(tcpSocketMutex_);
        if (oxrsys::runtime_socket::IsValid(tcpControlClientSocket_))
        {
            SendTcpRecord(tcpControlClientSocket_, oxr::protocol::TcpRecordType::Control,
                          &message, sizeof(message));
        }
        return;
    }
    oxrsys::runtime_socket::SendTo(controlSocket_, &message, sizeof(message), kBestEffortSendFlags,
                                   reinterpret_cast<const sockaddr*>(wifiAddr), sizeof(*wifiAddr));
}

void StreamingServer::SendFrame(FrameSource frameSource,
                                const float* renderHeadOrientation,
                                const float* renderHeadPosition)
{
    if (!frameSource.IsStereoValid() || state_.load() != State::Connected)
    {
        return;
    }

    {
        std::lock_guard<std::mutex> encoderLock(encoderMutex_);
        if (encoder_ == nullptr || !encoder_->IsInitialized())
        {
            return;
        }
    }

    StreamingFrame frame = {};
    frame.source = std::move(frameSource);
    frame.frameIndex = frameIndex_.fetch_add(1, std::memory_order_relaxed);
    frame.timestampNs = SteadyClockNowNs();
    frame.alphaBlend = frame.source.alphaBlend;
    frame.valid = true;
    submittedFramesTotalForAbr_.fetch_add(1, std::memory_order_relaxed);
    pendingFrameDepthMax_.store(std::max(pendingFrameDepthMax_.load(), 1u));

    // Tag the frame with the exact head pose it was rendered for. The application's render pose
    // (from xrLocateViews) is preferred so the client reprojects against the pose the pixels were
    // drawn with; re-predicting here would echo a pose taken later than the one rendered, leaving a
    // per-frame rotation mismatch that the client cannot correct (head-rotation jitter). Fall back
    // to the latest predicted pose only when the render pose is unavailable.
    if (renderHeadOrientation != nullptr && renderHeadPosition != nullptr)
    {
        memcpy(frame.headPosition, renderHeadPosition, sizeof(float) * 3);
        memcpy(frame.headOrientation, renderHeadOrientation, sizeof(float) * 4);
        frame.hasPose = true;
    }
    else if (trackingReceiver_ != nullptr)
    {
        oxr::protocol::TrackingPacket pose = {};
        if (trackingReceiver_->GetPredictedPose(pose))
        {
            memcpy(frame.headPosition, pose.headPosition, sizeof(float) * 3);
            memcpy(frame.headOrientation, pose.headOrientation, sizeof(float) * 4);
            frame.hasPose = true;
        }
    }

    if (frameQueue_.PushLatest(std::move(frame)))
    {
        replacedFrameCount_.fetch_add(1);
    }
}

void StreamingServer::ReleaseStreamingFrame(StreamingFrame& frame)
{
    if (!frame.valid)
    {
        return;
    }

    frame = {};
}

void StreamingServer::QueueEncodedVideoFrame(EncodedVideoFrame frame)
{
    if (frame.nals.empty())
    {
        return;
    }

    bool referenceChainBroken = false;
    {
        std::lock_guard<std::mutex> lock(videoSendMutex_);
        while (videoSendQueue_.size() >= MaxVideoSendQueueFrames)
        {
            auto droppable = std::find_if(
                videoSendQueue_.begin(),
                videoSendQueue_.end(),
                [](const EncodedVideoFrame& queuedFrame) { return !HasKeyframeNal(queuedFrame); });
            if (droppable != videoSendQueue_.end())
            {
                const bool laterKeyframeQueued =
                    HasKeyframeNal(frame) ||
                    std::any_of(std::next(droppable), videoSendQueue_.end(), HasKeyframeNal);
                referenceChainBroken = referenceChainBroken || !laterKeyframeQueued;
                videoSendQueue_.erase(droppable);
            }
            else
            {
                videoSendQueue_.pop_front();
            }
            videoSendDroppedFrames_.fetch_add(1);
            videoSendDroppedFramesTotalForAbr_.fetch_add(1);
        }
        videoSendQueue_.push_back(std::move(frame));
        videoSendNewerFrameQueued_.store(true);
        videoSendQueueDepthMax_.store(std::max(
            videoSendQueueDepthMax_.load(),
            static_cast<uint32_t>(videoSendQueue_.size())));
    }
    videoSendCv_.notify_one();
    if (referenceChainBroken)
    {
        ForceKeyframeAfterDrop();
    }
}

bool StreamingServer::HasKeyframeNal(const EncodedVideoFrame& frame)
{
    return std::any_of(frame.nals.begin(), frame.nals.end(),
                       [](const EncodedNalUnit& nal) { return nal.isKeyframe; });
}

void StreamingServer::ForceKeyframeAfterDrop()
{
    keyframeForcePending_.store(true);
    std::lock_guard<std::mutex> lock(keyframeMutex_);
    keyframeCoalescer_.OnForced(SteadyClockNowNs());
}

void StreamingServer::ClearVideoSendQueue()
{
    std::lock_guard<std::mutex> lock(videoSendMutex_);
    videoSendQueue_.clear();
    videoSendNewerFrameQueued_.store(false);
}

void StreamingServer::VideoSendThread()
{
    oxrsys::runtime_platform::SetCurrentThreadTimeSensitive();
    while (running_.load())
    {
        TickPendingStreamConfigTimeout(SteadyClockNowNs());

        EncodedVideoFrame frame = {};
        bool dropStaleFrame = false;
        bool hasKeyframeNal = false;
        bool newerKeyframeQueued = false;
        {
            std::unique_lock<std::mutex> lock(videoSendMutex_);
            videoSendCv_.wait(lock, [this] {
                return !running_.load() || !videoSendQueue_.empty();
            });
            if (!running_.load() && videoSendQueue_.empty())
            {
                break;
            }
            if (videoSendQueue_.empty())
            {
                continue;
            }

            frame = std::move(videoSendQueue_.front());
            videoSendQueue_.pop_front();

            const bool newerFrameQueued = !videoSendQueue_.empty();
            videoSendNewerFrameQueued_.store(newerFrameQueued);
            hasKeyframeNal = HasKeyframeNal(frame);
            dropStaleFrame = newerFrameQueued && !hasKeyframeNal;
            newerKeyframeQueued = dropStaleFrame &&
                std::any_of(videoSendQueue_.begin(), videoSendQueue_.end(), HasKeyframeNal);
        }

        if (dropStaleFrame)
        {
            videoSendDroppedFrames_.fetch_add(1);
            videoSendDroppedFramesTotalForAbr_.fetch_add(1);
            if (!newerKeyframeQueued)
            {
                ForceKeyframeAfterDrop();
            }
            continue;
        }

        SendEncodedVideoFrame(frame);
        if (hasKeyframeNal)
        {
            std::lock_guard<std::mutex> lock(keyframeMutex_);
            keyframeCoalescer_.OnKeyframeSent(SteadyClockNowNs());
        }
    }

    ClearVideoSendQueue();
    spdlog::info("StreamingServer: video send thread ended");
}

void StreamingServer::SendEncodedVideoFrame(const EncodedVideoFrame& frame)
{
    if (frame.hasPose)
    {
        SendRenderPosePacket(frame);
    }

    // Packet pacing: the frame's datagrams (data + FEC parity, over all its NALs)
    // spread evenly over send_pacing_ms. Config is re-read about once a second so
    // a toml reload takes effect without a restart.
    if (videoPacingConfigAge_++ % 90 == 0)
    {
        const ConfigValues config = Config::Get().GetValues();
        videoPacingConfig_.windowMs = config.sendPacingMs;
        videoPacingConfig_.keyframeWindowMs = config.sendPacingKeyframeMs;
        videoPacingWindowMsForLog_.store(config.sendPacingMs);
        videoPacingKeyframeWindowMsForLog_.store(config.sendPacingKeyframeMs);
    }
    bool frameHasKeyframe = false;
    uint32_t frameDatagrams = 0;
    for (const EncodedNalUnit& nal : frame.nals)
    {
        if (nal.tcpPayload.size() <= sizeof(oxr::protocol::TcpVideoNalHeader))
        {
            continue;
        }
        const auto* nalHeader =
            reinterpret_cast<const oxr::protocol::TcpVideoNalHeader*>(nal.tcpPayload.data());
        const size_t nalSize = std::min<size_t>(
            nalHeader->payloadSize,
            nal.tcpPayload.size() - sizeof(oxr::protocol::TcpVideoNalHeader));
        frameDatagrams += oxrsys::streaming::DatagramsForNal(
            nalSize, oxr::protocol::MAX_PACKET_PAYLOAD, oxr::protocol::FEC_GROUP_SIZE);
        frameHasKeyframe = frameHasKeyframe || nal.isKeyframe;
    }
    oxrsys::streaming::PacketPacer pacer(
        oxrsys::streaming::PacingNowNs(),
        oxrsys::streaming::PacingWindowNs(
            videoPacingConfig_, frameHasKeyframe, targetRefreshRateHz_.load()),
        frameDatagrams);

    for (const EncodedNalUnit& nal : frame.nals)
    {
        if (nal.tcpPayload.size() <= sizeof(oxr::protocol::TcpVideoNalHeader))
        {
            continue;
        }

        const auto* nalHeader =
            reinterpret_cast<const oxr::protocol::TcpVideoNalHeader*>(nal.tcpPayload.data());
        const uint8_t* nalData =
            nal.tcpPayload.data() + sizeof(oxr::protocol::TcpVideoNalHeader);
        const size_t nalSize = std::min<size_t>(
            nalHeader->payloadSize,
            nal.tcpPayload.size() - sizeof(oxr::protocol::TcpVideoNalHeader));
        SendNalUnit(packetDispatchState_, frame.frameIndex, nalData, nalSize,
                    nal.isKeyframe, frame.alphaBlend, frame.packedAlpha, frame.timestampNs, frame.codec, &pacer);
    }

    if (pacer.Flushed())
    {
        videoPacedFlushes_.fetch_add(1);
    }
    const uint32_t latenessUs = static_cast<uint32_t>(pacer.MaxLatenessNs() / 1000);
    if (latenessUs > videoPacingMaxLatenessUs_.load())
    {
        videoPacingMaxLatenessUs_.store(latenessUs);
    }
    lastVideoSentNs_.store(SteadyClockNowNs());
}

void StreamingServer::SendPacedVideoDatagram(SocketHandle socket, const uint8_t* data, size_t size,
                                             const sockaddr_in& destAddr,
                                             oxrsys::streaming::PacketPacer* pacer)
{
    if (pacer)
    {
        // Also flush when the server is stopping, so the pacer never keeps spinning on a frame
        // while Stop waits to join this thread.
        pacer->WaitForNextPacket(
            [this] { return videoSendNewerFrameQueued_.load() || !running_.load(); });
    }
    if (oxrsys::runtime_socket::SendTo(socket,
                                       data,
                                       size,
                                       kBestEffortSendFlags,
                                       (const sockaddr*)&destAddr,
                                       sizeof(destAddr)) < 0)
    {
        videoUdpSendFailures_.fetch_add(1);
    }
}

void StreamingServer::SendRenderPosePacket(const EncodedVideoFrame& frame)
{
    std::string clientIp;
    SocketHandle videoSocket = oxrsys::runtime_socket::InvalidSocket;
    bool videoUsesTcp = false;
    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        if (!packetDispatchState_->acceptingPackets)
        {
            return;
        }
        clientIp = packetDispatchState_->clientIp;
        videoSocket = packetDispatchState_->videoSocket;
        videoUsesTcp = packetDispatchState_->videoUsesTcp;
    }

    if (!oxrsys::runtime_socket::IsValid(videoSocket) || (!videoUsesTcp && clientIp.empty()))
    {
        return;
    }

    if (videoUsesTcp)
    {
        oxr::protocol::TcpRenderPose pose = {};
        pose.frameIndex = frame.frameIndex;
        pose.presentationTimeNs = frame.timestampNs;
        memcpy(pose.position, frame.headPosition, sizeof(float) * 3);
        memcpy(pose.orientation, frame.headOrientation, sizeof(float) * 4);

        std::lock_guard<std::mutex> sendLock(packetDispatchState_->sendMutex);
        if (!SendTcpRecord(videoSocket, oxr::protocol::TcpRecordType::RenderPose,
                           &pose, sizeof(pose)))
        {
            videoTcpSendFailures_.fetch_add(1);
            MarkTcpVideoSendFailed(packetDispatchState_, videoSocket);
        }
        return;
    }

    float posePayload[7];
    memcpy(posePayload, frame.headPosition, sizeof(float) * 3);
    memcpy(posePayload + 3, frame.headOrientation, sizeof(float) * 4);

    oxr::protocol::VideoPacketHeader poseHeader = {};
    poseHeader.frameIndex = frame.frameIndex;
    poseHeader.packetIndex = 0;
    poseHeader.totalPackets = 0;
    poseHeader.payloadSize = sizeof(posePayload);
    poseHeader.flags = oxr::protocol::VIDEO_FLAG_RENDER_POSE;
    poseHeader.codec = static_cast<uint8_t>(frame.codec);
    poseHeader.presentationTimeNs = frame.timestampNs;

    uint8_t buf[sizeof(poseHeader) + sizeof(posePayload)];
    memcpy(buf, &poseHeader, sizeof(poseHeader));
    memcpy(buf + sizeof(poseHeader), posePayload, sizeof(posePayload));

    sockaddr_in destAddr = {};
    destAddr.sin_family = AF_INET;
    destAddr.sin_port = htons(oxr::protocol::VIDEO_PORT);
    inet_pton(AF_INET, clientIp.c_str(), &destAddr.sin_addr);
    oxrsys::runtime_socket::SendTo(videoSocket,
                                   buf,
                                   sizeof(buf),
                                   kBestEffortSendFlags,
                                   (sockaddr*)&destAddr,
                                   sizeof(destAddr));
}

void StreamingServer::SendNalUnit(const std::shared_ptr<PacketDispatchState>& dispatchState,
                                  uint32_t frameIndex, const uint8_t* data, size_t size,
                                  bool isKeyframe, bool alphaBlend, bool packedAlpha, int64_t timestampNs,
                                  oxr::protocol::VideoCodec codec,
                                  oxrsys::streaming::PacketPacer* pacer)
{
    std::string clientIp;
    SocketHandle videoSocket = oxrsys::runtime_socket::InvalidSocket;
    bool videoUsesTcp = false;
    {
        if (!dispatchState)
        {
            return;
        }
        std::lock_guard<std::mutex> lock(dispatchState->mutex);
        if (!dispatchState->acceptingPackets)
        {
            return;
        }
        clientIp = dispatchState->clientIp;
        videoSocket = dispatchState->videoSocket;
        videoUsesTcp = dispatchState->videoUsesTcp;
    }

    if (!oxrsys::runtime_socket::IsValid(videoSocket) || (!videoUsesTcp && clientIp.empty()))
    {
        return;
    }

    if (videoUsesTcp)
    {
        if (size > oxr::protocol::TCP_MAX_RECORD_PAYLOAD - sizeof(oxr::protocol::TcpVideoNalHeader))
        {
            spdlog::warn("StreamingServer: USB TCP NAL too large ({} bytes), dropping", size);
            return;
        }

        oxr::protocol::TcpVideoNalHeader nalHeader = {};
        nalHeader.presentationTimeNs = timestampNs;
        nalHeader.frameIndex = frameIndex;
        nalHeader.payloadSize = static_cast<uint32_t>(size);
        nalHeader.flags = oxr::protocol::VIDEO_FLAG_STEREO;
        if (alphaBlend)
        {
            nalHeader.flags |= oxr::protocol::VIDEO_FLAG_ALPHA_BLEND;
        }
        if (packedAlpha)
        {
            nalHeader.flags |= oxr::protocol::VIDEO_FLAG_PACKED_ALPHA;
        }
        if (isKeyframe)
        {
            nalHeader.flags |= oxr::protocol::VIDEO_FLAG_KEYFRAME;
        }
        nalHeader.codec = static_cast<uint8_t>(codec);

        std::lock_guard<std::mutex> sendLock(dispatchState->sendMutex);
        if (!SendTcpRecordParts(videoSocket,
                                oxr::protocol::TcpRecordType::VideoNal,
                                &nalHeader,
                                sizeof(nalHeader),
                                data,
                                size))
        {
            videoTcpSendFailures_.fetch_add(1);
            MarkTcpVideoSendFailed(dispatchState, videoSocket);
        }
        return;
    }

    sockaddr_in destAddr = {};
    destAddr.sin_family = AF_INET;
    destAddr.sin_port = htons(oxr::protocol::VIDEO_PORT);
    inet_pton(AF_INET, clientIp.c_str(), &destAddr.sin_addr);

    uint16_t totalPackets = static_cast<uint16_t>(
        (size + oxr::protocol::MAX_PACKET_PAYLOAD - 1) / oxr::protocol::MAX_PACKET_PAYLOAD);

    uint8_t packetBuffer[oxr::protocol::VIDEO_PACKET_SIZE];

    // Prepare cache slot for this frame's packets (for NACK retransmission).
    size_t cacheIndex = 0;
    {
        std::lock_guard<std::mutex> lock(dispatchState->mutex);
        cacheIndex = dispatchState->nackCache.BeginNal(frameIndex, totalPackets);
    }

    // Collect per-packet payload pointers and sizes for FEC generation
    thread_local std::vector<const uint8_t*> payloadPtrs;
    thread_local std::vector<uint16_t> payloadSizes;
    payloadPtrs.resize(totalPackets);
    payloadSizes.resize(totalPackets);

    size_t offset = 0;
    for (uint16_t i = 0; i < totalPackets; i++)
    {
        size_t payloadSize = std::min(size - offset, oxr::protocol::MAX_PACKET_PAYLOAD);
        payloadPtrs[i] = data + offset;
        payloadSizes[i] = static_cast<uint16_t>(payloadSize);

        oxr::protocol::VideoPacketHeader header = {};
        header.frameIndex = frameIndex;
        header.packetIndex = i;
        header.totalPackets = totalPackets;
        header.payloadSize = static_cast<uint16_t>(payloadSize);
        header.flags = oxr::protocol::VIDEO_FLAG_STEREO;
        if (alphaBlend)
        {
            header.flags |= oxr::protocol::VIDEO_FLAG_ALPHA_BLEND;
        }
        if (packedAlpha)
        {
            header.flags |= oxr::protocol::VIDEO_FLAG_PACKED_ALPHA;
        }
        if (isKeyframe)
        {
            header.flags |= oxr::protocol::VIDEO_FLAG_KEYFRAME;
        }
        if (i == totalPackets - 1)
        {
            header.flags |= oxr::protocol::VIDEO_FLAG_END_OF_FRAME;
        }
        header.codec = static_cast<uint8_t>(codec);
        header.presentationTimeNs = timestampNs;

        size_t packetSize = sizeof(header) + payloadSize;
        memcpy(packetBuffer, &header, sizeof(header));
        memcpy(packetBuffer + sizeof(header), data + offset, payloadSize);
        SendPacedVideoDatagram(videoSocket, packetBuffer, packetSize, destAddr, pacer);

        // Cache for NACK retransmission. The frame is advertised to NACK only
        // once all packets have been copied.
        {
            std::lock_guard<std::mutex> lock(dispatchState->mutex);
            dispatchState->nackCache.StorePacket(cacheIndex, frameIndex, i, packetBuffer, packetSize);
        }

        offset += payloadSize;

        // After each complete FEC group (or at the end of the frame), send a parity packet
        uint32_t nextIdx = i + 1;
        bool isGroupEnd = (nextIdx % oxr::protocol::FEC_GROUP_SIZE == 0);
        bool isFrameEnd = (nextIdx == totalPackets);
        if (isGroupEnd || isFrameEnd)
        {
            uint32_t groupIndex = i / oxr::protocol::FEC_GROUP_SIZE;
            uint32_t groupStart = groupIndex * oxr::protocol::FEC_GROUP_SIZE;
            uint32_t groupCount = nextIdx - groupStart;

            uint8_t fecPayload[oxr::protocol::MAX_PACKET_PAYLOAD];
            oxr::fec::Encode(&payloadPtrs[groupStart], &payloadSizes[groupStart],
                             groupCount, fecPayload);

            oxr::protocol::VideoPacketHeader fecHeader = {};
            fecHeader.frameIndex = frameIndex;
            fecHeader.packetIndex = static_cast<uint16_t>(groupIndex);
            fecHeader.totalPackets = totalPackets;
            fecHeader.payloadSize = static_cast<uint16_t>(oxr::protocol::MAX_PACKET_PAYLOAD);
            fecHeader.flags = oxr::protocol::VIDEO_FLAG_FEC | oxr::protocol::VIDEO_FLAG_STEREO;
            if (alphaBlend)
            {
                fecHeader.flags |= oxr::protocol::VIDEO_FLAG_ALPHA_BLEND;
            }
            if (packedAlpha)
            {
                fecHeader.flags |= oxr::protocol::VIDEO_FLAG_PACKED_ALPHA;
            }
            fecHeader.fecGroupLastPacketPayloadSize =
                payloadSizes[groupStart + groupCount - 1];
            if (isKeyframe)
            {
                fecHeader.flags |= oxr::protocol::VIDEO_FLAG_KEYFRAME;
            }
            fecHeader.codec = static_cast<uint8_t>(codec);
            fecHeader.presentationTimeNs = timestampNs;

            memcpy(packetBuffer, &fecHeader, sizeof(fecHeader));
            memcpy(packetBuffer + sizeof(fecHeader), fecPayload, oxr::protocol::MAX_PACKET_PAYLOAD);
            SendPacedVideoDatagram(videoSocket,
                                   packetBuffer,
                                   sizeof(fecHeader) + oxr::protocol::MAX_PACKET_PAYLOAD,
                                   destAddr,
                                   pacer);
        }
    }

    {
        std::lock_guard<std::mutex> lock(dispatchState->mutex);
        dispatchState->nackCache.CompleteNal(cacheIndex, frameIndex);
    }
}

bool StreamingServer::SendTcpRecord(SocketHandle socket, oxr::protocol::TcpRecordType type,
                                    const void* payload, size_t payloadSize)
{
    if (!oxrsys::runtime_socket::IsValid(socket) ||
        payloadSize > oxr::protocol::TCP_MAX_RECORD_PAYLOAD)
    {
        return false;
    }

    oxr::protocol::TcpRecordHeader header = {};
    header.type = type;
    header.payloadSize = static_cast<uint32_t>(payloadSize);
    if (!SendAll(socket, &header, sizeof(header)))
    {
        return false;
    }
    if (payloadSize == 0)
    {
        return true;
    }
    return SendAll(socket, payload, payloadSize);
}

bool StreamingServer::SendTcpRecordParts(SocketHandle socket, oxr::protocol::TcpRecordType type,
                                         const void* firstPayload, size_t firstPayloadSize,
                                         const void* secondPayload, size_t secondPayloadSize)
{
    const size_t payloadSize = firstPayloadSize + secondPayloadSize;
    if (!oxrsys::runtime_socket::IsValid(socket) ||
        payloadSize > oxr::protocol::TCP_MAX_RECORD_PAYLOAD ||
        (firstPayloadSize > 0 && firstPayload == nullptr) ||
        (secondPayloadSize > 0 && secondPayload == nullptr))
    {
        return false;
    }

    oxr::protocol::TcpRecordHeader header = {};
    header.type = type;
    header.payloadSize = static_cast<uint32_t>(payloadSize);
    if (!SendAll(socket, &header, sizeof(header)))
    {
        return false;
    }
    if (firstPayloadSize > 0 && !SendAll(socket, firstPayload, firstPayloadSize))
    {
        return false;
    }
    if (secondPayloadSize > 0 && !SendAll(socket, secondPayload, secondPayloadSize))
    {
        return false;
    }
    return true;
}

void StreamingServer::MarkTcpVideoSendFailed(
    const std::shared_ptr<PacketDispatchState>& dispatchState,
    SocketHandle socket)
{
    if (!dispatchState || !oxrsys::runtime_socket::IsValid(socket))
    {
        return;
    }

    bool clearedDispatch = false;
    {
        std::lock_guard<std::mutex> lock(dispatchState->mutex);
        if (dispatchState->videoUsesTcp && dispatchState->videoSocket == socket)
        {
            dispatchState->videoSocket = oxrsys::runtime_socket::InvalidSocket;
            dispatchState->videoUsesTcp = false;
            dispatchState->acceptingPackets = false;
            clearedDispatch = true;
        }
    }

    if (clearedDispatch)
    {
        oxrsys::runtime_socket::Shutdown(socket);
        spdlog::warn("StreamingServer: USB TCP video send failed; disabled stale video dispatch");
    }
}

void StreamingServer::HandleNackRequest(const oxr::protocol::NackRequest& request)
{
    std::string clientIp;
    SocketHandle videoSocket = oxrsys::runtime_socket::InvalidSocket;
    std::vector<oxrsys::NackRetransmitCache::Packet> retransmitPackets;
    retransmitPackets.reserve(static_cast<size_t>(std::popcount(request.missingBitmask)));

    {
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        if (!packetDispatchState_->acceptingPackets || packetDispatchState_->clientIp.empty() ||
            !oxrsys::runtime_socket::IsValid(packetDispatchState_->videoSocket))
        {
            return;
        }

        if (!packetDispatchState_->nackCache.CollectRetransmits(request, SteadyClockNowNs(),
                                                                retransmitPackets))
        {
            spdlog::debug("StreamingServer: NACK for frame {} but not in cache", request.frameIndex);
            return;
        }

        clientIp = packetDispatchState_->clientIp;
        videoSocket = packetDispatchState_->videoSocket;
    }

    if (retransmitPackets.empty())
    {
        return;
    }

    sockaddr_in destAddr = {};
    destAddr.sin_family = AF_INET;
    destAddr.sin_port = htons(oxr::protocol::VIDEO_PORT);
    inet_pton(AF_INET, clientIp.c_str(), &destAddr.sin_addr);

    // Spread the resends like an inter frame's packets instead of adding a line-rate burst on
    // top of the video stream: a burst is what lost these packets in the first place. This waits
    // on the control thread only, for at most one pacing window per request.
    const ConfigValues config = Config::Get().GetValues();
    oxrsys::streaming::PacketPacer pacer(
        SteadyClockNowNs(),
        oxrsys::streaming::PacingWindowNs({config.sendPacingMs, config.sendPacingKeyframeMs}, false,
                                          targetRefreshRateHz_.load()),
        static_cast<uint32_t>(retransmitPackets.size()));

    uint32_t retransmitted = 0;
    for (const oxrsys::NackRetransmitCache::Packet& packet : retransmitPackets)
    {
        pacer.WaitForNextPacket([this] { return !running_.load(); });
        if (oxrsys::runtime_socket::SendTo(videoSocket,
                                           packet.data.data(),
                                           packet.size,
                                           kBestEffortSendFlags,
                                           (sockaddr*)&destAddr,
                                           sizeof(destAddr)) >= 0)
        {
            retransmitted++;
            continue;
        }
        videoUdpSendFailures_.fetch_add(1);
        oxr::protocol::VideoPacketHeader header = {};
        std::memcpy(&header, packet.data.data(), sizeof(header));
        std::lock_guard<std::mutex> lock(packetDispatchState_->mutex);
        packetDispatchState_->nackCache.ForgetResend(header.frameIndex, header.totalPackets,
                                                     header.packetIndex);
    }

    if (retransmitted > 0)
    {
        videoUdpRetransmittedPackets_.fetch_add(retransmitted);
        videoUdpRetransmittedPacketsTotalForAbr_.fetch_add(retransmitted);
        spdlog::info("StreamingServer: NACK retransmitted {}/{} packets for frame {}",
                      retransmitted, std::popcount(request.missingBitmask),
                      request.frameIndex);
    }
}

std::string StreamingServer::GetClientName() const
{
    std::lock_guard<std::mutex> lock(clientMutex_);
    return clientName_;
}

std::string StreamingServer::GetLocalIpAddress() const
{
    struct ifaddrs* ifas = nullptr;
    if (getifaddrs(&ifas) != 0)
    {
        return "0.0.0.0";
    }

    std::string result = "0.0.0.0";
    for (struct ifaddrs* ifa = ifas; ifa != nullptr; ifa = ifa->ifa_next)
    {
        if (ifa->ifa_addr == nullptr || ifa->ifa_addr->sa_family != AF_INET)
        {
            continue;
        }
        if (ifa->ifa_flags & IFF_LOOPBACK)
        {
            continue;
        }

        auto* addr = reinterpret_cast<sockaddr_in*>(ifa->ifa_addr);
        char ipStr[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &addr->sin_addr, ipStr, sizeof(ipStr));

        std::string ifName(ifa->ifa_name);
        if (ifName == "en0")
        {
            result = ipStr;
            break;
        }
        if (result == "0.0.0.0")
        {
            result = ipStr;
        }
    }

    freeifaddrs(ifas);
    return result;
}

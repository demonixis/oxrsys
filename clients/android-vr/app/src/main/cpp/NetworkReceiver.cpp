// SPDX-License-Identifier: MPL-2.0

#include "NetworkReceiver.h"
#include "QuestStreamLink.h"
#include "UsbNetworkLink.h"

#include <android/log.h>
#include <array>
#include <algorithm>
#include <arpa/inet.h>
#include <chrono>
#include <cstring>
#include <cerrno>
#include <iterator>
#include <netinet/in.h>
#include <netinet/tcp.h>

#include <sys/eventfd.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#define LOG_TAG "OXRSys-Network"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace oxr
{

namespace
{

int64_t SteadyClockNowNs()
{
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

bool ReadAll(int socket, void* data, size_t size)
{
    auto* bytes = static_cast<uint8_t*>(data);
    size_t receivedTotal = 0;
    while (receivedTotal < size)
    {
        ssize_t received = recv(socket, bytes + receivedTotal, size - receivedTotal, 0);
        if (received < 0)
        {
            if (errno == EINTR)
            {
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

bool ReadTcpRecord(int socket, protocol::TcpRecordHeader& header, std::vector<uint8_t>& payload)
{
    if (!ReadAll(socket, &header, sizeof(header)))
    {
        return false;
    }
    if (header.magic != protocol::TCP_RECORD_MAGIC ||
        header.version != protocol::TCP_RECORD_VERSION ||
        header.payloadSize > protocol::TCP_MAX_RECORD_PAYLOAD)
    {
        return false;
    }

    payload.clear();
    payload.resize(header.payloadSize);
    if (payload.empty())
    {
        return true;
    }
    return ReadAll(socket, payload.data(), payload.size());
}

void ConfigureTcpSocket(int socket)
{
    int nodelay = 1;
    setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
}

} // namespace

NetworkReceiver::~NetworkReceiver()
{
    Stop();
}

bool NetworkReceiver::StartDiscovery(OnServerFoundCallback callback,
                                     const std::string& rememberedServerIp)
{
    StopDiscovery();

    discoverySocket_ = socket(AF_INET, SOCK_DGRAM, 0);
    if (discoverySocket_ < 0)
    {
        LOGE("Failed to create discovery socket");
        return false;
    }

    // Allow reuse and broadcast
    int opt = 1;
    setsockopt(discoverySocket_, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    setsockopt(discoverySocket_, SOL_SOCKET, SO_BROADCAST, &opt, sizeof(opt));

    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(protocol::DISCOVERY_PORT);
    addr.sin_addr.s_addr = INADDR_ANY;

    if (bind(discoverySocket_, (sockaddr*)&addr, sizeof(addr)) < 0)
    {
        LOGE("Failed to bind discovery socket on port %d", protocol::DISCOVERY_PORT);
        close(discoverySocket_);
        discoverySocket_ = -1;
        return false;
    }

    discoveryWakeFd_ = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (discoveryWakeFd_ < 0)
    {
        LOGE("Failed to create discovery wake eventfd: %s", strerror(errno));
    }

    discovering_.store(true);
    discoveryThread_ = std::thread(&NetworkReceiver::DiscoveryThread, this, std::move(callback),
                                   rememberedServerIp);
    LOGI("Discovery started on port %d", protocol::DISCOVERY_PORT);
    return true;
}

void NetworkReceiver::DiscoveryThread(OnServerFoundCallback callback,
                                      std::string rememberedServerIp)
{
    uint8_t buffer[sizeof(protocol::ServerAnnounce)];
    int usbSocket = -1;
    net_handle_t usbSocketNetwork = NETWORK_UNSPECIFIED;
    sockaddr_in rememberedServerAddr = {};
    rememberedServerAddr.sin_family = AF_INET;
    rememberedServerAddr.sin_port = htons(protocol::CONTROL_PORT);
    const bool hasRememberedServer = !rememberedServerIp.empty() &&
        inet_pton(AF_INET, rememberedServerIp.c_str(), &rememberedServerAddr.sin_addr) == 1;
    int64_t lastRememberedRequestNs = 0;

    while (discovering_.load())
    {
        // The Mac beacons only to the limited broadcast address, which does not cross the USB
        // network link, so ask the link's Mac address directly while the cable network is up.
        const net_handle_t usbNetwork = usb_network::CurrentNetwork();
        if (usbNetwork != usbSocketNetwork)
        {
            if (usbSocket >= 0)
            {
                close(usbSocket);
                usbSocket = -1;
            }
            usbSocketNetwork = usbNetwork;
            if (usbNetwork != NETWORK_UNSPECIFIED)
            {
                usbSocket = socket(AF_INET, SOCK_DGRAM, 0);
                if (usbSocket >= 0 &&
                    !usb_network::BindSocketForServer(usbSocket, usb_network::kServerAddress))
                {
                    close(usbSocket);
                    usbSocket = -1;
                }
            }
        }
        if (usbSocket >= 0)
        {
            sockaddr_in serverAddr = {};
            serverAddr.sin_family = AF_INET;
            serverAddr.sin_port = htons(protocol::CONTROL_PORT);
            inet_pton(AF_INET, usb_network::kServerAddress, &serverAddr.sin_addr);
            const uint8_t request = static_cast<uint8_t>(protocol::MessageType::DiscoveryRequest);
            sendto(usbSocket, &request, sizeof(request), MSG_DONTWAIT,
                   reinterpret_cast<const sockaddr*>(&serverAddr), sizeof(serverAddr));
        }

        // Wait up to a second so the running flag and the cable network are rechecked.
        const int broadcastSocket = discoverySocket_;
        if (broadcastSocket < 0)
        {
            break;
        }

        // Also ask the last server that streamed over Wi-Fi directly, about once a second. The
        // request goes out from the discovery port, so the ServerAnnounce reply lands here too.
        const int64_t nowNs = SteadyClockNowNs();
        if (usbSocket < 0 && hasRememberedServer &&
            nowNs - lastRememberedRequestNs >= 1'000'000'000)
        {
            const uint8_t request = static_cast<uint8_t>(protocol::MessageType::DiscoveryRequest);
            sendto(broadcastSocket, &request, sizeof(request), MSG_DONTWAIT,
                   reinterpret_cast<const sockaddr*>(&rememberedServerAddr),
                   sizeof(rememberedServerAddr));
            lastRememberedRequestNs = nowNs;
        }
        const int wakeFd = discoveryWakeFd_;
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(broadcastSocket, &readable);
        int maxFd = broadcastSocket;
        if (usbSocket >= 0)
        {
            FD_SET(usbSocket, &readable);
            maxFd = std::max(maxFd, usbSocket);
        }
        if (wakeFd >= 0)
        {
            FD_SET(wakeFd, &readable);
            maxFd = std::max(maxFd, wakeFd);
        }
        timeval tv = {1, 0};
        if (select(maxFd + 1, &readable, nullptr, nullptr, &tv) <= 0)
        {
            continue;
        }
        if (wakeFd >= 0 && FD_ISSET(wakeFd, &readable))
        {
            uint64_t wakeValue = 0;
            (void)read(wakeFd, &wakeValue, sizeof(wakeValue));
        }
        if (!discovering_.load())
        {
            break;
        }

        for (const int socket : {usbSocket, broadcastSocket})
        {
            if (socket < 0 || !FD_ISSET(socket, &readable))
            {
                continue;
            }
            // Use recvfrom() to capture the server's IP address
            sockaddr_in senderAddr = {};
            socklen_t addrLen = sizeof(senderAddr);
            ssize_t received = recvfrom(socket, buffer, sizeof(buffer), MSG_DONTWAIT,
                                        (sockaddr*)&senderAddr, &addrLen);
            // While the cable network is up, connect only through it: the same Mac's Wi-Fi
            // beacon would otherwise race the direct reply.
            if (socket == broadcastSocket && usbSocket >= 0)
            {
                continue;
            }
            if (received >= (ssize_t)protocol::SERVER_ANNOUNCE_BASE_SIZE)
            {
                protocol::ServerAnnounce hello = {};
                memcpy(&hello, buffer, std::min<size_t>(static_cast<size_t>(received), sizeof(hello)));
                hello.serverName[sizeof(hello.serverName) - 1] = '\0';
                if (quest_link::IsValidServerAnnounce(hello))
                {
                    char ipStr[INET_ADDRSTRLEN];
                    inet_ntop(AF_INET, &senderAddr.sin_addr, ipStr, sizeof(ipStr));

                    LOGI("Server found: %s at %s (%ux%u @ %uHz)",
                         hello.serverName, ipStr, hello.renderWidth,
                         hello.renderHeight, hello.refreshRateHz);
                    callback(hello, ipStr);
                }
                else if (hello.type == protocol::MessageType::ServerAnnounce)
                {
                    LOGW("Ignoring invalid ServerAnnounce: ver=%u.%u render=%ux%u ports=%u/%u",
                         hello.versionMajor, hello.versionMinor,
                         hello.renderWidth, hello.renderHeight,
                         hello.videoPort, hello.trackingPort);
                }
            }
        }
    }

    if (usbSocket >= 0)
    {
        close(usbSocket);
    }
}

bool NetworkReceiver::StartReceiving(const char* serverIp, uint16_t videoPort,
                                     OnNalUnitCallback callback,
                                     OnConnectionLostCallback connectionLostCallback)
{
    StopReceiving();

    videoSocket_ = socket(AF_INET, SOCK_DGRAM, 0);
    if (videoSocket_ < 0)
    {
        LOGE("Failed to create video socket");
        return false;
    }
    if (!usb_network::BindSocketForServer(videoSocket_, serverIp))
    {
        close(videoSocket_);
        videoSocket_ = -1;
        return false;
    }

    // Increase receive buffer for high bitrate video
    int bufferSize = 4 * 1024 * 1024;  // 4 MB
    setsockopt(videoSocket_, SOL_SOCKET, SO_RCVBUF, &bufferSize, sizeof(bufferSize));

    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(videoPort);
    addr.sin_addr.s_addr = INADDR_ANY;

    if (bind(videoSocket_, (sockaddr*)&addr, sizeof(addr)) < 0)
    {
        LOGE("Failed to bind video socket on port %d", videoPort);
        close(videoSocket_);
        videoSocket_ = -1;
        return false;
    }

    nalCallback_ = std::move(callback);
    connectionLostCallback_ = std::move(connectionLostCallback);
    receiving_.store(true);
    receiveThread_ = std::thread(&NetworkReceiver::ReceiveThread, this, nalCallback_);
    LOGI("Video receiver started on port %d", videoPort);
    return true;
}

bool NetworkReceiver::StartReceivingTcp(uint16_t videoPort, OnNalUnitCallback callback,
                                        OnConnectionLostCallback connectionLostCallback)
{
    StopReceiving();

    videoSocket_ = socket(AF_INET, SOCK_STREAM, 0);
    if (videoSocket_ < 0)
    {
        LOGE("Failed to create USB TCP video socket");
        return false;
    }
    ConfigureTcpSocket(videoSocket_);

    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(videoPort);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

    if (connect(videoSocket_, (sockaddr*)&addr, sizeof(addr)) < 0)
    {
        LOGE("Failed to connect USB TCP video socket to 127.0.0.1:%d", videoPort);
        close(videoSocket_);
        videoSocket_ = -1;
        return false;
    }

    nalCallback_ = std::move(callback);
    connectionLostCallback_ = std::move(connectionLostCallback);
    receiving_.store(true);
    receiveThread_ = std::thread(&NetworkReceiver::ReceiveTcpThread, this, nalCallback_);
    LOGI("USB TCP video receiver connected to localhost:%d", videoPort);
    return true;
}

void NetworkReceiver::StopDiscovery()
{
    const bool wasActive = discovering_.exchange(false) || discoveryThread_.joinable() ||
                           discoverySocket_ >= 0 || discoveryWakeFd_ >= 0;
    if (!wasActive)
    {
        return;
    }

    if (discoveryWakeFd_ >= 0)
    {
        const uint64_t wakeValue = 1;
        (void)write(discoveryWakeFd_, &wakeValue, sizeof(wakeValue));
    }

    if (discoveryThread_.joinable())
    {
        if (discoveryThread_.get_id() == std::this_thread::get_id())
        {
            discoveryThread_.detach();
        }
        else
        {
            discoveryThread_.join();
        }
    }

    if (discoverySocket_ >= 0)
    {
        close(discoverySocket_);
        discoverySocket_ = -1;
    }
    if (discoveryWakeFd_ >= 0)
    {
        close(discoveryWakeFd_);
        discoveryWakeFd_ = -1;
    }

    LOGI("Discovery stopped");
}

void NetworkReceiver::StopReceiving()
{
    receiving_.store(false);

    if (videoSocket_ >= 0)
    {
        shutdown(videoSocket_, SHUT_RDWR);
    }

    if (receiveThread_.joinable())
    {
        if (receiveThread_.get_id() == std::this_thread::get_id())
        {
            receiveThread_.detach();
        }
        else
        {
            receiveThread_.join();
        }
    }

    if (videoSocket_ >= 0)
    {
        close(videoSocket_);
        videoSocket_ = -1;
    }

    nalCallback_ = nullptr;
    connectionLostCallback_ = nullptr;
}

void NetworkReceiver::ReceiveThread(OnNalUnitCallback callback)
{
    uint8_t buffer[protocol::VIDEO_PACKET_SIZE];
    LOGI("Video receive thread started");

    timeval tv = {0, 1000};  // 1ms timeout — low latency packet receive
    setsockopt(videoSocket_, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    QuestFrameReassembler reassembler(
        [this](const uint8_t* data, size_t size, int64_t timestampNs, uint8_t flags,
               uint8_t codec)
        {
            DeliverReassembledFrame(data, size, timestampNs, flags, codec);
        },
        [this](const protocol::NackRequest& nack) { SendNack(nack); });

    while (receiving_.load())
    {
        ssize_t received = recv(videoSocket_, buffer, sizeof(buffer), 0);
        const int64_t nowNs = SteadyClockNowNs();
        if (received < (ssize_t)sizeof(protocol::VideoPacketHeader))
        {
            reassembler.Tick(nowNs);
            PublishReassemblyStats(reassembler);
            continue;
        }

        auto* header = reinterpret_cast<protocol::VideoPacketHeader*>(buffer);
        const uint8_t* payload = buffer + sizeof(protocol::VideoPacketHeader);
        size_t payloadSize = received - sizeof(protocol::VideoPacketHeader);

        if (payloadSize > header->payloadSize)
        {
            payloadSize = header->payloadSize;
        }

        uint32_t packetCount = packetsReceived_.fetch_add(1) + 1;
        if (packetCount <= 5 || packetCount % 500 == 0)
        {
            LOGI("Video packet #%u: frame=%u pkt=%u/%u payload=%zu flags=0x%02x codec=%u",
                 packetCount, header->frameIndex, header->packetIndex,
                 header->totalPackets, payloadSize, header->flags, header->codec);
        }

        // Handle render pose packets (server sends these before each frame)
        if (header->flags & protocol::VIDEO_FLAG_RENDER_POSE)
        {
            StoreRenderPose(*header, payload, payloadSize);
            continue;
        }

        reassembler.OnPacket(*header, payload, payloadSize, nowNs);
        reassembler.Tick(nowNs);
        PublishReassemblyStats(reassembler);
    }

    LOGI("Video receive thread ended (packets=%u frames=%u dropped=%u nacks=%u)",
         packetsReceived_.load(), framesDelivered_.load(), framesDropped_.load(),
         nacksSent_.load());
}

void NetworkReceiver::PublishReassemblyStats(const QuestFrameReassembler& reassembler)
{
    framesDelivered_.store(reassembler.FramesDelivered());
    framesDropped_.store(reassembler.FramesDropped());
    fecRecoveries_.store(reassembler.FecRecoveries());
    nacksSent_.store(reassembler.NacksSent());
    awaitingKeyframe_.store(reassembler.AwaitingKeyframe());
}

void NetworkReceiver::DeliverReassembledFrame(const uint8_t* data, size_t size,
                                              int64_t timestampNs, uint8_t flags, uint8_t codec)
{
    int64_t receiveTimeNs = SteadyClockNowNs();
    lastCompletedFrameReceiveTimeNs_.store(receiveTimeNs);
    if (nalCallback_)
    {
        nalCallback_(data, size, timestampNs, receiveTimeNs, flags, codec);
    }
}

void NetworkReceiver::ReceiveTcpThread(OnNalUnitCallback callback)
{
    LOGI("USB TCP video receive thread started");
    std::vector<uint8_t> payload;
    while (receiving_.load())
    {
        protocol::TcpRecordHeader header = {};
        if (!ReadTcpRecord(videoSocket_, header, payload))
        {
            break;
        }

        if (header.type == protocol::TcpRecordType::RenderPose)
        {
            if (payload.size() >= sizeof(protocol::TcpRenderPose))
            {
                StoreRenderPose(*reinterpret_cast<const protocol::TcpRenderPose*>(payload.data()));
            }
            continue;
        }

        if (header.type != protocol::TcpRecordType::VideoNal ||
            payload.size() < sizeof(protocol::TcpVideoNalHeader))
        {
            continue;
        }

        const auto* nalHeader = reinterpret_cast<const protocol::TcpVideoNalHeader*>(payload.data());
        const uint8_t* nalData = payload.data() + sizeof(protocol::TcpVideoNalHeader);
        size_t nalSize = payload.size() - sizeof(protocol::TcpVideoNalHeader);
        if (nalSize > nalHeader->payloadSize)
        {
            nalSize = nalHeader->payloadSize;
        }

        uint32_t packetCount = packetsReceived_.fetch_add(1) + 1;
        uint32_t delivered = framesDelivered_.fetch_add(1) + 1;
        int64_t receiveTimeNs = SteadyClockNowNs();
        lastCompletedFrameReceiveTimeNs_.store(receiveTimeNs);
        if (packetCount <= 5 || packetCount % 500 == 0)
        {
            LOGI("USB TCP NAL #%u: frame=%u payload=%zu flags=0x%02x codec=%u delivered=%u",
                 packetCount, nalHeader->frameIndex, nalSize, nalHeader->flags,
                 nalHeader->codec, delivered);
        }

        if (callback)
        {
            callback(nalData, nalSize, nalHeader->presentationTimeNs, receiveTimeNs,
                     nalHeader->flags, nalHeader->codec);
        }
    }

    bool unexpectedDisconnect = receiving_.exchange(false);
    LOGI("USB TCP video receive thread ended (packets=%u records=%u)",
         packetsReceived_.load(), framesDelivered_.load());
    if (unexpectedDisconnect && connectionLostCallback_)
    {
        connectionLostCallback_("USB TCP video socket closed");
    }
}

void NetworkReceiver::StoreRenderPose(const protocol::VideoPacketHeader& header,
                                      const uint8_t* payload, size_t payloadSize)
{
    if (payloadSize < 7 * sizeof(float))
    {
        return;
    }

    const float* poseData = reinterpret_cast<const float*>(payload);
    RenderPose pose = {};
    pose.frameIndex = header.frameIndex;
    pose.presentationTimeNs = header.presentationTimeNs;
    pose.presentationTimeUs = header.presentationTimeNs / 1000;
    memcpy(pose.position, poseData, sizeof(float) * 3);
    memcpy(pose.orientation, poseData + 3, sizeof(float) * 4);
    pose.valid = true;

    std::lock_guard<std::mutex> lock(renderPoseMutex_);
    latestRenderPose_ = pose;

    for (RenderPose& existing : renderPoses_)
    {
        if (existing.presentationTimeUs == pose.presentationTimeUs)
        {
            existing = pose;
            return;
        }
    }

    renderPoses_.push_back(pose);
    while (renderPoses_.size() > MaxRenderPoses)
    {
        renderPoses_.pop_front();
    }
}

void NetworkReceiver::StoreRenderPose(const protocol::TcpRenderPose& tcpPose)
{
    RenderPose pose = {};
    pose.frameIndex = tcpPose.frameIndex;
    pose.presentationTimeNs = tcpPose.presentationTimeNs;
    pose.presentationTimeUs = tcpPose.presentationTimeNs / 1000;
    memcpy(pose.position, tcpPose.position, sizeof(float) * 3);
    memcpy(pose.orientation, tcpPose.orientation, sizeof(float) * 4);
    pose.valid = true;

    std::lock_guard<std::mutex> lock(renderPoseMutex_);
    latestRenderPose_ = pose;

    for (RenderPose& existing : renderPoses_)
    {
        if (existing.presentationTimeUs == pose.presentationTimeUs)
        {
            existing = pose;
            return;
        }
    }

    renderPoses_.push_back(pose);
    while (renderPoses_.size() > MaxRenderPoses)
    {
        renderPoses_.pop_front();
    }
}

NetworkReceiver::RenderPose NetworkReceiver::GetLatestRenderPose() const
{
    std::lock_guard<std::mutex> lock(renderPoseMutex_);
    return latestRenderPose_;
}

bool NetworkReceiver::TakeRenderPoseForPresentationTimeUs(int64_t presentationTimeUs,
                                                          RenderPose* outPose)
{
    std::lock_guard<std::mutex> lock(renderPoseMutex_);

    for (auto it = renderPoses_.begin(); it != renderPoses_.end(); ++it)
    {
        if (it->presentationTimeUs == presentationTimeUs)
        {
            if (outPose != nullptr)
            {
                *outPose = *it;
            }
            renderPoses_.erase(renderPoses_.begin(), std::next(it));
            return true;
        }
    }

    while (!renderPoses_.empty() &&
           renderPoses_.front().presentationTimeUs < presentationTimeUs)
    {
        renderPoses_.pop_front();
    }
    return false;
}

void NetworkReceiver::SetControlSocket(int socket, const char* serverIp)
{
    std::lock_guard<std::mutex> lock(controlSocketMutex_);
    controlSocket_ = socket;
    serverIp_ = serverIp ? serverIp : "";
}

void NetworkReceiver::SendNack(const protocol::NackRequest& nack)
{
    int controlSocket = -1;
    std::string serverIp;
    {
        std::lock_guard<std::mutex> lock(controlSocketMutex_);
        controlSocket = controlSocket_;
        serverIp = serverIp_;
    }
    if (controlSocket < 0 || serverIp.empty())
    {
        return;
    }

    sockaddr_in destAddr = {};
    destAddr.sin_family = AF_INET;
    destAddr.sin_port = htons(protocol::CONTROL_PORT);
    if (inet_pton(AF_INET, serverIp.c_str(), &destAddr.sin_addr) != 1)
    {
        return;
    }
    sendto(controlSocket, &nack, sizeof(nack), MSG_DONTWAIT,
           (sockaddr*)&destAddr, sizeof(destAddr));
}

void NetworkReceiver::Stop()
{
    // Stop and join discovery before stopping the video receiver so discovery callbacks cannot
    // race receiver teardown.
    StopDiscovery();
    StopReceiving();

    {
        std::lock_guard<std::mutex> lock(controlSocketMutex_);
        controlSocket_ = -1;
        serverIp_.clear();
    }
    {
        std::lock_guard<std::mutex> lock(renderPoseMutex_);
        latestRenderPose_ = {};
        renderPoses_.clear();
    }

    LOGI("Network receiver stopped");
}

} // namespace oxr

// SPDX-License-Identifier: MPL-2.0

#import "PeerToPeerBridge.h"

#import <Network/Network.h>

#include "PeerToPeerFraming.h"
#include "RuntimeSockets.h"
#include "RuntimeStatus.h"

#include <Protocol.h>

#include <arpa/inet.h>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <netinet/in.h>
#include <string>
#include <sys/socket.h>
#include <unistd.h>

#include <spdlog/spdlog.h>

using oxrsys::peer_to_peer::Channel;

namespace
{

constexpr const char* kServiceType = "_oxrsys-p2p._udp";
// Larger than any datagram the server sends (a video packet is VIDEO_PACKET_SIZE).
constexpr size_t kMaxDatagramSize = 2048;
static_assert(oxr::protocol::VIDEO_PACKET_SIZE < kMaxDatagramSize);
// About 700 KB of video, more than a keyframe burst. Beyond it, datagrams to the headset drop.
constexpr uint32_t kMaxSendsInFlight = 512;
// Datagrams relayed per socket read event, so one busy socket cannot starve the other work.
constexpr int kMaxDatagramsPerReadEvent = 64;
constexpr int kVideoReceiveBufferBytes = 4 * 1024 * 1024;
constexpr int64_t kCounterLogIntervalNs = 5 * NSEC_PER_SEC;

struct Counter
{
    uint64_t packets = 0;
    uint64_t bytes = 0;

    void Add(size_t size)
    {
        packets++;
        bytes += size;
    }
};

std::string ErrorText(nw_error_t error)
{
    if (error == nullptr)
    {
        return "no error";
    }
    const int code = nw_error_get_error_code(error);
    switch (nw_error_get_error_domain(error))
    {
        case nw_error_domain_posix:
            return std::string("POSIX ") + std::to_string(code) + " (" + std::strerror(code) + ")";
        case nw_error_domain_dns:
            return "DNS " + std::to_string(code);
        case nw_error_domain_tls:
            return "TLS " + std::to_string(code);
        default:
            return "code " + std::to_string(code);
    }
}

sockaddr_in LoopbackAddress(uint16_t port)
{
    sockaddr_in address = {};
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    return address;
}

int OpenLoopbackSocket(uint16_t port)
{
    int fd = oxrsys::runtime_socket::Create(AF_INET, SOCK_DGRAM, 0);
    if (!oxrsys::runtime_socket::IsValid(fd))
    {
        spdlog::error("PeerToPeerBridge: cannot create a loopback socket: {}", std::strerror(errno));
        return -1;
    }
    oxrsys::runtime_socket::SetNoSigpipe(fd);
    if (!oxrsys::runtime_socket::SetNonBlocking(fd, true))
    {
        spdlog::error("PeerToPeerBridge: cannot set loopback socket non-blocking: {}",
                      std::strerror(errno));
        oxrsys::runtime_socket::Close(fd);
        return -1;
    }
    const sockaddr_in address = LoopbackAddress(port);
    if (bind(fd, reinterpret_cast<const sockaddr*>(&address), sizeof(address)) < 0)
    {
        spdlog::error("PeerToPeerBridge: cannot bind a loopback socket to 127.0.0.1:{}: {}", port,
                      std::strerror(errno));
        oxrsys::runtime_socket::Close(fd);
        return -1;
    }
    return fd;
}

uint16_t BoundPort(int fd)
{
    sockaddr_in bound = {};
    socklen_t length = sizeof(bound);
    if (fd < 0 || getsockname(fd, reinterpret_cast<sockaddr*>(&bound), &length) != 0 ||
        bound.sin_family != AF_INET)
    {
        return 0;
    }
    return ntohs(bound.sin_port);
}

} // namespace

// Every field is used on queue only, except queue itself (owned by Start and Stop)
// and activeLink (guarded by activeLinkMutex for cross-thread snapshots).
struct PeerToPeerBridge::State
{
    dispatch_queue_t queue = nullptr;
    nw_listener_t listener = nullptr;
    std::function<void()> onLinkReady;
    dispatch_source_t counterTimer = nullptr;

    // The relayed connection and its loopback sockets.
    nw_connection_t connection = nullptr;
    bool connectionReady = false;
    int controlSocket = -1;  // 127.0.0.1:0, the client's control address the server sees
    uint16_t controlPort = 0; // Bound local port of controlSocket (host byte order)
    int trackingSocket = -1; // 127.0.0.1:0, the tracking source address the server sees
    int videoSocket = -1;    // 127.0.0.1:9944, where the server sends video
    dispatch_source_t controlSource = nullptr;
    dispatch_source_t videoSource = nullptr;
    uint32_t sendsInFlight = 0;

    mutable std::mutex activeLinkMutex;
    PeerToPeerBridge::ActiveLinkInfo activeLink;

    // Since the last counter log.
    Counter videoOut;
    Counter controlOut;
    Counter controlIn;
    Counter trackingIn;
    uint64_t dropsOut = 0;
    uint64_t dropsIn = 0;
};

namespace
{

using BridgeState = std::shared_ptr<PeerToPeerBridge::State>;

void CloseLink(const BridgeState& state)
{
    if (state->connection == nullptr)
    {
        return;
    }
    // The read sources close their sockets in their cancel handlers.
    dispatch_source_cancel(state->controlSource);
    dispatch_release(state->controlSource);
    state->controlSource = nullptr;
    state->controlSocket = -1;
    state->controlPort = 0;
    dispatch_source_cancel(state->videoSource);
    dispatch_release(state->videoSource);
    state->videoSource = nullptr;
    state->videoSocket = -1;
    close(state->trackingSocket);
    state->trackingSocket = -1;
    nw_connection_cancel(state->connection);
    nw_release(state->connection);
    state->connection = nullptr;
    state->connectionReady = false;
    {
        std::lock_guard<std::mutex> lock(state->activeLinkMutex);
        state->activeLink = {};
    }
}

// Takes ownership of frame, which holds kTagSize free bytes and then datagramSize bytes.
void SendToHeadset(const BridgeState& state, Channel channel, uint8_t* frame, size_t datagramSize)
{
    if (state->connection == nullptr || !state->connectionReady ||
        state->sendsInFlight >= kMaxSendsInFlight)
    {
        free(frame);
        state->dropsOut++;
        return;
    }
    const size_t frameSize = oxrsys::peer_to_peer::FrameInPlace(frame, channel, datagramSize);
    (channel == Channel::Video ? state->videoOut : state->controlOut).Add(datagramSize);
    dispatch_data_t content =
        dispatch_data_create(frame, frameSize, nullptr, DISPATCH_DATA_DESTRUCTOR_FREE);
    state->sendsInFlight++;
    nw_connection_send(state->connection, content, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true,
                       ^(nw_error_t error) {
                           state->sendsInFlight--;
                           if (error != nullptr)
                           {
                               state->dropsOut++;
                           }
                       });
    dispatch_release(content);
}

void RelaySocketToHeadset(const BridgeState& state, int fd, Channel channel)
{
    for (int count = 0; count < kMaxDatagramsPerReadEvent; ++count)
    {
        auto* frame = static_cast<uint8_t*>(malloc(oxrsys::peer_to_peer::kTagSize + kMaxDatagramSize));
        iovec vector = {frame + oxrsys::peer_to_peer::kTagSize, kMaxDatagramSize};
        msghdr message = {};
        message.msg_iov = &vector;
        message.msg_iovlen = 1;
        const ssize_t received = recvmsg(fd, &message, 0);
        if (received < 0)
        {
            free(frame);
            return;
        }
        if ((message.msg_flags & MSG_TRUNC) != 0)
        {
            free(frame);
            state->dropsOut++;
            continue;
        }
        SendToHeadset(state, channel, frame, static_cast<size_t>(received));
    }
}

dispatch_source_t CreateReadSource(const BridgeState& state, int fd, Channel channel)
{
    dispatch_source_t source =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, static_cast<uintptr_t>(fd), 0, state->queue);
    dispatch_source_set_event_handler(source, ^{
        RelaySocketToHeadset(state, fd, channel);
    });
    dispatch_source_set_cancel_handler(source, ^{
        close(fd);
    });
    dispatch_resume(source);
    return source;
}

void RelayHeadsetDatagram(const BridgeState& state, dispatch_data_t content)
{
    const void* bytes = nullptr;
    size_t size = 0;
    dispatch_data_t map = dispatch_data_create_map(content, &bytes, &size);
    Channel channel = Channel::Video;
    const uint8_t* datagram = nullptr;
    size_t datagramSize = 0;
    const bool framed = oxrsys::peer_to_peer::Unframe(static_cast<const uint8_t*>(bytes), size,
                                                      channel, datagram, datagramSize);
    int fd = -1;
    uint16_t port = 0;
    if (framed && channel == Channel::Tracking)
    {
        fd = state->trackingSocket;
        port = oxr::protocol::TRACKING_PORT;
        state->trackingIn.Add(datagramSize);
    }
    else if (framed && channel == Channel::Control)
    {
        fd = state->controlSocket;
        port = oxr::protocol::CONTROL_PORT;
        state->controlIn.Add(datagramSize);
    }
    const sockaddr_in destination = LoopbackAddress(port);
    if (fd < 0 || sendto(fd, datagram, datagramSize, MSG_DONTWAIT,
                         reinterpret_cast<const sockaddr*>(&destination), sizeof(destination)) < 0)
    {
        state->dropsIn++;
    }
    dispatch_release(map);
}

void ReceiveFromHeadset(const BridgeState& state, nw_connection_t connection)
{
    nw_connection_receive_message(
        connection, ^(dispatch_data_t content, nw_content_context_t, bool, nw_error_t error) {
            if (state->connection != connection)
            {
                return;
            }
            if (content != nullptr)
            {
                RelayHeadsetDatagram(state, content);
            }
            if (error != nullptr)
            {
                // The state handler reports a failed connection.
                spdlog::warn("PeerToPeerBridge: receive failed: {}", ErrorText(error));
                return;
            }
            ReceiveFromHeadset(state, connection);
        });
}

std::string InterfaceName(nw_connection_t connection)
{
    __block std::string name;
    nw_path_t path = nw_connection_copy_current_path(connection);
    if (path == nullptr)
    {
        return "unknown";
    }
    nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
        name = nw_interface_get_name(interface);
        return false;
    });
    nw_release(path);
    return name.empty() ? "unknown" : name;
}

void HandleConnectionState(const BridgeState& state, nw_connection_t connection,
                           nw_connection_state_t connectionState, nw_error_t error)
{
    switch (connectionState)
    {
        case nw_connection_state_ready:
        {
            if (state->connection != connection)
            {
                return;
            }
            state->connectionReady = true;
            const std::string interfaceName = InterfaceName(connection);
            {
                std::lock_guard<std::mutex> lock(state->activeLinkMutex);
                state->activeLink = {true, state->controlPort, interfaceName};
            }
            spdlog::info("PeerToPeerBridge: connection ready on {}", interfaceName);
            RuntimeStatus::SetPeerToPeerLink("connected:" + interfaceName);
            ReceiveFromHeadset(state, connection);
            state->onLinkReady();
            return;
        }
        case nw_connection_state_waiting:
            spdlog::warn("PeerToPeerBridge: connection waiting: {}", ErrorText(error));
            return;
        case nw_connection_state_failed:
            spdlog::warn("PeerToPeerBridge: connection failed: {}", ErrorText(error));
            break;
        case nw_connection_state_cancelled:
            spdlog::info("PeerToPeerBridge: connection cancelled");
            break;
        default:
            return;
    }
    if (state->connection == connection)
    {
        CloseLink(state);
        if (state->listener != nullptr)
        {
            RuntimeStatus::SetPeerToPeerLink("advertising");
        }
    }
}

constexpr int kLoopbackOpenAttempts = 25;
constexpr int64_t kLoopbackOpenRetryNs = 20 * NSEC_PER_MSEC;

void OpenLink(const BridgeState& state, nw_connection_t connection, int attemptsLeft);

void HandleNewConnection(const BridgeState& state, nw_connection_t connection)
{
    nw_endpoint_t remote = nw_connection_copy_endpoint(connection);
    char* remoteDescription = nw_endpoint_copy_address_string(remote);
    spdlog::info("PeerToPeerBridge: accepted a connection from {}{}",
                 remoteDescription != nullptr ? remoteDescription : "an unknown peer",
                 state->connection != nullptr ? ", replacing the previous one" : "");
    free(remoteDescription);
    nw_release(remote);
    CloseLink(state);
    if (state->listener != nullptr)
    {
        RuntimeStatus::SetPeerToPeerLink("advertising");
    }
    nw_retain(connection);
    OpenLink(state, connection, kLoopbackOpenAttempts);
}

// A replaced link's sockets close in their read sources' cancel handlers, which run later on the
// bridge queue, so the video port can still be bound for a moment: retry before refusing.
// Takes over the caller's retain of connection.
void OpenLink(const BridgeState& state, nw_connection_t connection, int attemptsLeft)
{
    if (state->listener == nullptr || state->connection != nullptr)
    {
        // Stopped, or a newer connection arrived while this one waited.
        nw_connection_cancel(connection);
        nw_release(connection);
        return;
    }
    const int controlSocket = OpenLoopbackSocket(0);
    const int trackingSocket = OpenLoopbackSocket(0);
    const int videoSocket = OpenLoopbackSocket(oxr::protocol::VIDEO_PORT);
    if (controlSocket < 0 || trackingSocket < 0 || videoSocket < 0)
    {
        for (const int fd : {controlSocket, trackingSocket, videoSocket})
        {
            if (fd >= 0)
            {
                close(fd);
            }
        }
        if (attemptsLeft > 1)
        {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kLoopbackOpenRetryNs), state->queue, ^{
                OpenLink(state, connection, attemptsLeft - 1);
            });
            return;
        }
        spdlog::error("PeerToPeerBridge: refusing the connection; its loopback sockets could not open");
        nw_connection_cancel(connection);
        nw_release(connection);
        return;
    }
    setsockopt(videoSocket, SOL_SOCKET, SO_RCVBUF, &kVideoReceiveBufferBytes,
               sizeof(kVideoReceiveBufferBytes));

    state->connection = connection;
    state->connectionReady = false;
    state->controlSocket = controlSocket;
    state->controlPort = BoundPort(controlSocket);
    state->trackingSocket = trackingSocket;
    state->videoSocket = videoSocket;
    state->controlSource = CreateReadSource(state, controlSocket, Channel::Control);
    state->videoSource = CreateReadSource(state, videoSocket, Channel::Video);

    nw_connection_set_queue(connection, state->queue);
    nw_connection_set_state_changed_handler(
        connection, ^(nw_connection_state_t connectionState, nw_error_t error) {
            HandleConnectionState(state, connection, connectionState, error);
        });
    nw_connection_start(connection);
}

void LogCounters(const BridgeState& state)
{
    const bool active = state->videoOut.packets != 0 || state->controlOut.packets != 0 ||
                        state->controlIn.packets != 0 || state->trackingIn.packets != 0 ||
                        state->dropsOut != 0 || state->dropsIn != 0;
    if (state->connection == nullptr && !active)
    {
        return;
    }
    spdlog::info("PeerToPeerBridge: last 5 s: video out {} pkts/{} B, control out {} pkts/{} B, "
                 "control in {} pkts/{} B, tracking in {} pkts/{} B, drops out {} in {}, "
                 "sends in flight {}",
                 state->videoOut.packets, state->videoOut.bytes,
                 state->controlOut.packets, state->controlOut.bytes,
                 state->controlIn.packets, state->controlIn.bytes,
                 state->trackingIn.packets, state->trackingIn.bytes,
                 state->dropsOut, state->dropsIn, state->sendsInFlight);
    state->videoOut = {};
    state->controlOut = {};
    state->controlIn = {};
    state->trackingIn = {};
    state->dropsOut = 0;
    state->dropsIn = 0;
}

} // namespace

PeerToPeerBridge::PeerToPeerBridge() : state_(std::make_shared<State>()) {}

PeerToPeerBridge::~PeerToPeerBridge()
{
    Stop();
}

bool PeerToPeerBridge::Start(std::function<void()> onLinkReady)
{
    if (state_->queue != nullptr)
    {
        return true;
    }

    state_->onLinkReady = std::move(onLinkReady);
    nw_parameters_t parameters = nw_parameters_create_secure_udp(
        NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_parameters_set_include_peer_to_peer(parameters, true);
    nw_listener_t listener = nw_listener_create(parameters);
    nw_release(parameters);
    if (listener == nullptr)
    {
        spdlog::error("PeerToPeerBridge: cannot create the peer-to-peer UDP listener");
        return false;
    }
    // A null name advertises the Mac's computer name.
    nw_advertise_descriptor_t advertise =
        nw_advertise_descriptor_create_bonjour_service(nullptr, kServiceType, nullptr);
    nw_listener_set_advertise_descriptor(listener, advertise);
    nw_release(advertise);

    dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    state_->queue = dispatch_queue_create("com.oxrsys.runtime.peer-to-peer", attributes);
    const BridgeState state = state_;
    dispatch_sync(state->queue, ^{
        state->listener = listener;
        nw_listener_set_queue(listener, state->queue);
        nw_listener_set_state_changed_handler(
            listener, ^(nw_listener_state_t listenerState, nw_error_t error) {
                if (state->listener != listener)
                {
                    return;
                }
                switch (listenerState)
                {
                    case nw_listener_state_ready:
                        spdlog::info("PeerToPeerBridge: listener ready on UDP port {}",
                                     nw_listener_get_port(listener));
                        if (!state->connectionReady)
                        {
                            RuntimeStatus::SetPeerToPeerLink("advertising");
                        }
                        break;
                    case nw_listener_state_waiting:
                        spdlog::warn("PeerToPeerBridge: listener waiting: {}", ErrorText(error));
                        break;
                    case nw_listener_state_failed:
                        spdlog::error("PeerToPeerBridge: listener failed: {}", ErrorText(error));
                        if (!state->connectionReady)
                        {
                            RuntimeStatus::SetPeerToPeerLink("off");
                        }
                        break;
                    default:
                        break;
                }
            });
        nw_listener_set_advertised_endpoint_changed_handler(
            listener, ^(nw_endpoint_t endpoint, bool added) {
                const char* name = nw_endpoint_get_bonjour_service_name(endpoint);
                spdlog::info("PeerToPeerBridge: {} Bonjour service '{}' type {}",
                             added ? "advertising" : "stopped advertising",
                             name != nullptr ? name : "", kServiceType);
            });
        nw_listener_set_new_connection_handler(listener, ^(nw_connection_t connection) {
            if (state->listener != listener)
            {
                nw_connection_cancel(connection);
                return;
            }
            HandleNewConnection(state, connection);
        });
        nw_listener_start(listener);

        state->counterTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, state->queue);
        dispatch_source_set_timer(state->counterTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, kCounterLogIntervalNs),
                                  kCounterLogIntervalNs, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(state->counterTimer, ^{
            LogCounters(state);
        });
        dispatch_resume(state->counterTimer);
    });
    spdlog::info("PeerToPeerBridge: started; advertising {} for a Wi-Fi peer-to-peer link",
                 kServiceType);
    return true;
}

void PeerToPeerBridge::Stop()
{
    if (state_->queue == nullptr)
    {
        return;
    }
    const BridgeState state = state_;
    dispatch_sync(state->queue, ^{
        // Relay what the server has already sent, such as a ServerDisconnect, before the link closes.
        if (state->controlSocket >= 0)
        {
            RelaySocketToHeadset(state, state->controlSocket, Channel::Control);
        }
        CloseLink(state);
        nw_listener_cancel(state->listener);
        nw_release(state->listener);
        state->listener = nullptr;
        dispatch_source_cancel(state->counterTimer);
        dispatch_release(state->counterTimer);
        state->counterTimer = nullptr;
    });
    dispatch_release(state->queue);
    state->queue = nullptr;
    RuntimeStatus::SetPeerToPeerLink("off");
    spdlog::info("PeerToPeerBridge: stopped");
}

PeerToPeerBridge::ActiveLinkInfo PeerToPeerBridge::GetActiveLinkInfo() const
{
    std::lock_guard<std::mutex> lock(state_->activeLinkMutex);
    return state_->activeLink;
}

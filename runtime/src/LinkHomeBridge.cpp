// SPDX-License-Identifier: MPL-2.0

#include "LinkHomeBridge.h"
#include "RuntimeSockets.h"

#include <cmath>
#include <cstring>
#include <filesystem>
#include <sys/stat.h>
#include <sys/un.h>
#include <type_traits>
#include <unistd.h>

namespace oxrsys::link
{
namespace
{
namespace net = oxrsys::runtime_socket;

// Both macOS architectures use the same fixed-width, little-endian wire
// records. No std::optional, vectors, handles or addresses cross the socket.
constexpr uint32_t TrackingV1 = 0x3154484c; // LHT1
constexpr uint32_t FrameV1 = 0x3146484c;    // LHF1
constexpr size_t MaxPayload = 127 * 1024;    // Leave room for XRSP framing in a 128 KiB write.
constexpr uint32_t Intra = 1, Pose = 2, Fov = 4, Mesh = 8, Left = 16, Right = 32;

struct TrackingMessage
{
    uint32_t magic = TrackingV1;
    uint32_t size = sizeof(HomeTracking);
    HomeTracking tracking;
};

struct FrameHeader
{
    uint32_t magic = FrameV1;
    uint32_t flags = 0;
    int64_t vsyncLead = 0;
    uint32_t height = 0;
    uint32_t parameterBytes = 0;
    uint32_t videoBytes = 0;
    uint32_t meshId = 0;
    qb::Pose pose{};
    std::array<qb::FovPort, 2> fov{};
    std::array<oxr::protocol::HapticsCommand, 2> haptics{};
};
static_assert(std::is_trivially_copyable_v<TrackingMessage> && sizeof(TrackingMessage) == 1488);
static_assert(std::is_trivially_copyable_v<FrameHeader> && sizeof(FrameHeader) == 128);

bool Address(const std::string& path, sockaddr_un& address)
{
    if (path.empty() || path.front() != '/' || path.size() >= sizeof(address.sun_path) ||
        path.find('\0') != std::string::npos)
        return false;
    struct stat status{};
    const auto parent = std::filesystem::path(path).parent_path();
    if (lstat(parent.c_str(), &status) || !S_ISDIR(status.st_mode) ||
        status.st_uid != geteuid() || (status.st_mode & 0777) != 0700)
        return false;
    address.sun_family = AF_UNIX;
    address.sun_len = sizeof(address);
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1);
    return true;
}

bool OwnSocket(const std::string& path, struct stat& status)
{
    return lstat(path.c_str(), &status) == 0 && S_ISSOCK(status.st_mode) && status.st_uid == geteuid();
}

bool ValidTracking(const HomeTracking& t)
{
    return (t.codec == qb::codec::kHevc || t.codec == qb::codec::kH264) &&
           t.limit > 0 && t.limit <= qb::kQuest3Cap.slice && t.legacy <= 1 &&
           t.width > 0 && t.width <= 1920 && t.height > 0 && t.height <= 1088 &&
           std::memchr(t.product, '\0', sizeof(t.product));
}

bool ValidFrame(const FrameHeader& h, size_t limit)
{
    if (h.flags & ~(Intra | Pose | Fov | Mesh | Left | Right) ||
        !h.height || h.height > 1088 || h.vsyncLead < 0 || h.vsyncLead > 1'000'000'000 ||
        !h.videoBytes || h.videoBytes > limit || h.parameterBytes > limit ||
        h.videoBytes + h.parameterBytes > MaxPayload || ((h.flags & Intra) && !h.parameterBytes))
        return false;
    if (h.flags & Pose)
    {
        float norm = 0;
        for (auto v : h.pose.orientation) norm += v * v;
        if (!(norm > 0.9f && norm < 1.1f))
            return false;
        for (auto v : h.pose.position)
            if (!std::isfinite(v)) return false;
    }
    if (h.flags & Fov)
        for (const auto& eye : h.fov)
            for (float v : {eye.left, eye.right, eye.up, eye.down})
                if (!(v > 0 && v < 10)) return false;
    for (size_t i = 0; i < h.haptics.size(); ++i)
    {
        const auto& command = h.haptics[i];
        if ((h.flags & (Left << i)) &&
            (command.hand != i || command.type != oxr::protocol::ControlType::Haptics ||
             !std::isfinite(command.amplitude) || !std::isfinite(command.frequency) ||
             !std::isfinite(command.durationMs)))
            return false;
    }
    return true;
}
} // namespace

struct LinkHomeBridge::Buffers
{
    std::array<uint8_t, sizeof(TrackingMessage)> tracking;
    std::array<uint8_t, sizeof(FrameHeader) + MaxPayload> frame;
};

LinkHomeBridge::LinkHomeBridge() = default;
LinkHomeBridge::~LinkHomeBridge() { Close(); }

bool LinkHomeBridge::Listen(const std::string& path)
{
    Close();
    sockaddr_un address{};
    if (!Address(path, address))
        return false;
    listener_ = net::Create(AF_UNIX, SOCK_STREAM, 0);
    struct stat status{};
    if (!net::SetNonBlocking(listener_, true) || !net::SetNoSigpipe(listener_) ||
        bind(listener_, reinterpret_cast<sockaddr*>(&address), sizeof(address)) ||
        !OwnSocket(path, status))
    {
        Close();
        return false;
    }
    path_ = path;
    device_ = status.st_dev;
    inode_ = status.st_ino;
    if (listen(listener_, 1) == 0)
        return true;
    Close();
    return false;
}

bool LinkHomeBridge::Join(const std::string& path)
{
    Close();
    sockaddr_un address{};
    struct stat status{};
    if (!Address(path, address) || !OwnSocket(path, status))
        return false;
    int fd = net::Create(AF_UNIX, SOCK_STREAM, 0);
    if (!net::SetNonBlocking(fd, true) ||
        connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0)
    {
        net::Close(fd);
        return false;
    }
    return Attach(fd);
}

bool LinkHomeBridge::Attach(int fd)
{
    uid_t uid;
    gid_t gid;
    if (getpeereid(fd, &uid, &gid) != 0 || uid != geteuid() ||
        !net::SetNonBlocking(fd, true) || !net::SetNoSigpipe(fd))
    {
        net::Close(fd);
        return false;
    }
    peer_ = fd;
    buffers_ = std::make_unique<Buffers>();
    return true;
}

void LinkHomeBridge::DropPeer()
{
    net::Close(peer_);
    sent_ = pending_ = received_ = limit_ = 0;
    buffers_.reset();
}

void LinkHomeBridge::Close()
{
    DropPeer();
    net::Close(listener_);
    struct stat status{};
    if (!path_.empty() && OwnSocket(path_, status) && status.st_dev == device_ && status.st_ino == inode_)
        unlink(path_.c_str());
    path_.clear();
}

void LinkHomeBridge::Poll()
{
    if (!HasPeer() && listener_ >= 0)
    {
        int fd = net::Accept(listener_);
        if (fd >= 0)
            Attach(fd);
    }
    else if (pending_)
        Flush();
}

bool LinkHomeBridge::Flush()
{
    const auto* data = listener_ >= 0 ? buffers_->tracking.data() : buffers_->frame.data();
    const int n = net::Send(peer_, data + sent_, pending_ - sent_, 0);
    if (n < 0 && net::IsInterruptedOrWouldBlock())
        return true;
    if (n <= 0)
    {
        DropPeer();
        return false;
    }
    sent_ += n;
    if (sent_ == pending_)
        sent_ = pending_ = 0;
    return true;
}

bool LinkHomeBridge::Read(size_t size)
{
    if (received_ >= size)
        return true;
    auto* data = listener_ >= 0 ? buffers_->frame.data() : buffers_->tracking.data();
    const int n = net::Receive(peer_, data + received_, size - received_, 0);
    if (n < 0 && net::IsInterruptedOrWouldBlock())
        return false;
    if (n <= 0)
    {
        DropPeer();
        return false;
    }
    received_ += n;
    return received_ == size;
}

bool LinkHomeBridge::SendTracking(const HomeTracking& tracking)
{
    if (!HasPeer() || listener_ < 0 || pending_ || !ValidTracking(tracking))
        return false;
    TrackingMessage message{};
    message.tracking = tracking;
    std::memcpy(buffers_->tracking.data(), &message, sizeof(message));
    limit_ = tracking.limit;
    pending_ = sizeof(message);
    return Flush();
}

bool LinkHomeBridge::ReceiveTracking(HomeTracking& tracking)
{
    if (!HasPeer() || listener_ >= 0 || !Read(sizeof(TrackingMessage)))
        return false;
    TrackingMessage message;
    std::memcpy(&message, buffers_->tracking.data(), sizeof(message));
    if (message.magic != TrackingV1 || message.size != sizeof(HomeTracking) || !ValidTracking(message.tracking))
    {
        DropPeer();
        return false;
    }
    received_ = 0;
    tracking = message.tracking;
    limit_ = tracking.limit;
    return true;
}

bool LinkHomeBridge::SendFrame(const Picture& picture, const HomeHaptics& haptics)
{
    if (!HasPeer() || listener_ >= 0 || pending_ || picture.tooLarge ||
        picture.parameters.size() > limit_ || picture.video.size() > limit_)
        return false;
    const auto& options = picture.options;
    FrameHeader h{};
    h.parameterBytes = uint32_t(picture.parameters.size());
    h.videoBytes = uint32_t(picture.video.size());
    h.height = options.picture_height;
    h.vsyncLead = options.vsync_lead_ns;
    h.flags = options.intra ? Intra : 0;
    if (options.render_pose) { h.flags |= Pose; h.pose = *options.render_pose; }
    if (options.fov) { h.flags |= Fov; h.fov = *options.fov; }
    if (options.rectify_mesh_id) { h.flags |= Mesh; h.meshId = *options.rectify_mesh_id; }
    for (size_t i = 0; i < haptics.size(); ++i)
        if (haptics[i]) { h.flags |= Left << i; h.haptics[i] = *haptics[i]; }
    if (!ValidFrame(h, limit_))
        return false;
    auto* data = buffers_->frame.data();
    std::memcpy(data, &h, sizeof(h));
    if (h.parameterBytes)
        std::memcpy(data + sizeof(h), picture.parameters.data(), h.parameterBytes);
    std::memcpy(data + sizeof(h) + h.parameterBytes, picture.video.data(), h.videoBytes);
    pending_ = sizeof(h) + h.parameterBytes + h.videoBytes;
    return Flush();
}

bool LinkHomeBridge::ReceiveFrame(Picture& picture, HomeHaptics& haptics)
{
    if (!HasPeer() || listener_ < 0 || !Read(sizeof(FrameHeader)))
        return false;
    FrameHeader h;
    std::memcpy(&h, buffers_->frame.data(), sizeof(h));
    if (h.magic != FrameV1 || !ValidFrame(h, limit_))
    {
        DropPeer();
        return false;
    }
    if (!Read(sizeof(h) + h.parameterBytes + h.videoBytes))
        return false;
    received_ = 0;
    const auto* data = buffers_->frame.data() + sizeof(h);
    picture = {};
    picture.parameters.assign(data, data + h.parameterBytes);
    picture.video.assign(data + h.parameterBytes, data + h.parameterBytes + h.videoBytes);
    // The persistent USB session owns the monotonically increasing XRSP
    // frame index and the mapping into the headset's clock across games.
    picture.options.intra = h.flags & Intra;
    picture.options.picture_height = h.height;
    picture.options.vsync_lead_ns = h.vsyncLead;
    if (h.flags & Pose) picture.options.render_pose = h.pose;
    if (h.flags & Fov) picture.options.fov = h.fov;
    if (h.flags & Mesh) picture.options.rectify_mesh_id = h.meshId;
    haptics = {};
    for (size_t i = 0; i < haptics.size(); ++i)
        if (h.flags & (Left << i)) haptics[i] = h.haptics[i];
    return true;
}

} // namespace oxrsys::link

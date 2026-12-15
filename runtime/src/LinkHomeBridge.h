// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "LinkProtocol.h"

#include <Protocol.h>
#include <array>
#include <memory>
#include <optional>
#include <string>
#include <sys/types.h>

namespace oxrsys::link
{

struct HomeTracking
{
    uint16_t codec = 0;
    uint32_t limit = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint8_t legacy = 0;
    char product[65]{};
    oxr::protocol::TrackingPacket packet{};
};

using HomeHaptics = std::array<std::optional<oxr::protocol::HapticsCommand>, 2>;

// One endpoint per process, owned by its Link worker. Poll advances one
// pending send. Neither direction queues another message behind that send.
class LinkHomeBridge
{
public:
    LinkHomeBridge();
    ~LinkHomeBridge();
    LinkHomeBridge(const LinkHomeBridge&) = delete;
    LinkHomeBridge& operator=(const LinkHomeBridge&) = delete;

    bool Listen(const std::string& path);
    bool Join(const std::string& path);
    void Close();
    void DropPeer();
    bool HasPeer() const { return peer_ >= 0; }
    bool HasPendingSend() const { return pending_ != 0; }
    void Poll();
    bool SendTracking(const HomeTracking& tracking);
    bool ReceiveTracking(HomeTracking& tracking);
    bool SendFrame(const Picture& picture, const HomeHaptics& haptics);
    bool ReceiveFrame(Picture& picture, HomeHaptics& haptics);

private:
    struct Buffers;
    bool Attach(int fd);
    bool Flush();
    bool Read(size_t size);

    int listener_ = -1;
    int peer_ = -1;
    std::string path_;
    dev_t device_{};
    ino_t inode_{};
    std::unique_ptr<Buffers> buffers_;
    size_t sent_ = 0;
    size_t pending_ = 0;
    size_t received_ = 0;
    uint32_t limit_ = 0;
};

} // namespace oxrsys::link

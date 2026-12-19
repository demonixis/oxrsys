// SPDX-License-Identifier: MPL-2.0

#include "QuestHudStream.h"

#include <arpa/inet.h>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>
#include <zlib.h>

namespace oxr
{
namespace
{
constexpr uint32_t kPayloadLimit = 1048576;

uint32_t ReadLE(const uint8_t* p)
{
    return p[0] | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}

void Outline(uint8_t* pixels)
{
    constexpr int width = QuestHudStream::Width;
    constexpr int height = QuestHudStream::Height;
    // Preserve the source alpha above and to the left so the outline never feeds itself.
    uint8_t above[width]{};
    for (int y = 0; y < height; ++y)
    {
        uint8_t left = 0;
        for (int x = 0; x < width; ++x)
        {
            uint8_t* alpha = pixels + (y * width + x) * 4 + 3;
            const uint8_t ink = *alpha;
            uint8_t edge = left > above[x] ? left : above[x];
            if (x + 1 < width && alpha[4] > edge) edge = alpha[4];
            if (y + 1 < height && alpha[width * 4] > edge) edge = alpha[width * 4];
            above[x] = left = ink;
            // Premultiplied black behind the original changes only the uncovered alpha.
            if (edge) *alpha = ink + (edge * 72 * (255 - ink) + 12750) / 25500;
        }
    }
}

bool Decode(std::vector<uint8_t>& compressed, std::unique_ptr<uint8_t[]>& pixels)
{
    constexpr int stride = QuestHudStream::Width * 4;
    constexpr int height = QuestHudStream::Height;
    constexpr int bytes = height * stride;
    if (!pixels) pixels = std::make_unique_for_overwrite<uint8_t[]>(bytes + 1);
    z_stream stream{};
    stream.next_in = compressed.data();
    stream.avail_in = compressed.size();
    stream.next_out = pixels.get();
    stream.avail_out = bytes + 1;
    if (inflateInit2(&stream, MAX_WBITS + 16) != Z_OK) return false;
    const int result = inflate(&stream, Z_FINISH);
    inflateEnd(&stream);
    if (result != Z_STREAM_END || stream.total_out != bytes || stream.avail_in != 0) return false;

    Outline(pixels.get());
    // OpenGL row zero is the bottom of the quad.
    uint8_t row[stride];
    for (int y = 0; y < height / 2; ++y)
    {
        auto* top = pixels.get() + y * stride;
        auto* bottom = pixels.get() + (height - 1 - y) * stride;
        memcpy(row, top, stride);
        memcpy(top, bottom, stride);
        memcpy(bottom, row, stride);
    }
    return true;
}

bool NonBlocking(int fd)
{
    return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0;
}

int Listen()
{
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    const int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(9952);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (NonBlocking(fd) && bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0 &&
        listen(fd, 1) == 0) return fd;
    close(fd);
    return -1;
}

bool Send(int fd, const void* data, size_t length)
{
    auto* p = static_cast<const uint8_t*>(data);
    while (length)
    {
        const ssize_t n = send(fd, p, length, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        length -= n;
        p += n;
    }
    return true;
}
} // namespace

QuestHudStream::~QuestHudStream()
{
    if (!worker_.joinable()) return;
    stopping_ = true;
    Notify({});
    worker_.join();
    close(notices_[0]);
    close(notices_[1]);
}

bool QuestHudStream::Enable()
{
    if (epoch_.load() & 1) return true;
    if (!worker_.joinable())
    {
        if (pipe(notices_) != 0) return false;
        if (!NonBlocking(notices_[0]) || !NonBlocking(notices_[1]))
        {
            close(notices_[0]);
            close(notices_[1]);
            return false;
        }
        worker_ = std::thread(&QuestHudStream::Run, this);
    }
    ++epoch_;
    Notify({});
    return true;
}

void QuestHudStream::Disable()
{
    if (!(epoch_.load() & 1)) return;
    ++epoch_;
    Notify({});
}

void QuestHudStream::LayerReady()
{
    requestedEpoch_ = 0;
    Notify({});
}

bool QuestHudStream::Notify(Notice notice)
{
    // A single nonblocking pipe write is atomic and wakes even a partial header read.
    ssize_t n;
    do
    {
        n = write(notices_[1], &notice, sizeof(notice));
    } while (n < 0 && errno == EINTR);
    return n == sizeof(notice);
}

bool QuestHudStream::Acknowledge(const Stamp& frame)
{
    return Notify({frame.connection, frame.sequence});
}

void QuestHudStream::TakeLatest(Frame& frame)
{
    std::unique_lock lock(mutex_, std::try_to_lock);
    if (!lock || !pending_.sequence) return;
    std::swap(frame, pending_);
    pending_.sequence = 0;
}

bool QuestHudStream::Current(const Stamp& frame) const
{
    return frame.sequence && frame.epoch == epoch_.load() && frame.connection == connected_.load() &&
           frame.sequence >= lastClear_ && (frame.Clear() || Clock::now() < frame.expires);
}

bool QuestHudStream::Wait(int fd, uint32_t epoch, uint32_t connection, int timeout)
{
    pollfd fds[] = {{notices_[0], POLLIN, 0}, {fd, POLLIN, 0}};
    while (!stopping_ && epoch_ == epoch)
    {
        const int result = poll(fds, 2, timeout);
        if (result < 0 && errno == EINTR) continue;
        if (result <= 0 || stopping_ || epoch_ != epoch) return false;
        if (fds[0].revents)
        {
            Notice notice;
            while (read(notices_[0], &notice, sizeof(notice)) == sizeof(notice))
            {
                if (!connection || connection != notice.connection) continue;
                const uint32_t s = notice.sequence;
                const uint8_t ack[] = {'Q', 'H', 'A', '1', uint8_t(s), uint8_t(s >> 8),
                                       uint8_t(s >> 16), uint8_t(s >> 24)};
                if (!Send(fd, ack, sizeof(ack))) return false;
            }
            if (fd < 0) return true;
        }
        if (fds[1].revents) return (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL)) == 0;
    }
    return false;
}

bool QuestHudStream::Read(int fd, Frame& frame, uint8_t* data, size_t length)
{
    while (length)
    {
        if (!Wait(fd, frame.epoch, frame.connection)) return false;
        const ssize_t n = recv(fd, data, length, 0);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n <= 0) return false;
        length -= n;
        data += n;
    }
    return true;
}

void QuestHudStream::Receive(int fd, Frame& frame)
{
    const int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    if (!NonBlocking(fd) || !Send(fd, "QHR1", 4)) return;

    std::vector<uint8_t> compressed;
    const uint32_t epoch = frame.epoch;
    const uint32_t connection = frame.connection;
    uint32_t last = 0;
    while (true)
    {
        frame.epoch = epoch;
        frame.connection = connection;
        uint8_t header[12];
        if (!Read(fd, frame, header, sizeof(header)) || memcmp(header, "QHG1", 4)) return;
        frame.sequence = ReadLE(header + 4);
        const uint32_t length = ReadLE(header + 8);
        if (frame.sequence <= last || (!last && frame.sequence != 1) || length > kPayloadLimit) return;
        last = frame.sequence;
        if (length)
        {
            compressed.resize(length);
            if (!Read(fd, frame, compressed.data(), length)) return;
            frame.expires = Clock::now() + std::chrono::milliseconds(600);
            if (!Decode(compressed, frame.pixels)) return;
        }
        else
        {
            frame.expires = {};
            lastClear_ = frame.sequence;
        }
        if (stopping_ || epoch_ != epoch) return;
        std::lock_guard lock(mutex_);
        std::swap(frame, pending_);
    }
}

void QuestHudStream::Run()
{
    uint32_t connection = 0;
    uint32_t readyEpoch = 0;
    Frame frame;
    while (!stopping_)
    {
        const uint32_t epoch = epoch_;
        if (!(epoch & 1))
        {
            Wait(-1, epoch, 0);
            continue;
        }
        const int listener = Listen();
        if (listener < 0)
        {
            Wait(-1, epoch, 0, 500);
            continue;
        }
        while (Wait(listener, epoch, 0))
        {
            // Keep an idle listener cheap and accept only once the swapchain is usable.
            if (readyEpoch != epoch)
            {
                requestedEpoch_ = epoch;
                while (requestedEpoch_ == epoch)
                {
                    if (!Wait(-1, epoch, 0)) break;
                }
                if (stopping_ || epoch_ != epoch || requestedEpoch_ == epoch) break;
                readyEpoch = epoch;
            }
            const int fd = accept(listener, nullptr, nullptr);
            if (fd < 0) continue;
            frame.epoch = epoch;
            frame.connection = ++connection;
            lastClear_ = 0;
            connected_ = connection;
            Receive(fd, frame);
            connected_ = 0;
            close(fd);
        }
        close(listener);
    }
}
} // namespace oxr

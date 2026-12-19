// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <memory>
#include <mutex>
#include <thread>

namespace oxr
{
class QuestHudStream
{
public:
    static constexpr int Width = 1920;
    static constexpr int Height = 1080;
    using Clock = std::chrono::steady_clock;

    struct Stamp
    {
        uint32_t epoch = 0;
        uint32_t connection = 0;
        uint32_t sequence = 0;
        Clock::time_point expires{};
        bool Clear() const { return expires == Clock::time_point{}; }
    };

    struct Frame : Stamp
    {
        std::unique_ptr<uint8_t[]> pixels;
    };

    ~QuestHudStream();
    bool Enable();
    void Disable();
    bool NeedsLayer() const { return requestedEpoch_ == epoch_.load(); }
    void LayerReady();
    void TakeLatest(Frame& frame);
    bool Current(const Stamp& frame) const;
    bool Acknowledge(const Stamp& frame);

private:
    struct Notice
    {
        uint32_t connection;
        uint32_t sequence;
    };

    bool Notify(Notice notice);
    void Run();
    bool Wait(int fd, uint32_t epoch, uint32_t connection, int timeout = -1);
    bool Read(int fd, Frame& frame, uint8_t* data, size_t length);
    void Receive(int fd, Frame& frame);

    // Odd epochs are live. A quick disable/enable must still retire the old socket.
    std::atomic<uint32_t> epoch_{0};
    std::atomic<uint32_t> requestedEpoch_{0};
    std::atomic<uint32_t> connected_{0};
    std::atomic<uint32_t> lastClear_{0};
    std::atomic<bool> stopping_{false};
    int notices_[2] = {-1, -1};
    std::thread worker_;
    std::mutex mutex_;
    Frame pending_;
};
} // namespace oxr

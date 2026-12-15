// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "LinkDiscovery.h"
#include "LinkIpc.h"
#include "LinkUsbTransport.h"

#include <chrono>

namespace oxrsys::link
{

// An idle headset may stay listed as long as it answers clock pings.
// Once the wearer presses Launch, clock traffic cannot stand in for video.
struct LinkUsbDeadlines
{
    using Time = std::chrono::steady_clock::time_point;
    Time control = Time::max();
    Time launch = Time::max();

    void BeginLaunch(Time now)
    {
        if (launch == Time::max())
            launch = now + std::chrono::seconds(10);
    }

    bool Expired(Time now) const { return now >= control || now >= launch; }
};

// The USB worker owns both interfaces. Poll processes one Highwind transfer
// at a time so that a legacy XRSP launch can still take priority.
class LinkUsbSession
{
public:
    enum class Goal { Pair, Lookup, Invite, Basic, AlphaProbe };
    enum class State { Closed, Waiting, Negotiating, Confirmed, Failed };
    ~LinkUsbSession();
    bool Open(const UsbTransport& xrsp, Goal goal, uint32_t width = 0, uint32_t height = 0);
    State Poll(int timeoutMs);
    bool Close();
    State GetState() const { return state_; }
    bool LaunchRequested() const { return deadlines_.launch != Clock::time_point::max(); }
    const LinkDisplay& Display() const { return ipc_.Display(); }

private:
    using Bytes = std::vector<uint8_t>;
    using Clock = std::chrono::steady_clock;
    bool Send(std::span<const uint8_t> data);
    bool Receive(std::span<const uint8_t> packet, Clock::time_point now);
    bool Disconnect();

    UsbTransport usb_;
    LinkDiscovery discovery_;
    LinkIpc ipc_;
    Goal goal_ = Goal::Basic;
    State state_ = State::Closed;
    LinkUsbDeadlines deadlines_;
    bool reachedGoal_ = false;
    bool awaitingClock_ = false;
    unsigned reportedMessages_ = 0;
    uint32_t videoWidth_ = 0;
    uint32_t videoHeight_ = 0;
    std::array<uint8_t, 16 * 1024> data_;
    std::vector<Bytes> replies_;
};

} // namespace oxrsys::link

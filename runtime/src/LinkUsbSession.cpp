// SPDX-License-Identifier: MPL-2.0

#include "LinkUsbSession.h"

#include <libkern/OSByteOrder.h>
#include <spdlog/fmt/ranges.h>
#include <spdlog/spdlog.h>

#include <algorithm>

namespace oxrsys::link
{
using namespace std::chrono;
using Control = LinkDiscovery::Control;
using Phase = LinkDiscovery::State;

LinkUsbSession::~LinkUsbSession()
{
    Close();
}

bool LinkUsbSession::Open(const UsbTransport& xrsp, Goal goal, uint32_t width, uint32_t height)
{
    Close();
    if (!usb_.OpenHighwind(xrsp))
        return false;
    goal_ = goal;
    videoWidth_ = width;
    videoHeight_ = height;
    deadlines_ = {};
    state_ = State::Waiting;
    ipc_ = {};
    reachedGoal_ = false;
    awaitingClock_ = false;
    reportedMessages_ = 0;
    return true;
}

bool LinkUsbSession::Send(std::span<const uint8_t> data)
{
    return data.empty() || usb_.Write(data.data(), data.size(), 50);
}

LinkUsbSession::State LinkUsbSession::Poll(int timeoutMs)
{
    if (state_ == State::Closed || state_ == State::Failed)
        return state_;
    const int n = usb_.Read(data_.data(), data_.size(), timeoutMs);
    const auto now = Clock::now();
    if (n < 0 || deadlines_.Expired(now) ||
        (n > 0 && !Receive(std::span(data_).first(n), now)))
        state_ = State::Failed;
    return state_;
}

bool LinkUsbSession::Receive(std::span<const uint8_t> packet, Clock::time_point now)
{
    if (state_ == State::Waiting)
    {
        if (packet.size() != 1)
            return true; // Discard residual transfers until the one-byte greeting.
        if (!discovery_.Initialize())
        {
            spdlog::warn("Quest Link: could not initialize USB identity. Check the OXRSys link-host-id file.");
            return false;
        }
        state_ = State::Negotiating;
        deadlines_.control = now + 15s;
    }
    if (discovery_.GetState() != Phase::Paired)
    {
        if (!discovery_.Receive(packet, replies_))
            return false;
        // A greeting response comprises many one-byte USB transfers.
        const auto stop = now + 500ms;
        for (const auto& reply : replies_)
            if (Clock::now() >= stop || !Send(reply))
                return false;
        if (discovery_.GetState() == Phase::Paired && goal_ == Goal::Pair)
            state_ = State::Confirmed;
        return true;
    }

    Bytes reply;
    const auto ns = duration_cast<nanoseconds>(now.time_since_epoch()).count();
    const auto event = discovery_.ReceiveControl(packet, ns, reply);
    // Identify the launch handoff without retaining packet contents, handles,
    // transport IDs or client metadata. Stop logging after the first burst.
    if (reachedGoal_ && reportedMessages_ < 16 && packet.size() >= 8 &&
        (event == Control::Invalid || event == Control::Data || event == Control::Disconnected))
    {
        ++reportedMessages_;
        const auto topic = OSReadBigInt32(packet.data(), 4);
        const auto body = packet.subspan(8);
        if (event == Control::Data && body.size() >= 50 && OSReadLittleInt64(body.data(), 2) == 32 &&
            OSReadLittleInt64(body.data(), 10) == body.size() - 50 && body[18] == 62)
            spdlog::info("Quest Link: DISCO topic {} IPC kind {} method {:08x} ({} bytes)",
                         topic, OSReadLittleInt32(body.data(), 19), OSReadLittleInt32(body.data(), 40), body.size());
        else
            spdlog::info("Quest Link: DISCO {} on topic {} ({} bytes)",
                         event == Control::Disconnected ? "disconnect" : "transfer", topic, body.size());
    }
    if (event == Control::Invalid || !Send(reply) || event == Control::Disconnected)
        return false;
    if (event == Control::Ping && reachedGoal_)
        awaitingClock_ = true;
    if (event == Control::Clock && awaitingClock_ && discovery_.HasTopics())
    {
        if (goal_ != Goal::AlphaProbe)
            state_ = State::Confirmed;
        awaitingClock_ = false;
        deadlines_.control = now + 5s;
    }

    constexpr uint32_t clientTopic = 1;
    if (event != Control::Data || OSReadBigInt32(packet.data(), 4) != clientTopic)
        return true;
    const auto body = packet.subspan(8);
    if (reachedGoal_)
    {
        // The pre-streaming UI waits synchronously for this lookup. Silence
        // can leave it blocked until the cable is disconnected.
        if (ipc_.DeclineUnavailableLookup(body, reply))
        {
            if (reportedMessages_ < 16)
                spdlog::info("Quest Link: declined unavailable service lookup");
            return Send(LinkMessage(clientTopic, reply));
        }
        if (ipc_.ReceiveCommand(body, reply))
        {
            if (!Send(LinkMessage(clientTopic, reply)))
                return false;
            if (videoWidth_ && videoHeight_)
            {
                const auto event = ipc_.StartVideo(videoWidth_, videoHeight_);
                if (event.empty() || !Send(LinkMessage(clientTopic, event)))
                    return false;
                spdlog::info("Quest Link: requested USB video buffers for {}x{}", videoWidth_, videoHeight_);
                // Subsequent telemetry still needs a receipt, never another
                // request to create the same channel.
                videoWidth_ = videoHeight_ = 0;
            }
            return true;
        }
        // Only XRSP can carry video. Once the headset requests DISCO
        // buffers, close cleanly instead of leaving its setup call pending.
        if (ipc_.ReceiveVideoSetup(body))
        {
            spdlog::warn("Quest Link: this headset requires unsupported DISCO video buffers");
            return false;
        }
        if (!ipc_.ReceiveStreaming(body, reply))
            return !ipc_.StreamingFailed(); // Ignore traffic from unrelated clients.
        deadlines_.BeginLaunch(now);
        if (reply.empty() || !Send(LinkMessage(clientTopic, reply)))
            return false;
        if (ipc_.StreamingInvitationReceived())
        {
            const auto& display = ipc_.Display();
            spdlog::info("Quest Link: video offer, alpha modes [{}], image processing [{}]",
                         fmt::join(display.offeredAlphaModes, ", "), fmt::join(display.offeredImageProcessingModes, ", "));
            const auto acceptance = ipc_.AcceptStreaming(goal_ == Goal::AlphaProbe
                ? LinkIpc::VideoMode::ProbeAlpha : LinkIpc::VideoMode::Opaque);
            if (acceptance.empty() || !Send(LinkMessage(clientTopic, acceptance)))
                return false;
            spdlog::info("Quest Link: sent video format proposal, waiting for confirmation");
        }
        else if (ipc_.StreamingAccepted())
        {
            if (goal_ == Goal::AlphaProbe)
                state_ = State::Confirmed;
            spdlog::info("Quest Link: video format confirmed, no media channel yet");
        }
        else
            spdlog::info("Quest Link: LinkStreamingClient {}", ipc_.StreamingClientReady() ? "ready" : "connected");
        return true;
    }
    if (ipc_.Negotiated() && goal_ == Goal::Lookup)
    {
        reachedGoal_ = LinkIpc::IsLinkServerRequest(body);
        return true;
    }
    const bool received = ipc_.Negotiated() ? ipc_.ReceiveService(body, reply) : ipc_.Receive(body, reply);
    if (!received || (!reply.empty() && !Send(LinkMessage(clientTopic, reply))))
        return false;
    if (!ipc_.InvitationReceived())
        return true;
    if (goal_ == Goal::Invite || ipc_.BasicAccepted())
    {
        // Require a new round trip after the last response was written.
        reachedGoal_ = true;
        return true;
    }
    const auto acceptance = ipc_.AcceptBasic();
    return !acceptance.empty() && Send(LinkMessage(clientTopic, acceptance));
}

bool LinkUsbSession::Disconnect()
{
    const auto close = discovery_.BeginClose();
    if (close.empty() || !Send(close))
        return false;
    const auto deadline = Clock::now() + 400ms;
    Bytes ack;
    while (true)
    {
        const auto remaining = duration_cast<milliseconds>(deadline - Clock::now());
        if (remaining <= 0ms)
            return false;
        const int n = usb_.Read(data_.data(), data_.size(), int(std::min(50ms, remaining).count()));
        if (n < 0)
            return false;
        if (n > 0 && discovery_.ReceiveControl(std::span(data_).first(n), 0, ack) == Control::Disconnected)
            return !ack.empty() && Send(ack);
    }
}

bool LinkUsbSession::Close()
{
    if (state_ == State::Closed)
        return true;
    const bool clean = state_ == State::Waiting || discovery_.GetState() != Phase::Paired || Disconnect();
    usb_.Close();
    state_ = State::Closed;
    deadlines_ = {};
    data_.fill(0);
    replies_.clear();
    ipc_ = {};
    return clean;
}

} // namespace oxrsys::link

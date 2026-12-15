// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstdint>
#include <span>
#include <string>
#include <vector>

namespace oxrsys::link
{

struct LinkDisplay
{
    uint32_t panelWidth = 0;
    uint32_t panelHeight = 0;
    uint32_t maxDecodeWidth = 0;
    uint32_t maxDecodeHeight = 0;
    std::vector<uint32_t> refreshRates;
    uint32_t h264Slices = 0;
    uint32_t h265Slices = 0;
    // Raw Streaming invitation values. An offer does not enable a mode.
    std::vector<uint16_t> offeredAlphaModes;
    std::vector<uint16_t> offeredImageProcessingModes;
};

// One client-initiated RuntimeIPC negotiation on a paired Highwind topic.
// Both spans on the wire exclude the outer USB channel envelope.
class LinkIpc
{
public:
    bool Receive(std::span<const uint8_t> body, std::vector<uint8_t>& reply);
    bool Negotiated() const { return state_ == State::Negotiated; }
    // Validate the requested service without retaining peer or session IDs.
    static bool IsLinkServerRequest(std::span<const uint8_t> body);
    // Diagnostic control endpoint only. Receipt of an invitation does
    // not constitute acceptance or start a streaming session.
    bool ReceiveService(std::span<const uint8_t> body, std::vector<uint8_t>& reply);
    bool ClientReady() const { return service_ == Service::Ready || InvitationReceived(); }
    bool InvitationReceived() const
    {
        return service_ == Service::Invited || service_ == Service::AwaitingAck || BasicAccepted();
    }
    const LinkDisplay& Display() const { return display_; }
    // Explicit, one-shot USB pre-stream event. The client must confirm
    // the same flow before the control session is established.
    std::vector<uint8_t> AcceptBasic();
    bool BasicAccepted() const { return service_ == Service::Accepted; }
    // Unblock the headset's synchronous lookup without exposing an optional service.
    bool DeclineUnavailableLookup(std::span<const uint8_t> body, std::vector<uint8_t>& reply) const;
    // The built-in Link app opens a separate client on the same transport
    // after the user selects Launch. It has its own handle and call counter.
    bool ReceiveStreaming(std::span<const uint8_t> body, std::vector<uint8_t>& reply);
    bool ReceiveCommand(std::span<const uint8_t> body, std::vector<uint8_t>& reply);
    bool StreamingClientReady() const
    {
        return stream_ != Stream::Lookup && stream_ != Stream::Client && !StreamingFailed();
    }
    bool StreamingFailed() const { return stream_ == Stream::Failed; }
    bool StreamingInvitationReceived() const { return stream_ == Stream::Invited; }
    enum class VideoMode { Opaque, ProbeAlpha };
    std::vector<uint8_t> AcceptStreaming(VideoMode mode = VideoMode::Opaque);
    bool StreamingAccepted() const { return stream_ == Stream::Accepted; }
    // One opaque channel proposal after command delivery. A proposal
    // alone does not confirm video reception.
    std::vector<uint8_t> StartVideo(uint32_t width, uint32_t height);
    // Validate a setup request only. No stream is created or acknowledged.
    bool ReceiveVideoSetup(std::span<const uint8_t> body);

private:
    enum class State { Offer, Confirmation, Negotiated, Failed };
    enum class Service { Initial, Bound, Registry, Client, Ready, Invited, AwaitingAck, Accepted, Failed };
    enum class Stream { Lookup, Client, Ready, Invited, AwaitingAck, Accepted, Failed };
    enum class Video { Inactive, AwaitingCommand, Ready, Announced, Requested };
    Stream stream_ = Stream::Lookup;
    Video video_ = Video::Inactive;
    State state_ = State::Offer;
    uint8_t offered_ = 0;
    Service service_ = Service::Initial;
    uint64_t handle_ = 0;
    uint32_t sequence_ = 0;
    uint64_t streamingHandle_ = 0;
    uint32_t streamingSequence_ = 0;
    LinkDisplay display_;
    std::string flow_;
};

} // namespace oxrsys::link

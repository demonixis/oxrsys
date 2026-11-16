// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstddef>
#include <cstdint>

// Framing of the Wi-Fi peer-to-peer link (wifi_peer_to_peer). Each datagram on the link is a
// one-byte channel tag followed by the unmodified datagram the existing UDP protocol carries on
// that channel's port, so the protocol itself stays unchanged.
namespace oxrsys::peer_to_peer
{

enum class Channel : uint8_t
{
    Video = 0x01,    // server to client, the datagrams sent to client port 9944
    Tracking = 0x02, // client to server, the datagrams sent to server port 9945
    Control = 0x03,  // both directions, server port 9946 and the client's control source port
};

constexpr size_t kTagSize = 1;

// Frames a datagram whose bytes already sit at frame + kTagSize, so it is never copied.
// Returns the framed size.
inline size_t FrameInPlace(uint8_t* frame, Channel channel, size_t datagramSize)
{
    frame[0] = static_cast<uint8_t>(channel);
    return kTagSize + datagramSize;
}

// Splits a framed datagram into its channel and the original datagram. False for an empty
// datagram or an unknown tag.
inline bool Unframe(const uint8_t* frame, size_t frameSize, Channel& channel,
                    const uint8_t*& datagram, size_t& datagramSize)
{
    if (frameSize <= kTagSize)
    {
        return false;
    }
    const uint8_t tag = frame[0];
    if (tag != static_cast<uint8_t>(Channel::Video) &&
        tag != static_cast<uint8_t>(Channel::Tracking) &&
        tag != static_cast<uint8_t>(Channel::Control))
    {
        return false;
    }
    channel = static_cast<Channel>(tag);
    datagram = frame + kTagSize;
    datagramSize = frameSize - kTagSize;
    return true;
}

// How long the server holds back its Wi-Fi discovery answers after starting, unless the link's
// Bonjour service is advertised sooner. A headset that hears a Wi-Fi server before it can see the
// link connects over Wi-Fi and stays there for the session.
constexpr int64_t kWifiDiscoveryHoldNs = 2'000'000'000;

inline bool WifiDiscoveryHeld(bool linkAdvertised, int64_t nowNs, int64_t holdUntilNs)
{
    return !linkAdvertised && nowNs < holdUntilNs;
}

} // namespace oxrsys::peer_to_peer

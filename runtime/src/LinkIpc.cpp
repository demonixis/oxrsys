// SPDX-License-Identifier: MPL-2.0

#include "LinkIpc.h"

#include <Security/SecRandom.h>
#include <libkern/OSByteOrder.h>
#include <unistd.h>
#include <uuid/uuid.h>
#include <spdlog/spdlog.h>

#include <algorithm>
#include <string_view>

namespace oxrsys::link
{
namespace
{
using View = std::span<const uint8_t>;
constexpr size_t HeaderOffset = 2 + 2 * sizeof(uint64_t);
constexpr size_t HeaderSize = 8;
constexpr size_t PayloadOffset = HeaderOffset + HeaderSize;
constexpr uint32_t Marker = 0xff753234;
constexpr uint16_t Version = 2;
constexpr uint16_t ClientOffer = 1, ServerOffer = 2, Confirmation = 3;
constexpr std::string_view Transport = "OXRSys";
constexpr size_t CallHeaderSize = 32;
constexpr size_t CallPayload = HeaderOffset + CallHeaderSize;

constexpr uint32_t TypeId(std::string_view name)
{
    uint32_t value = 5381;
    for (char c : name)
        value = value * 33 + uint8_t(c);
    return value;
}

constexpr uint32_t ReadyResponse = TypeId("NotifyClientIsReadyResponse");
constexpr uint32_t NotifyReady = TypeId("notifyClientIsReady") ^ TypeId("Void") ^ ReadyResponse;
constexpr uint32_t InviteResponse = TypeId("SessionGotInvitedResponse");
constexpr uint32_t GotInvited = TypeId("sessionGotInvited") ^ TypeId("InviteMessage") ^ InviteResponse;
constexpr uint32_t AckResponse = TypeId("sessionInviteOkAckResponse");
constexpr uint32_t InviteAck = TypeId("sessionInviteOkAck") ^ TypeId("::xrs::XrsInviteAck") ^ AckResponse;
constexpr uint32_t CommandResponse = TypeId("CommandGotDeliveredResponse");
constexpr uint32_t CommandDelivered = TypeId("commandGotDelivered") ^ TypeId("::xrs::XrsCommandData") ^ CommandResponse;
constexpr uint32_t Basic = 1;
constexpr uint32_t Streaming = 3;
constexpr uint32_t RefreshHz = 72;
constexpr uint32_t SliceCount = 5;

// A single Highwind fragment wraps the two RuntimeIPC buffers. Read both
// sizes independently before making any subspan from an inbound transfer.
bool SingleFragment(View body, size_t headerSize)
{
    const size_t offset = HeaderOffset + headerSize;
    return body.size() >= offset && body[0] == 0 && body[1] == 0 &&
           OSReadLittleInt64(body.data(), 2) == headerSize &&
           OSReadLittleInt64(body.data(), 10) == body.size() - offset;
}

bool MatchesString(View field, std::string_view value)
{
    return field.size() == value.size() + 4 && OSReadLittleInt32(field.data(), 0) == value.size() &&
           std::equal(value.begin(), value.end(), field.begin() + 4);
}

bool IsCall(View body, uint32_t kind, uint32_t method)
{
    if (!SingleFragment(body, CallHeaderSize))
        return false;
    const auto header = body.subspan(HeaderOffset, CallHeaderSize);
    return header[0] == 2 * (CallHeaderSize - 1) && OSReadLittleInt32(header.data(), 1) == kind &&
           OSReadLittleInt32(header.data(), 5) == body.size() - CallPayload &&
           OSReadLittleInt64(header.data(), 9) != 0 &&
           (kind == 4 ? OSReadLittleInt32(header.data(), 18) == 0 : OSReadLittleInt32(header.data(), 18) != 0) &&
           OSReadLittleInt32(header.data(), 22) == method && header[27] == 0;
}

// Compact lengths in a single USB fragment fit in at most three bytes.
bool ReadCount(View& data, size_t& count)
{
    count = 0;
    for (unsigned shift = 0; shift <= 14 && !data.empty(); shift += 7)
    {
        const uint8_t byte = data.front();
        data = data.subspan(1);
        count |= size_t(byte & 0x7f) << shift;
        if (!(byte & 0x80))
            return shift == 0 || byte != 0;
    }
    return false;
}

bool ReadStructure(View& data, View& fields)
{
    size_t length;
    if (!ReadCount(data, length) || (length & 1) || length / 2 > data.size())
        return false;
    fields = data.first(length / 2);
    data = data.subspan(length / 2);
    return true;
}

bool SkipString(View& data)
{
    size_t length;
    if (!ReadCount(data, length) || length > data.size())
        return false;
    data = data.subspan(length);
    return true;
}

// The v1 timing vector has a shared layout for its fixed-size elements.
// Ignore unknown optional layouts. A slice count describes the peer's
// offer and does not guarantee that another count can be negotiated.
void ReadVideoCapabilities(View data, LinkDisplay& display)
{
    constexpr size_t timingBytes = 26;
    size_t count;
    if (!ReadCount(data, count) || count == 0 || count > 32 ||
        data.size() < 2 + count * timingBytes + 4 ||
        OSReadLittleInt16(data.data(), 0) != (timingBytes * 2 + 1))
        return;
    data = data.subspan(2 + count * timingBytes + 4); // Skip timings and color space.
    View caps, avc, hevc, av1;
    if (!ReadStructure(data, caps) || !data.empty() || !ReadCount(caps, count) ||
        count * sizeof(uint16_t) > caps.size())
        return;
    const auto codecs = caps.first(count * sizeof(uint16_t));
    caps = caps.subspan(codecs.size());
    if (!ReadStructure(caps, avc) || !ReadStructure(caps, hevc) || !ReadStructure(caps, av1) ||
        !caps.empty() || avc.size() != 6 || hevc.size() != 6 || av1.size() != 6)
        return;
    for (size_t i = 0; i < count; ++i)
    {
        const auto codec = OSReadLittleInt16(codecs.data(), 2 * i);
        if (codec == 0 && OSReadLittleInt16(avc.data(), 0) == 1)
            display.h264Slices = OSReadLittleInt32(avc.data(), 2);
        if (codec == 1 && OSReadLittleInt16(hevc.data(), 0) == 1)
            display.h265Slices = OSReadLittleInt32(hevc.data(), 2);
    }
}

bool ReadDimensions(View hmd, LinkDisplay& display)
{
    if (hmd.size() < 2)
        return false;
    hmd = hmd.subspan(2); // Product enum.
    View edid, panel, left, right;
    if (!SkipString(hmd) || !SkipString(hmd) ||
        !ReadStructure(hmd, edid) || edid.size() != 8 ||
        !ReadStructure(hmd, panel) || panel.size() != 8 || hmd.size() < 4)
        return false;
    hmd = hmd.subspan(4); // Default refresh rate.
    if (!ReadStructure(hmd, left) || left.empty() || !ReadStructure(hmd, right) || right.empty())
        return false;
    constexpr size_t optics = 6 * sizeof(float);
    if (hmd.size() < optics + 8)
        return false;
    display.panelWidth = OSReadLittleInt32(panel.data(), 0);
    display.panelHeight = OSReadLittleInt32(panel.data(), 4);
    display.maxDecodeWidth = OSReadLittleInt32(hmd.data(), optics);
    display.maxDecodeHeight = OSReadLittleInt32(hmd.data(), optics + 4);
    for (auto dimension : {display.panelWidth, display.panelHeight, display.maxDecodeWidth, display.maxDecodeHeight})
    {
        if (dimension == 0 || dimension > 65535)
            return false;
    }
    if (hmd.size() > optics + 10)
        ReadVideoCapabilities(hmd.subspan(optics + 10), display); // After the shutter type.
    return true;
}

bool ValidUuid(View text)
{
    if (text.size() != 36)
        return false;
    char value[37]{};
    std::copy(text.begin(), text.end(), value);
    uuid_t uuid;
    return uuid_parse(value, uuid) == 0 && !uuid_is_null(uuid);
}

// Only wired invitations without additional pairing data are eligible.
// Keep the final correlation UUID until the matching acknowledgement.
std::string ReadFlow(View data, uint32_t type, LinkDisplay& display, bool reuseUsb)
{
    constexpr std::string_view usb = "highwind_Usb_";
    constexpr size_t transportLength = usb.size() + 36;
    constexpr size_t metadata = 2 * sizeof(uint64_t) + sizeof(uint32_t);
    const auto fields = data;
    const auto reject = [&](const char* stage) {
        if (type == Streaming)
        {
            // Report the layout once on failure. Markers in opaque fields
            // are diagnostic only and never substitute for typed parsing.
            const auto marker = std::search(fields.begin(), fields.end(), usb.begin(), usb.end());
            const auto offset = marker - fields.begin();
            const bool endpoint = marker != fields.end() && offset > 0 && fields[offset - 1] == transportLength &&
                                  fields.size() - offset >= transportLength &&
                                  ValidUuid(fields.subspan(offset + usb.size(), 36));
            const bool finalId = fields.size() >= 37 && fields[fields.size() - 37] == 36 && ValidUuid(fields.last(36));
            spdlog::warn("Quest Link: video flow rejected at {} (offset {}/{}, USB endpoint offset {}, final UUID {})",
                         stage, fields.size() - data.size(), fields.size(), endpoint ? offset - 1 : -1, finalId);
        }
        return std::string{};
    };
    if (data.size() < 5 || data[0] != 0 || data[1] > (type == Basic ? 0 : 1))
        return reject("pairing fields");
    data = data.subspan(2);
    // Only the Streaming invitation may contain options. Keep views until
    // the complete transport and flow have been validated.
    const auto readOptions = [&](View& options) {
        size_t count;
        if (!ReadCount(data, count) || (type == Basic && count) || count > data.size() / 2)
            return false;
        options = data.first(count * sizeof(uint16_t));
        data = data.subspan(options.size());
        return true;
    };
    View camera, alpha, processing;
    if (!readOptions(camera) || !readOptions(alpha) || !readOptions(processing))
        return reject("option lists");
    // On v210 the second invitation reuses the established USB transport.
    // Basic still requires an explicit USB endpoint, and a nonempty endpoint
    // must always match the typed USB layout, even on a reused connection.
    if (reuseUsb && !data.empty() && data.front() == 0)
    {
        if (data.size() < 1 + metadata)
            return reject("stream metadata");
        data = data.subspan(1 + metadata);
    }
    else
    {
        if (data.size() < 1 + transportLength + metadata || data.front() != transportLength ||
            !std::equal(usb.begin(), usb.end(), data.begin() + 1) ||
            !ValidUuid(data.subspan(1 + usb.size(), 36)))
            return reject("USB transport");
        data = data.subspan(1 + transportLength + metadata);
    }
    // Skip launch metadata, tokens and diagnostics without copying them.
    for (int i = 0; i < 5; ++i)
        if (!SkipString(data))
            return reject("launch metadata");
    if (data.size() != 37 || data.front() != 36 || !ValidUuid(data.subspan(1)))
        return reject("flow identifier");
    const auto copyModes = [](View options, std::vector<uint16_t>& modes) {
        modes.resize(options.size() / sizeof(uint16_t));
        for (size_t i = 0; i < modes.size(); ++i)
            modes[i] = OSReadLittleInt16(options.data(), i * sizeof(uint16_t));
    };
    copyModes(alpha, display.offeredAlphaModes);
    copyModes(processing, display.offeredImageProcessingModes);
    return std::string(data.begin() + 1, data.end());
}

bool ReadInvitation(View data, LinkDisplay& display, std::string& flow, uint32_t type)
{
    LinkDisplay parsed;
    View message, invite, features, device, channels, hmd;
    if (!ReadStructure(data, message) || !data.empty() ||
        !ReadStructure(message, invite) || !ReadStructure(message, features) ||
        !ReadStructure(message, device) || !ReadStructure(message, channels) || !message.empty() ||
        !ReadStructure(device, hmd) || !ReadDimensions(hmd, parsed) || channels.empty() ||
        (type == Basic && (channels.size() != 1 || channels[0] != 0)))
        return false;

    size_t count;
    if (!ReadCount(features, count) || features.size() != count * sizeof(uint16_t))
        return false;
    if (invite.size() < 4 || OSReadLittleInt32(invite.data(), 0) != type)
        return false;
    invite = invite.subspan(4);
    if (!SkipString(invite) || invite.size() < 16)
        return false;
    // The word after the serial matches XRSP HELLO d1. The Quest 3S
    // sends 1 in Basic and 31 in Streaming. The version range follows the rates.
    const auto helloWord = OSReadLittleInt64(invite.data(), 0);
    if (helloWord != 1 && !(type == Streaming && helloWord == 31))
        return false;
    invite = invite.subspan(16); // HELLO word and OS build.
    if (!SkipString(invite) || invite.size() < 8)
        return false;
    invite = invite.subspan(8); // Client build.
    if (!SkipString(invite) || !ReadCount(invite, count) || !count || count > 32 ||
        invite.size() < (count + 3) * sizeof(uint32_t))
        return false;

    auto& supported = parsed.refreshRates;
    for (size_t i = 0; i < count; ++i)
    {
        const auto hz = OSReadLittleInt32(invite.data(), i * sizeof(uint32_t));
        if (hz < 30 || hz > 240 || std::find(supported.begin(), supported.end(), hz) != supported.end())
            return false;
        supported.push_back(hz);
    }
    const auto versions = invite.subspan(count * 4);
    const auto launch = OSReadLittleInt32(versions.data(), 0);
    const auto current = OSReadLittleInt32(versions.data(), 4);
    const auto minimum = OSReadLittleInt32(versions.data(), 8);
    bool reuseUsb = false;
    if (type == Streaming)
    {
        spdlog::info("Quest Link: video invite ({} Hz, versions {}-{}, {} features, {} channels, {} channel bytes)",
                     launch, minimum, current, features.size() / 2, channels.front(), channels.size());
        // A fixed-width vector shares one compact descriptor. Report only
        // channel numbers and allocation sizes, never peer or session data.
        if (channels.size() == 3 + 12u * channels.front() && channels.front() <= 16 &&
            OSReadLittleInt16(channels.data(), 1) == 25)
        {
            // ReceiveStreaming is reachable only after the Basic USB
            // invitation has been acknowledged on this same connection.
            reuseUsb = helloWord == 31 && current == 1 && launch == RefreshHz && channels.front() > 0;
            uint32_t previous = 0;
            for (size_t i = 3; i < channels.size(); i += 12)
            {
                const auto channel = OSReadLittleInt32(channels.data(), i);
                if (i == 3 ? channel != 0 : channel <= previous)
                    reuseUsb = false;
                previous = channel;
                spdlog::info("Quest Link: channel {} requests {} buffers of {} bytes",
                             OSReadLittleInt32(channels.data(), i), OSReadLittleInt32(channels.data(), i + 8),
                             OSReadLittleInt32(channels.data(), i + 4));
            }
        }
    }
    if ((!launch || (type == Streaming && launch == RefreshHz)) && minimum == 0 &&
        (type == Streaming || current == 0))
        flow = ReadFlow(versions.subspan(12), type, parsed, reuseUsb);
    display = std::move(parsed);
    return true;
}

bool MatchesAck(View data, std::string_view flow, uint32_t type)
{
    View ack;
    if (!ReadStructure(data, ack) || !data.empty() || ack.size() < 6 ||
        OSReadLittleInt32(ack.data(), 0) != type || ack[4] != (type == Streaming ? 1 : 0))
        return false;
    ack = ack.subspan(5);
    if (type == Streaming)
    {
        View timing;
        if (!ReadStructure(ack, timing) || timing.size() != 26 || OSReadLittleInt32(timing.data(), 0) != RefreshHz ||
            timing[4] != 32 || timing[21] != 8)
            return false;
    }
    if (ack.empty())
        return false;
    return !flow.empty() && ack.size() == flow.size() + 1 && ack.front() == flow.size() &&
           std::equal(flow.begin(), flow.end(), ack.begin() + 1);
}

void AppendWord(std::vector<uint8_t>& bytes, uint32_t value)
{
    const auto offset = bytes.size();
    bytes.resize(offset + 4);
    OSWriteLittleInt32(bytes.data(), offset, value);
}

void AppendCompact(std::vector<uint8_t>& bytes, size_t value)
{
    while (value >= 128)
    {
        bytes.push_back(uint8_t(value & 127) | 128);
        value >>= 7;
    }
    bytes.push_back(uint8_t(value));
}

void AppendText(std::vector<uint8_t>& bytes, std::string_view text)
{
    AppendCompact(bytes, text.size());
    bytes.insert(bytes.end(), text.begin(), text.end());
}

void AppendStructure(std::vector<uint8_t>& bytes, View fields)
{
    AppendCompact(bytes, fields.size() * 2);
    bytes.insert(bytes.end(), fields.begin(), fields.end());
}

void SetCallSize(std::vector<uint8_t>& packet)
{
    OSWriteLittleInt64(packet.data(), 10, packet.size() - CallPayload);
    OSWriteLittleInt32(packet.data(), HeaderOffset + 5, packet.size() - CallPayload);
}

std::vector<uint8_t> ClientEvent(uint64_t handle, uint32_t name, uint32_t type, View message)
{
    std::vector<uint8_t> event(CallPayload);
    OSWriteLittleInt64(event.data(), 2, CallHeaderSize);
    event[HeaderOffset] = 2 * (CallHeaderSize - 1);
    OSWriteLittleInt32(event.data(), HeaderOffset + 1, 11); // RuntimeIPC client event.
    OSWriteLittleInt64(event.data(), HeaderOffset + 9, handle);
    event[HeaderOffset + 27] = 1; // Server-to-client direction, also required for events.
    event.insert(event.end(), {2, 0}); // Reflect events use v2 independently of the v5 RPC envelope.
    AppendWord(event, name);
    AppendWord(event, type);
    AppendStructure(event, message);
    SetCallSize(event);
    return event;
}

// Remote service metadata. The control endpoint has no state subscriptions,
// buffer streams, streaming capabilities or group permissions.
void AppendServiceMetadata(std::vector<uint8_t>& bytes, bool available)
{
    const auto field = [&](uint32_t tag, std::initializer_list<uint32_t> words) {
        AppendWord(bytes, uint32_t(words.size() * 4));
        AppendWord(bytes, tag);
        for (auto value : words)
            AppendWord(bytes, value);
    };
    const auto flag = [&](uint32_t tag, bool value) {
        AppendWord(bytes, 1);
        AppendWord(bytes, tag);
        bytes.push_back(value);
    };
    flag(0xf47baaea, available);                // Success
    if (!available)
    {
        AppendWord(bytes, 0);
        return;
    }
    field(0xcb6ee61e, {0});                     // ServerStateDefaults
    field(0x575bdbbf, {0});                     // Events
    field(0xc6b7541a, {0});                     // ServerStateWithHistoryDefaults
    field(0xc61a22c8, {16, 5, 0, 1, 0});        // CustomServerData
    field(0x33939e10, {0});                     // StreamingClientCapabilities
    field(0x7b364a06, {0});                     // ClientStateDefaults
    field(0x6449a353, {8192});                  // clientEventBufferSize
    field(0xb0f4c5d3, {0});                     // groupToRemoteContext
    flag(0xe67a1369, false);                    // clientInitializedOffline
    field(0x005aaa1c, {0});                     // bufferStreams
    field(0xe06540b2, {8, 0, 0});               // groupPermissions
    AppendWord(bytes, 0);
}

// The prefix is twice the length of the following fields. A plain byte
// and a two-byte compact length are distinguishable by the outer size.
View CapabilityFields(View payload)
{
    if (payload.size() < 15)
        return {};
    if (payload[0] == 2 * (payload.size() - 1))
        return payload.subspan(1);
    const size_t length = 2 * (payload.size() - 2);
    if (length >= 128 && length < 16384 && payload[0] == (0x80 | (length & 0x7f)) &&
        payload[1] == (length >> 7))
        return payload.subspan(2);
    return {};
}

// Inspect the endpoint fields in place. Only the supported capability
// mask survives this packet. A confirmation has no endpoint identity.
uint8_t ReadCapabilities(View payload, bool confirmation)
{
    const auto fields = CapabilityFields(payload);
    if (fields.empty())
        return 0;
    const size_t count = fields[0];
    const size_t identity = 1 + count * sizeof(uint32_t);
    const size_t nameLength = identity + sizeof(uint64_t) + sizeof(uint32_t);
    if (nameLength >= fields.size() || fields.size() != nameLength + 1 + fields[nameLength])
        return 0;
    if (confirmation && std::any_of(fields.begin() + identity, fields.end(), [](uint8_t b) { return b != 0; }))
        return 0;

    uint8_t mask = 0;
    for (size_t i = 0; i < count; ++i)
    {
        const uint32_t id = OSReadLittleInt32(fields.data(), 1 + i * sizeof(uint32_t));
        if (id == 0 || (confirmation && id > 2))
            return 0;
        if (id > 2)
            continue;
        const uint8_t bit = 1u << (id - 1);
        if (mask & bit)
            return 0;
        mask |= bit;
    }
    return mask;
}

bool ServerCapabilities(uint8_t mask, std::vector<uint8_t>& reply)
{
    uint64_t system = 0;
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(system), reinterpret_cast<uint8_t*>(&system)) != 0 || !system)
        return false;

    const size_t count = mask == 3 ? 2 : 1;
    const size_t size = 2 + count * sizeof(uint32_t) + sizeof(system) + sizeof(uint32_t) + 1 + Transport.size();
    reply.resize(PayloadOffset + size, 0);
    OSWriteLittleInt64(reply.data(), 2, HeaderSize);
    OSWriteLittleInt64(reply.data(), 10, size);
    OSWriteLittleInt32(reply.data(), HeaderOffset, Marker);
    OSWriteLittleInt16(reply.data(), HeaderOffset + 4, Version);
    OSWriteLittleInt16(reply.data(), HeaderOffset + 6, ServerOffer);
    auto* payload = reply.data() + PayloadOffset;
    payload[0] = uint8_t(2 * (size - 1));
    payload[1] = uint8_t(count);
    size_t pos = 2;
    for (uint32_t id : {1u, 2u})
    {
        if (mask & (1u << (id - 1)))
        {
            OSWriteLittleInt32(payload, pos, id);
            pos += sizeof(id);
        }
    }
    OSWriteLittleInt64(payload, pos, system);
    OSWriteLittleInt32(payload, pos + 8, uint32_t(getpid()));
    payload[pos + 12] = uint8_t(Transport.size());
    std::copy(Transport.begin(), Transport.end(), payload + pos + 13);
    return true;
}
} // namespace

bool LinkIpc::Receive(View body, std::vector<uint8_t>& reply)
{
    reply.clear();
    const State previous = state_;
    state_ = State::Failed;
    if ((previous != State::Offer && previous != State::Confirmation) ||
        !SingleFragment(body, HeaderSize) ||
        OSReadLittleInt32(body.data(), HeaderOffset) != Marker ||
        OSReadLittleInt16(body.data(), HeaderOffset + 4) != Version)
        return false;

    const bool confirm = previous == State::Confirmation;
    if (OSReadLittleInt16(body.data(), HeaderOffset + 6) != (confirm ? Confirmation : ClientOffer))
        return false;
    const auto mask = ReadCapabilities(body.subspan(PayloadOffset), confirm);
    if (!mask || (confirm && mask != offered_))
        return false;
    if (confirm)
    {
        state_ = State::Negotiated;
        return true;
    }
    if (!ServerCapabilities(mask, reply))
        return false;
    offered_ = mask;
    state_ = State::Confirmation;
    return true;
}

static bool MatchesLookup(View body, bool streaming, std::string_view service = "LinkDiscoServer",
                          std::string_view owner = "RuntimeIPCServiceMethodsLocal")
{
    if (!IsCall(body, 1, 0))
        return false;

    auto fields = body.subspan(CallPayload);
    // Reflect fields are length, tag and value, followed by a zero length.
    // A service name inside opaque client metadata is not a lookup.
    bool package = false, process = false, server = false, client = false;
    while (fields.size() >= 4)
    {
        const uint32_t length = OSReadLittleInt32(fields.data(), 0);
        if (length == 0)
            return fields.size() == 4 && package && process && server && (!streaming || client);
        if (fields.size() < 8 || length > fields.size() - 8)
            return false;
        const uint32_t tag = OSReadLittleInt32(fields.data(), 4);
        const auto value = fields.subspan(8, length);
        switch (tag)
        {
            case 0xc1049f28:
                if (package || !MatchesString(value, owner))
                    return false;
                package = true;
                break;
            case 0x6a6318fb:
                if (process || !MatchesString(value, owner))
                    return false;
                process = true;
                break;
            case 0x987744f3:
                if (server || !MatchesString(value, service))
                    return false;
                server = true;
                break;
            case 0x316963db:
                if (client || (streaming && !MatchesString(value, "LinkStreamingClient")))
                    return false;
                client = true;
                break;
        }
        fields = fields.subspan(8 + length);
    }
    return false;
}

bool LinkIpc::IsLinkServerRequest(View body)
{
    return MatchesLookup(body, false);
}

static void ReplySuccess(View body, uint32_t type, std::vector<uint8_t>& reply)
{
    reply.assign(body.begin(), body.begin() + CallPayload);
    reply.insert(reply.end(), {5, 0, 1});
    AppendWord(reply, type);
    reply.insert(reply.end(), {2, 1});
    SetCallSize(reply);
    reply[HeaderOffset + 27] = 1;
}

static void ReplyLookup(View body, std::vector<uint8_t>& reply, bool available = true)
{
    reply.assign(body.begin(), body.begin() + CallPayload);
    AppendServiceMetadata(reply, available);
    SetCallSize(reply);
    reply[HeaderOffset + 27] = 1;
}

bool LinkIpc::DeclineUnavailableLookup(View body, std::vector<uint8_t>& reply) const
{
    reply.clear();
    if (!Negotiated() || !BasicAccepted() ||
        !MatchesLookup(body, false, "OafRipcServer", "com.meta.linkservice"))
        return false;
    const auto handle = OSReadLittleInt64(body.data(), HeaderOffset + 9);
    if (handle == handle_ || handle == streamingHandle_)
        return false;
    // No service registration, permissions, client state or account data.
    ReplyLookup(body, reply, false);
    return true;
}

static bool MatchesMethod(View request, uint32_t method)
{
    return request.size() >= 7 && request[0] == 5 && request[1] == 0 &&
           OSReadLittleInt32(request.data(), 2) == method && request[6] == 0x60;
}

bool LinkIpc::ReceiveStreaming(View body, std::vector<uint8_t>& reply)
{
    reply.clear();
    if (!Negotiated() || !BasicAccepted() || stream_ == Stream::Accepted || stream_ == Stream::Invited ||
        StreamingFailed())
        return false;
    if (!streamingHandle_)
    {
        if (!MatchesLookup(body, true))
            return false;
        const auto client = OSReadLittleInt64(body.data(), HeaderOffset + 9);
        if (client == handle_)
            return false;
        streamingHandle_ = client;
        streamingSequence_ = OSReadLittleInt32(body.data(), HeaderOffset + 18);
        stream_ = Stream::Client;
        ReplyLookup(body, reply);
        return true;
    }

    const bool ready = stream_ == Stream::Client;
    const bool invite = stream_ == Stream::Ready;
    const auto method = ready ? NotifyReady : invite ? GotInvited : InviteAck;
    if (!IsCall(body, 2, method) ||
        OSReadLittleInt64(body.data(), HeaderOffset + 9) != streamingHandle_ ||
        OSReadLittleInt32(body.data(), HeaderOffset + 18) <= streamingSequence_ ||
        !MatchesMethod(body.subspan(CallPayload), method))
        return false;
    const auto args = body.subspan(CallPayload + 7);
    // A reply from a different client or an old call is ignorable. A bad
    // payload on the expected call cannot progress by waiting for a retry.
    stream_ = Stream::Failed;
    if (ready && !args.empty())
        return false;
    if (invite)
    {
        LinkDisplay proposed;
        std::string flow;
        if (!ReadInvitation(args, proposed, flow, Streaming))
        {
            spdlog::warn("Quest Link: unsupported video invitation layout");
            return false;
        }
        if (flow.empty())
        {
            spdlog::warn("Quest Link: no compatible USB video flow");
            return false;
        }
        display_ = std::move(proposed);
        flow_ = std::move(flow);
    }
    if (!ready && !invite && !MatchesAck(args, flow_, Streaming))
    {
        spdlog::warn("Quest Link: video acknowledgement did not match the proposal ({} bytes)", args.size());
        return false;
    }
    stream_ = ready ? Stream::Ready : invite ? Stream::Invited : Stream::Accepted;
    if (stream_ == Stream::Accepted)
        flow_.clear();
    streamingSequence_ = OSReadLittleInt32(body.data(), HeaderOffset + 18);
    ReplySuccess(body, ready ? ReadyResponse : invite ? InviteResponse : AckResponse, reply);
    return true;
}

bool LinkIpc::ReceiveCommand(View body, std::vector<uint8_t>& reply)
{
    reply.clear();
    if (!StreamingAccepted() || !IsCall(body, 2, CommandDelivered) ||
        OSReadLittleInt64(body.data(), HeaderOffset + 9) != streamingHandle_ ||
        OSReadLittleInt32(body.data(), HeaderOffset + 18) <= streamingSequence_ ||
        !MatchesMethod(body.subspan(CallPayload), CommandDelivered))
        return false;

    // The v210 client waits synchronously for delivery of its zero-copy
    // status before starting the receiver. Acknowledge the envelope only.
    // Never interpret or execute the opaque command buffer.
    auto args = body.subspan(CallPayload + 7);
    View command;
    constexpr size_t metadata = 29;
    if (!ReadStructure(args, command) || !args.empty() || command.size() < metadata)
        return false;
    command = command.subspan(metadata);
    size_t length;
    if (!ReadCount(command, length) || length != 4096 || command.size() != length + sizeof(uint32_t))
        return false;
    streamingSequence_ = OSReadLittleInt32(body.data(), HeaderOffset + 18);
    ReplySuccess(body, CommandResponse, reply);
    if (video_ == Video::AwaitingCommand)
        video_ = Video::Ready;
    return true;
}

bool LinkIpc::ReceiveService(View body, std::vector<uint8_t>& reply)
{
    reply.clear();
    const auto previous = service_;
    service_ = Service::Failed;
    if (!Negotiated() || previous == Service::Failed || previous == Service::Invited ||
        previous == Service::Accepted)
        return false;

    // Some connections send a one-way bind before the first lookup. It
    // does not open a service or authorize any later request on its own.
    if (previous == Service::Initial && IsCall(body, 4, 0))
    {
        service_ = Service::Bound;
        return true;
    }
    const bool invitation = previous == Service::Ready;
    const bool ack = previous == Service::AwaitingAck;
    const bool rpc = previous == Service::Client || invitation || ack;
    const auto method = ack ? InviteAck : invitation ? GotInvited : NotifyReady;
    if (rpc ? !IsCall(body, 2, method) : !IsLinkServerRequest(body))
        return false;

    // The registry and the client each open a handle. Only the latter
    // can report readiness, on the same connection and in call order.
    const auto handle = OSReadLittleInt64(body.data(), HeaderOffset + 9);
    const auto sequence = OSReadLittleInt32(body.data(), HeaderOffset + 18);
    if (sequence <= sequence_ || (handle == handle_) != rpc)
        return false;
    if (rpc)
    {
        const auto request = body.subspan(CallPayload);
        if (!MatchesMethod(request, method))
            return false;
        const auto args = request.subspan(7);
        if ((invitation && !ReadInvitation(args, display_, flow_, Basic)) ||
            (ack && !MatchesAck(args, flow_, Basic)) || (!invitation && !ack && !args.empty()))
            return false;
    }
    handle_ = handle;
    sequence_ = sequence;
    if (rpc)
    {
        ReplySuccess(body, ack ? AckResponse : invitation ? InviteResponse : ReadyResponse, reply);
        service_ = ack ? Service::Accepted : invitation ? Service::Invited : Service::Ready;
        if (ack)
            flow_.clear();
    }
    else
    {
        ReplyLookup(body, reply);
        service_ = previous == Service::Registry ? Service::Client : Service::Registry;
    }
    return true;
}

static std::vector<uint8_t> AcceptInvitation(uint32_t type, uint64_t handle, const LinkDisplay& display,
                                             std::string_view flow, LinkIpc::VideoMode mode)
{
    const auto& rates = display.refreshRates;
    if (flow.empty() || display.h265Slices != SliceCount ||
        std::find(rates.begin(), rates.end(), RefreshHz) == rates.end())
        return {};

    // The v210 format probe selects only the observed pair. A format ACK
    // says nothing about whether the headset has created a passthrough layer.
    const bool alpha = mode == LinkIpc::VideoMode::ProbeAlpha;
    if (alpha && (type != Streaming ||
                  std::find(display.offeredAlphaModes.begin(), display.offeredAlphaModes.end(), 1) ==
                      display.offeredAlphaModes.end() ||
                  std::find(display.offeredImageProcessingModes.begin(), display.offeredImageProcessingModes.end(), 0) ==
                      display.offeredImageProcessingModes.end()))
        return {};

    // The acceptance negotiates the picture format, independently of
    // opening a frame transport. No optional channels are advertised.
    std::vector<uint8_t> settings;
    AppendWord(settings, type);
    settings.insert(settings.end(), {0, 0}); // No pairing data or prior pairing claim.
    AppendWord(settings, 0); // Default adapter.
    AppendWord(settings, RefreshHz);
    AppendWord(settings, RefreshHz);
    AppendWord(settings, 1); // Color space.
    settings.insert(settings.end(), {1, 0}); // HEVC.
    AppendWord(settings, SliceCount);
    AppendText(settings, "USB_DISCO");
    settings.insert(settings.end(), {uint8_t(alpha), 0, 0, 0}); // Alpha and image processing modes.
    AppendWord(settings, 1); // One temporal layer.
    settings.push_back(0); // No camera modes.
    AppendWord(settings, 0);
    AppendWord(settings, 0);
    settings.push_back(0); // No HIDL.
    AppendText(settings, OXRSYS_LINK_VERSION);
    AppendText(settings, flow);
    settings.insert(settings.end(), {0, 0}); // No active OpenXR application.

    std::vector<uint8_t> message;
    AppendStructure(message, settings);
    message.insert(message.end(), {2, 0, 2, 0}); // Empty feature and channel lists.
    return ClientEvent(handle, TypeId("sessionInviteAccepted"), TypeId("InviteOkMessage"), message);
}

std::vector<uint8_t> LinkIpc::AcceptBasic()
{
    if (!Negotiated() || service_ != Service::Invited)
        return {};
    auto event = AcceptInvitation(Basic, handle_, display_, flow_, VideoMode::Opaque);
    if (!event.empty())
        service_ = Service::AwaitingAck;
    return event;
}

std::vector<uint8_t> LinkIpc::AcceptStreaming(VideoMode mode)
{
    if (!Negotiated() || !BasicAccepted() || !StreamingInvitationReceived())
        return {};
    auto event = AcceptInvitation(Streaming, streamingHandle_, display_, flow_, mode);
    if (!event.empty())
    {
        stream_ = Stream::AwaitingAck;
        if (mode == VideoMode::Opaque)
            video_ = Video::AwaitingCommand;
    }
    return event;
}

std::vector<uint8_t> LinkIpc::StartVideo(uint32_t width, uint32_t height)
{
    if (!Negotiated() || !BasicAccepted() || !StreamingAccepted() || video_ != Video::Ready ||
        !width || !height || width % 16 || height % 16 ||
        width > display_.maxDecodeWidth || height > display_.maxDecodeHeight ||
        width > UINT32_MAX / 4 / height)
        return {};

    std::vector<uint8_t> encoder;
    AppendWord(encoder, SliceCount);
    encoder.insert(encoder.end(), {1, 0, 0, 0, 0, 0}); // HEVC, no alpha or preprocessing.
    AppendWord(encoder, RefreshHz);
    encoder.insert(encoder.end(), {0, 1}); // Default robustness, one temporal layer.
    std::vector<uint8_t> message;
    AppendWord(message, width);
    AppendWord(message, height);
    AppendWord(message, 4 * width * height);
    AppendStructure(message, encoder);
    video_ = Video::Announced;
    return ClientEvent(streamingHandle_, TypeId("gpuStreamChannelDidCreate"), TypeId("GpuStreamChannelConfig"), message);
}

bool LinkIpc::ReceiveVideoSetup(View body)
{
    if (video_ != Video::Announced || !StreamingAccepted() || !IsCall(body, 15, 0) ||
        OSReadLittleInt64(body.data(), HeaderOffset + 9) != streamingHandle_)
        return false;
    const auto sequence = OSReadLittleInt32(body.data(), HeaderOffset + 18);
    auto payload = body.subspan(CallPayload);
    View fields;
    if (sequence <= streamingSequence_ || !ReadStructure(payload, fields) || !payload.empty())
        return false;

    // Support only the four-pool layout observed on wired v210. Build the
    // parameters locally so the peer cannot select arbitrary buffer sizes.
    constexpr std::string_view channel = "gpu_buffer_stream_channel";
    std::vector<uint8_t> parameters;
    AppendText(parameters, channel);
    AppendWord(parameters, 0);
    parameters.insert(parameters.end(), {4, 54, 0});
    for (uint32_t i = 0; i < 4; ++i)
    {
        if (i > 0)
            parameters.push_back(27);
        AppendWord(parameters, i == 3 ? 0x12af930cu : 0x1753u + i * 256);
        AppendWord(parameters, i == 3 ? 0 : 2);
        AppendWord(parameters, 3);
        AppendWord(parameters, 2);
        parameters.insert(parameters.end(), {1, 16});
        AppendWord(parameters, i == 3 ? 4100 : 262144);
        AppendWord(parameters, 4);
        parameters.push_back(0);
    }
    parameters.push_back(0);

    std::vector<uint8_t> expected;
    AppendText(expected, "LinkStreamingClient");
    AppendText(expected, "LinkDiscoServer");
    AppendText(expected, channel);
    AppendStructure(expected, parameters);
    // Ignore the final eight opaque bytes.
    if (fields.size() != expected.size() + 8 || !std::equal(expected.begin(), expected.end(), fields.begin()))
        return false;

    streamingSequence_ = sequence;
    video_ = Video::Requested;
    return true;
}

} // namespace oxrsys::link

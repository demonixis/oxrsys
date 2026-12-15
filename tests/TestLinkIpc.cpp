// SPDX-License-Identifier: MPL-2.0

#include "LinkIpc.h"

#include <catch2/catch_test_macros.hpp>
#include <libkern/OSByteOrder.h>
#include <unistd.h>

#include <algorithm>
#include <string_view>

namespace
{
using oxrsys::link::LinkIpc;
using Bytes = std::vector<uint8_t>;

// Synthetic endpoint, with the same name length as a wired Highwind channel.
constexpr std::string_view transport = "highwind_Usb_00000000-0000-4000-8000-000000000001";

Bytes Packet(uint8_t kind, std::initializer_list<uint8_t> ids, std::string_view name = {})
{
    Bytes packet{0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                 0x34, 0x32, 0x75, 0xff, 2, 0, kind, 0};
    const size_t size = 14 + ids.size() * 4 + name.size();
    if (size >= 64)
        packet.insert(packet.end(), {uint8_t(0x80 | (2 * size & 0x7f)), uint8_t(size >> 6)});
    else
        packet.push_back(uint8_t(2 * size));
    packet.push_back(uint8_t(ids.size()));
    for (auto id : ids)
        packet.insert(packet.end(), {id, 0, 0, 0});
    packet.insert(packet.end(), 12, 0);
    packet.push_back(uint8_t(name.size()));
    packet.insert(packet.end(), name.begin(), name.end());
    packet[10] = uint8_t(packet.size() - 26);
    return packet;
}

void CheckServerOffer(const Bytes& reply, Bytes expected)
{
    REQUIRE(reply.size() == expected.size());
    const size_t system = 28 + 4 * expected[27];
    CHECK(std::any_of(reply.begin() + system, reply.begin() + system + 8, [](uint8_t b) { return b != 0; }));
    std::copy_n(reply.begin() + system, 8, expected.begin() + system);
    for (size_t i = 0; i < 4; ++i)
        expected[system + 8 + i] = uint8_t(uint32_t(getpid()) >> (8 * i));
    CHECK(std::equal(reply.begin(), reply.end(), expected.begin()));
}

void SetBodySize(Bytes& packet)
{
    OSWriteLittleInt64(packet.data(), 10, packet.size() - 50);
    OSWriteLittleInt32(packet.data(), 23, packet.size() - 50);
}

Bytes ServiceRequest(uint8_t kind, uint64_t handle, uint32_t sequence)
{
    Bytes packet(50);
    packet[2] = 32;
    packet[18] = 62;
    packet[19] = kind;
    OSWriteLittleInt64(packet.data(), 27, handle);
    OSWriteLittleInt32(packet.data(), 36, sequence);
    return packet;
}

Bytes Lookup(uint64_t handle, uint32_t sequence, bool duplicate = false,
             std::initializer_list<std::string_view> clients = {}, std::string_view service = "LinkDiscoServer")
{
    auto packet = ServiceRequest(1, handle, sequence);
    auto add = [&](uint32_t tag, std::string_view text) {
        const auto offset = packet.size();
        packet.resize(offset + 12);
        OSWriteLittleInt32(packet.data(), offset, text.size() + 4);
        OSWriteLittleInt32(packet.data(), offset + 4, tag);
        OSWriteLittleInt32(packet.data(), offset + 8, text.size());
        packet.insert(packet.end(), text.begin(), text.end());
    };
    const std::string_view local = service == "OafRipcServer" ? "com.meta.linkservice" : "RuntimeIPCServiceMethodsLocal";
    add(0xc1049f28, local);
    add(0x6a6318fb, local);
    add(0x987744f3, service);
    add(0x69cbfee9, transport);
    for (auto client : clients)
        add(0x316963db, client);
    if (duplicate)
        add(0x987744f3, service);
    packet.resize(packet.size() + 4);
    SetBodySize(packet);
    return packet;
}

Bytes Ready(uint64_t client, uint32_t sequence = 5)
{
    auto ready = ServiceRequest(2, client, sequence);
    OSWriteLittleInt32(ready.data(), 40, 0xb1e44624);
    ready.insert(ready.end(), {5, 0, 0x24, 0x46, 0xe4, 0xb1, 0x60});
    SetBodySize(ready);
    return ready;
}

Bytes Invitation(uint64_t client)
{
    auto packet = ServiceRequest(2, client, 6);
    OSWriteLittleInt32(packet.data(), 40, 0x5c8abfaa);
    // Synthetic fields with independently encoded compact lengths.
    packet.insert(packet.end(), {
        5, 0, 0xaa, 0xbf, 0x8a, 0x5c, 0x60,
        0xaa, 10, 0x92, 1,                      // Outer 661 bytes, invitation 73 bytes
        1, 0, 0, 0, 4, 'T', 'E', 'S', 'T',     // Session type, serial
        1, 0, 0, 0, 0, 0, 0, 0,                 // Basic HELLO word
        2, 0, 0, 0, 0, 0, 0, 0, 3, 'd', 'e', 'v',
        3, 0, 0, 0, 0, 0, 0, 0, 4, 'd', 'e', 'm', 'o',
        4, 72, 0, 0, 0, 80, 0, 0, 0, 90, 0, 0, 0, 120, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xaa, 0xbb,
        18, 4, 1, 0, 2, 0, 3, 0, 4, 0,         // Four 16-bit session features
        0xf8, 8, 0xc0, 5,                       // Device 572 bytes, HMD 352 bytes
        1, 0, 13, 'T','e','s','t',' ','h','e','a','d','s','e','t','!',
        9, 'S','y','n','t','h','e','t','i','c',
        16, 0, 0, 0, 0, 0, 0, 0, 0,            // EDID
        16, 0x50, 0x0e, 0, 0, 0x80, 7, 0, 0,   // 3664 x 1920
        0, 0, 0x90, 0x42                        // 72 Hz
    });
    for (int eye = 0; eye < 2; ++eye)
    {
        packet.push_back(104);
        packet.resize(packet.size() + 52);
    }
    packet.resize(packet.size() + 24);
    packet.insert(packet.end(), {0, 16, 0, 0, 0x70, 8, 0, 0}); // 4096 x 2160
    packet.insert(packet.end(), {0, 0, 5, 0x35, 0}); // Shutter type and timing list.
    packet.resize(packet.size() + 5 * 26 + 4);
    packet.insert(packet.end(), {
        52, 2, 0, 0, 1, 0, // AVC and HEVC.
        12, 1, 0, 5, 0, 0, 0,
        12, 1, 0, 3, 0, 0, 0,
        12, 0, 0, 0, 0, 0, 0
    });
    packet.resize(146 + 572); // Remaining device metadata.
    packet.insert(packet.end(), {2, 0}); // Empty channel list.
    SetBodySize(packet);
    return packet;
}

Bytes BasicInvitation(uint64_t client, std::string_view flow)
{
    auto packet = Invitation(client);
    packet[489] = 5; // HEVC slices, before extending the invitation.
    Bytes extension(5, 0);
    const auto append = [&](std::string_view value) {
        extension.push_back(uint8_t(value.size()));
        extension.insert(extension.end(), value.begin(), value.end());
    };
    append(transport);
    extension.resize(extension.size() + 20);
    append("");
    append("");
    append("00000000-0000-4000-8000-000000000002");
    append("00000000-0000-4000-8000-000000000003");
    append("");
    append(flow);
    REQUIRE(extension.size() == 189);
    packet.erase(packet.begin() + 132, packet.begin() + 134);
    packet.insert(packet.begin() + 132, extension.begin(), extension.end());
    packet[57] = 0xa0; // 848-byte outer structure.
    packet[58] = 13;
    packet[59] = 0x88; // 260-byte invitation.
    packet[60] = 4;
    SetBodySize(packet);
    return packet;
}

void PrepareBasic(LinkIpc& session, uint64_t client)
{
    Bytes reply;
    REQUIRE(session.Receive(Packet(1, {1, 2}, transport), reply));
    REQUIRE(session.Receive(Packet(3, {1, 2}), reply));
    REQUIRE(session.ReceiveService(Lookup(1, 3), reply));
    REQUIRE(session.ReceiveService(Lookup(client, 4), reply));
    REQUIRE(session.ReceiveService(Ready(client), reply));
}

Bytes BasicAck(uint64_t client, std::string_view flow)
{
    auto ack = ServiceRequest(2, client, 7);
    OSWriteLittleInt32(ack.data(), 40, 0x58c86d54);
    ack.insert(ack.end(), {5, 0, 0x54, 0x6d, 0xc8, 0x58, 0x60, 84, 1, 0, 0, 0, 0, 36});
    ack.insert(ack.end(), flow.begin(), flow.end());
    SetBodySize(ack);
    return ack;
}

Bytes StreamingAck(uint64_t client, std::string_view flow)
{
    auto ack = ServiceRequest(2, client, 7);
    OSWriteLittleInt32(ack.data(), 40, 0x58c86d54);
    ack.insert(ack.end(), {5, 0, 0x54, 0x6d, 0xc8, 0x58, 0x60,
                           0x8a, 1, 3, 0, 0, 0,       // 69-byte streaming acknowledgement
                           1, 52, 72, 0, 0, 0, 32});  // Selected refresh rate and link parameters
    ack.resize(ack.size() + 16);
    ack.insert(ack.end(), {8, 0, 0, 0, 0, 36});
    ack.insert(ack.end(), flow.begin(), flow.end());
    SetBodySize(ack);
    return ack;
}

Bytes DeliveryCommand(uint64_t stream, uint32_t sequence)
{
    // Synthetic delivery envelope with an all-zero opaque buffer.
    auto command = ServiceRequest(2, stream, sequence);
    OSWriteLittleInt32(command.data(), 40, 0x19486a13);
    command.insert(command.end(), {5, 0, 0x13, 0x6a, 0x48, 0x19, 0x60, 0xc6, 0x40}); // 4131 bytes.
    command.resize(command.size() + 29);
    command.insert(command.end(), {0x80, 0x20}); // 4096 bytes.
    command.resize(command.size() + 4096 + 4);
    SetBodySize(command);
    return command;
}

Bytes VideoSetup(uint64_t stream, uint32_t sequence)
{
    auto packet = ServiceRequest(15, stream, sequence);
    auto text = [&](std::string_view value) {
        packet.push_back(uint8_t(value.size()));
        packet.insert(packet.end(), value.begin(), value.end());
    };
    packet.insert(packet.end(), {0xb2, 3}); // 217-byte request.
    text("LinkStreamingClient");
    text("LinkDiscoServer");
    text("gpu_buffer_stream_channel");
    packet.insert(packet.end(), {0xa2, 2}); // 145-byte channel parameters.
    text("gpu_buffer_stream_channel");
    packet.insert(packet.end(), {0, 0, 0, 0, 4, 54, 0});
    for (uint8_t id : {0x17, 0x18, 0x19})
    {
        packet.insert(packet.end(), {
            0x53, id, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 2, 0, 0, 0,
            1, 16, 0, 0, 4, 0, 4, 0, 0, 0, 0, 27
        });
    }
    packet.insert(packet.end(), {
        0x0c, 0x93, 0xaf, 0x12, 0, 0, 0, 0, 3, 0, 0, 0, 2, 0, 0, 0,
        1, 16, 4, 16, 0, 0, 4, 0, 0, 0, 0, 0
    });
    packet.insert(packet.end(), 8, 0x55); // Synthetic opaque suffix.
    SetBodySize(packet);
    return packet;
}

void CheckServiceReply(const Bytes& reply, Bytes request, size_t size)
{
    REQUIRE(reply.size() == 50 + size);
    request.resize(reply.size());
    SetBodySize(request);
    request[45] = 1;
    CHECK(std::equal(reply.begin(), reply.begin() + 50, request.begin()));
}

void CheckAcceptanceEvent(const Bytes& event, uint64_t client, uint32_t type, std::string_view flow)
{
    const Bytes prefix{2, 0, 0x91, 0x9b, 0xf8, 0x25, 0x13, 0x36, 0x13, 0x1b};
    REQUIRE(event.size() >= 68 + flow.size());
    auto header = ServiceRequest(11, client, 0);
    header[45] = 1; // Event must be routed to the client like a reply.
    header.resize(event.size());
    SetBodySize(header);
    CHECK(std::equal(header.begin(), header.begin() + 50, event.begin()));
    CHECK(std::equal(prefix.begin(), prefix.end(), event.begin() + 50));
    CHECK(OSReadLittleInt32(event.data(), 64) == type); // After the two compact structure lengths.
    CHECK(std::search(event.begin() + 68, event.end(), flow.begin(), flow.end()) != event.end());
}

void CheckAckReply(const Bytes& reply, const Bytes& ack)
{
    const Bytes expected{5, 0, 1, 0x90, 0x19, 0x30, 0x27, 2, 1};
    CheckServiceReply(reply, ack, expected.size());
    CHECK(std::equal(expected.begin(), expected.end(), reply.begin() + 50));
}
} // namespace

TEST_CASE("USB Link recognizes the pre-streaming service request by its typed fields", "[link][ipc]")
{
    auto packet = Lookup(1, 1);
    REQUIRE(LinkIpc::IsLinkServerRequest(packet));
    for (size_t n = 0; n < packet.size(); ++n)
        CHECK_FALSE(LinkIpc::IsLinkServerRequest(std::span(packet).first(n)));
}

TEST_CASE("USB Link rejects invalid service lookups", "[link][ipc]")
{
    auto packet = Lookup(1, 1);
    SECTION("Missing handle") { packet = Lookup(0, 1); }
    SECTION("Missing sequence") { packet = Lookup(1, 0); }
    SECTION("Duplicate service") { packet = Lookup(1, 1, true); }
    SECTION("Wrong package") { packet[62] = 'Z'; }
    SECTION("Wrong process") { packet[103] = 'Z'; }
    SECTION("Other service") { packet[144] = 'Z'; }
    SECTION("Name only in metadata") { packet[136] = 0; }
    SECTION("Invalid string length") { packet[140] = 0xff; }
    SECTION("Invalid field length") { OSWriteLittleInt32(packet.data(), 50, UINT32_MAX); }
    SECTION("Unexpected reply") { packet[45] = 1; }
    SECTION("Wrong kind") { packet[19] = 2; }
    SECTION("Fragmented") { packet[0] = 1; }
    SECTION("Trailing bytes after terminator")
    {
        packet.push_back(1);
        SetBodySize(packet);
    }
    CHECK_FALSE(LinkIpc::IsLinkServerRequest(packet));
}

TEST_CASE("USB Link accepts readiness only on the negotiated service handle", "[link][ipc]")
{
    constexpr uint64_t root = 0x100000001, client = 0x200000001;
    const auto first = Lookup(root, 3);
    const auto second = Lookup(client, 4);
    auto ready = Ready(client);

    LinkIpc session;
    Bytes reply;
    const auto reject = [&](const Bytes& request) {
        auto copy = session;
        Bytes response{0xff};
        CHECK_FALSE(copy.ReceiveService(request, response));
        CHECK(response.empty());
    };
    reject(first);
    REQUIRE(session.Receive(Packet(1, {1, 2}, transport), reply));
    REQUIRE(session.Receive(Packet(3, {1, 2}), reply));
    reject(Lookup(0, 3));
    reject(Lookup(root, 0));
    REQUIRE(session.ReceiveService(first, reply));
    CheckServiceReply(reply, first, 166);
    reject(ready);
    reject(Lookup(root, 4));
    reject(Lookup(client, 3));
    REQUIRE(session.ReceiveService(second, reply));
    CheckServiceReply(reply, second, 166);
    CHECK_FALSE(session.ClientReady());
    // The control service accepts the lookup without advertising streaming capabilities or streams.
    CHECK(OSReadLittleInt32(reply.data(), 54) == 0xf47baaea);
    CHECK(reply[58] == 1);
    CHECK(OSReadLittleInt32(reply.data(), 127) == 0x33939e10);
    CHECK(OSReadLittleInt32(reply.data(), 131) == 0);
    CHECK(OSReadLittleInt32(reply.data(), 184) == 0x005aaa1c);
    CHECK(OSReadLittleInt32(reply.data(), 188) == 0);

    bool valid = false;
    SECTION("Ready") { valid = true; }
    SECTION("Root handle") { OSWriteLittleInt64(ready.data(), 27, root); }
    SECTION("Foreign handle") { OSWriteLittleInt64(ready.data(), 27, client + 1); }
    SECTION("Stale sequence") { OSWriteLittleInt32(ready.data(), 36, 3); }
    SECTION("Invalid size") { ++ready[23]; }
    SECTION("Truncated notification") { ready.pop_back(); }
    SECTION("Unexpected reply") { ready[45] = 1; }
    SECTION("Wrong method")
    {
        ++ready[40];
        ++ready[52];
    }
    SECTION("Mismatched method") { ++ready[52]; }
    if (valid)
    {
        REQUIRE(session.ReceiveService(ready, reply));
        CHECK(session.ClientReady());
        const Bytes expected{5, 0, 1, 0x9d, 0x23, 0x6f, 0x2f, 2, 1};
        CheckServiceReply(reply, ready, expected.size());
        CHECK(std::equal(expected.begin(), expected.end(), reply.begin() + 50));
        reject(ready);
    }
    else
    {
        CHECK_FALSE(session.ReceiveService(ready, reply));
        CHECK(reply.empty());
        CHECK_FALSE(session.ClientReady());
    }
}

TEST_CASE("USB Link validates a session invitation before exposing refresh rates", "[link][ipc]")
{
    constexpr uint64_t client = 0x200000001;
    LinkIpc session;
    Bytes reply;
    REQUIRE(session.Receive(Packet(1, {1, 2}, transport), reply));
    REQUIRE(session.Receive(Packet(3, {1, 2}), reply));
    auto bind = ServiceRequest(4, 7, 0);
    bind.resize(50 + 74, 0xab);
    SetBodySize(bind);
    reply = {0xff};
    REQUIRE(session.ReceiveService(bind, reply));
    CHECK(reply.empty());
    REQUIRE(session.ReceiveService(Lookup(1, 3), reply));
    REQUIRE(session.ReceiveService(Lookup(client, 4), reply));
    REQUIRE(session.ReceiveService(Ready(client), reply));
    REQUIRE(session.ClientReady());
    CHECK_FALSE(session.InvitationReceived());
    CHECK(session.Display().refreshRates.empty());

    auto packet = Invitation(client);
    REQUIRE(packet.size() == 720);
    bool valid = false;
    bool video = true;
    SECTION("Valid invitation") { valid = true; }
    SECTION("Unknown timing format")
    {
        ++packet[337];
        valid = true;
        video = false;
    }
    SECTION("Incorrect codec table count")
    {
        ++packet[474];
        valid = true;
        video = false;
    }
    SECTION("Wrong handle") { ++packet[27]; }
    SECTION("Wrong method")
    {
        ++packet[40];
        ++packet[52];
    }
    SECTION("Inconsistent method") { ++packet[52]; }
    SECTION("Oversized outer structure") { packet[57] += 2; }
    SECTION("Noncanonical outer length")
    {
        packet[58] |= 0x80;
        packet.insert(packet.begin() + 59, 0);
    }
    SECTION("Oversized invitation") { ++packet[60]; }
    SECTION("Unsupported session type") { ++packet[61]; }
    SECTION("Unknown HELLO word") { ++packet[70]; }
    SECTION("Streaming HELLO word in Basic") { packet[70] = 31; }
    SECTION("Invalid string length") { packet[65] = 126; }
    SECTION("Missing rates") { packet[103] = 0; }
    SECTION("Invalid rate") { packet[108] = 0; }
    SECTION("Duplicate rate") { packet[108] = 72; }
    SECTION("Short feature list") { ++packet[135]; }
    SECTION("Empty HMD structure") { packet[146] = 0; }
    SECTION("Invalid panel structure") { packet[183] = 12; }
    SECTION("Missing right lens") { packet[249] = 0; }
    SECTION("Truncated decoder limits") { packet[146] = 0xf2; packet[147] = 2; }
    SECTION("Zero decoder width") { packet[327] = 0; }
    SECTION("Invalid decoder height") { packet[333] = 0xff; }
    SECTION("Trailing byte inside outer structure")
    {
        packet[57] += 2;
        packet.push_back(0);
    }
    SECTION("Trailing byte outside outer structure") { packet.push_back(0); }
    SetBodySize(packet);
    if (valid)
    {
        REQUIRE(session.ReceiveService(packet, reply));
        REQUIRE(session.InvitationReceived());
        const std::vector<uint32_t> rates{72, 80, 90, 120};
        CHECK(session.Display().refreshRates == rates);
        CHECK(session.Display().panelWidth == 3664);
        CHECK(session.Display().panelHeight == 1920);
        CHECK(session.Display().maxDecodeWidth == 4096);
        CHECK(session.Display().maxDecodeHeight == 2160);
        CHECK(session.Display().h264Slices == (video ? 5 : 0));
        CHECK(session.Display().h265Slices == (video ? 3 : 0));
        const Bytes expected{5, 0, 1, 0xb5, 0x6d, 0x4e, 0xf9, 2, 1};
        CheckServiceReply(reply, packet, expected.size());
        CHECK(std::equal(expected.begin(), expected.end(), reply.begin() + 50));
        return;
    }
    CHECK_FALSE(session.ReceiveService(packet, reply));
    CHECK(reply.empty());
    CHECK_FALSE(session.InvitationReceived());
    CHECK(session.Display().refreshRates.empty());
    CHECK(session.Display().panelWidth == 0);
}

TEST_CASE("USB Link accepts Basic only after the matching flow acknowledgement", "[link][ipc]")
{
    constexpr uint64_t client = 0x200000001;
    constexpr std::string_view flow = "00000000-0000-4000-8000-000000000004";
    LinkIpc session;
    Bytes reply;
    PrepareBasic(session, client);
    CHECK(session.AcceptBasic().empty());
    const auto unavailable = [&](const Bytes& request) {
        auto copy = session;
        REQUIRE(copy.ReceiveService(request, reply));
        CHECK(copy.AcceptBasic().empty());
        CHECK_FALSE(copy.BasicAccepted());
    };
    auto missing = Invitation(client);
    missing[489] = 5;
    unavailable(missing);
    auto noTransport = BasicInvitation(client, flow);
    noTransport[137] = 0;
    noTransport.erase(noTransport.begin() + 138, noTransport.begin() + 187);
    noTransport[57] = 0xbe; // 799-byte message.
    noTransport[58] = 12;
    noTransport[59] = 0xa6; // 211-byte invitation.
    noTransport[60] = 3;
    SetBodySize(noTransport);
    unavailable(noTransport);
    unavailable(BasicInvitation(client, "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"));
    unavailable(BasicInvitation(client, "00000000-0000-0000-0000-000000000000"));
    for (auto offset : {104, 124, 132, 133, 138, 151, 489 + 187})
    {
        CAPTURE(offset);
        auto other = BasicInvitation(client, flow);
        other[offset] ^= 0x01;
        if (offset == 151)
            other[offset] = 'Z';
        unavailable(other);
    }

    REQUIRE(session.ReceiveService(BasicInvitation(client, flow), reply));
    REQUIRE(session.Display().h265Slices == 5);
    CHECK_FALSE(session.BasicAccepted());
    const auto event = session.AcceptBasic();
    CheckAcceptanceEvent(event, client, 1, flow);
    const Bytes suffix{2, 0, 2, 0};
    CHECK(std::equal(suffix.rbegin(), suffix.rend(), event.rbegin()));
    CHECK(session.AcceptBasic().empty());
    CHECK_FALSE(session.BasicAccepted());

    const auto ack = BasicAck(client, flow);
    const auto reject = [&](Bytes request, size_t offset, uint8_t value) {
        auto copy = session;
        request[offset] = value;
        CHECK_FALSE(copy.ReceiveService(request, reply));
        CHECK(reply.empty());
        CHECK_FALSE(copy.BasicAccepted());
    };
    reject(ack, 36, 6); // Stale sequence.
    reject(ack, 27, 2); // Foreign handle.
    reject(ack, ack.size() - 1, '5'); // Different valid flow UUID.
    REQUIRE(session.ReceiveService(ack, reply));
    CHECK(session.BasicAccepted());
    CHECK(session.AcceptBasic().empty());
    CheckAckReply(reply, ack);
}

TEST_CASE("USB Link declines only a separate unavailable service lookup after Basic", "[link][ipc]")
{
    constexpr uint64_t client = 0x200000001, stream = 0x300000001, other = 0x400000001;
    constexpr std::string_view flow = "00000000-0000-4000-8000-000000000004";
    constexpr std::string_view service = "OafRipcServer";
    const auto request = Lookup(other, 8, false, {}, service);
    const auto streaming = Lookup(stream, 1, false, {"LinkStreamingClient"});
    LinkIpc session;
    Bytes reply;
    const auto ignore = [&](const Bytes& packet) {
        reply = {0xff};
        CHECK_FALSE(session.DeclineUnavailableLookup(packet, reply));
        CHECK(reply.empty());
    };
    ignore(request);
    PrepareBasic(session, client);
    REQUIRE(session.ReceiveService(BasicInvitation(client, flow), reply));
    REQUIRE_FALSE(session.AcceptBasic().empty());
    ignore(request);
    REQUIRE(session.ReceiveService(BasicAck(client, flow), reply));
    REQUIRE(session.BasicAccepted());
    ignore(streaming);
    ignore(Lookup(client, 8, false, {}, service));
    ignore(Lookup(0, 8, false, {}, service));
    ignore(Lookup(other, 0, false, {}, service));
    ignore(Lookup(other, 8, true, {}, service));
    ignore(Lookup(other, 8, false, {}, "OafRipcServerExtra"));
    ignore(Lookup(other, 8, false, {service}, "OtherServer"));
    // Wrong kind or direction, missing tags, invalid package/process, malformed lengths or name.
    for (size_t offset : {19, 45, 54, 62, 86, 94, 114, 118, 122, 126})
    {
        CAPTURE(offset);
        auto invalid = request;
        invalid[offset] ^= 1;
        ignore(invalid);
    }

    REQUIRE(session.DeclineUnavailableLookup(request, reply));
    REQUIRE(reply.size() >= 59);
    auto expected = request;
    expected.resize(reply.size());
    SetBodySize(expected);
    expected[45] = 1;
    CHECK(std::equal(expected.begin(), expected.begin() + 50, reply.begin()));
    CHECK(OSReadLittleInt32(reply.data(), 50) == 1);
    CHECK(OSReadLittleInt32(reply.data(), 54) == 0xf47baaea);
    CHECK(reply[58] == 0);
    REQUIRE(session.BasicAccepted());
    REQUIRE(session.ReceiveStreaming(streaming, reply));
    ignore(Lookup(stream, 9, false, {}, service));
    REQUIRE(session.ReceiveStreaming(Ready(stream, 2), reply));
    CHECK(session.StreamingClientReady());
}

TEST_CASE("USB Link admits the streaming client on a separate handle after Basic acknowledgement", "[link][ipc]")
{
    constexpr uint64_t client = 0x200000001, stream = 0x300000001;
    constexpr std::string_view flow = "00000000-0000-4000-8000-000000000004";
    constexpr std::string_view name = "LinkStreamingClient";
    const auto lookup = Lookup(stream, 1, false, {name});
    const auto ready = Ready(stream, 2);
    LinkIpc session;
    Bytes reply;
    const auto reject = [&](const Bytes& request) {
        auto copy = session;
        Bytes response{0xff};
        CHECK_FALSE(copy.ReceiveStreaming(request, response));
        CHECK(response.empty());
        CHECK(copy.BasicAccepted() == session.BasicAccepted());
        CHECK(copy.StreamingClientReady() == session.StreamingClientReady());
    };
    reject(lookup);
    PrepareBasic(session, client);
    REQUIRE(session.ReceiveService(BasicInvitation(client, flow), reply));
    REQUIRE_FALSE(session.AcceptBasic().empty());
    reject(lookup);
    REQUIRE(session.ReceiveService(BasicAck(client, flow), reply));
    REQUIRE(session.BasicAccepted());
    CHECK_FALSE(session.StreamingClientReady());
    reject(ready);
    reject(Lookup(stream, 1));
    reject(Lookup(0, 1, false, {name}));
    reject(Lookup(stream, 0, false, {name}));
    reject(Lookup(client, 8, false, {name}));
    reject(Lookup(stream, 1, false, {"LinkStreamingClientExtra"}));
    reject(Lookup(stream, 1, false, {name, name}));
    for (auto offset : {62, 103, 144}) // Wrong package, process or service with a matching client name.
    {
        CAPTURE(offset);
        auto unrelated = lookup;
        unrelated[offset] = 'Z';
        reject(unrelated);
    }

    REQUIRE(session.ReceiveStreaming(lookup, reply));
    CheckServiceReply(reply, lookup, 166);
    CHECK(OSReadLittleInt32(reply.data(), 54) == 0xf47baaea);
    CHECK(reply[58] == 1);
    CHECK(OSReadLittleInt32(reply.data(), 127) == 0x33939e10);
    CHECK(OSReadLittleInt32(reply.data(), 131) == 0);
    CHECK(session.BasicAccepted());
    CHECK_FALSE(session.StreamingClientReady());
    reject(lookup);
    reject(Ready(client, 8));
    reject(Ready(stream, 1));
    auto otherMethod = ready;
    ++otherMethod[52];
    reject(otherMethod);
    REQUIRE(session.ReceiveStreaming(ready, reply));
    const Bytes expected{5, 0, 1, 0x9d, 0x23, 0x6f, 0x2f, 2, 1};
    CheckServiceReply(reply, ready, expected.size());
    CHECK(std::equal(expected.begin(), expected.end(), reply.begin() + 50));
    CHECK(session.BasicAccepted());
    CHECK(session.StreamingClientReady());
    reject(ready);
    reject(Ready(stream, 3));
}

TEST_CASE("USB Link requires a separate streaming invitation and matching 72 Hz acknowledgement", "[link][ipc]")
{
    constexpr uint64_t client = 0x200000001, stream = 0x300000001;
    constexpr std::string_view basicFlow = "00000000-0000-4000-8000-000000000004";
    constexpr std::string_view flow = "00000000-0000-4000-8000-000000000005";
    LinkIpc session;
    Bytes reply;
    PrepareBasic(session, client);
    REQUIRE(session.ReceiveService(BasicInvitation(client, basicFlow), reply));
    REQUIRE_FALSE(session.AcceptBasic().empty());
    REQUIRE(session.ReceiveService(BasicAck(client, basicFlow), reply));
    REQUIRE(session.ReceiveStreaming(Lookup(stream, 1, false, {"LinkStreamingClient"}), reply));
    REQUIRE(session.ReceiveStreaming(Ready(stream, 2), reply));
    REQUIRE(session.StreamingClientReady());
    CHECK_FALSE(session.StreamingInvitationReceived());
    CHECK(session.AcceptStreaming().empty());
    CHECK(session.Display().offeredAlphaModes.empty());
    CHECK(session.Display().offeredImageProcessingModes.empty());

    const auto reject = [&](Bytes request, size_t offset, uint8_t value) {
        auto copy = session;
        request.at(offset) = value;
        Bytes response{0xff};
        CHECK_FALSE(copy.ReceiveStreaming(request, response));
        CHECK(response.empty());
        CHECK(copy.BasicAccepted());
        CHECK_FALSE(copy.StreamingAccepted());
        CHECK(copy.Display().offeredAlphaModes == session.Display().offeredAlphaModes);
        CHECK(copy.Display().offeredImageProcessingModes == session.Display().offeredImageProcessingModes);
    };
    auto invite = BasicInvitation(stream, flow);
    invite[61] = 3;
    std::vector<uint16_t> alpha, processing;
    auto baseline = session;
    REQUIRE(baseline.ReceiveStreaming(invite, reply));
    const auto opaqueAcceptance = baseline.AcceptStreaming();
    REQUIRE_FALSE(opaqueAcceptance.empty());
    SECTION("Empty channel list") { REQUIRE(invite.size() == 907); }
    SECTION("Raw Streaming modes retain their order without changing the acceptance")
    {
        invite.erase(invite.begin() + 134, invite.begin() + 137);
        invite.insert(invite.begin() + 134, {
            1, 0xee, 0xff,                     // Camera options are ignored.
            3, 0xff, 0xff, 0, 0, 0x34, 0x12, // Alpha options
            2, 0x0e, 0xab, 0x21, 0           // Image processing options
        });
        invite[57] = 0xb8; // 860-byte message.
        invite[59] = 0xa0; // 272-byte invitation.
        SetBodySize(invite);
        alpha = {0xffff, 0, 0x1234};
        processing = {0xab0e, 0x21};
        reject(invite, 134, 127); // Camera count exceeds the remaining invitation.
        reject(invite, 137, 127); // Truncated alpha list.
        reject(invite, 144, 127); // Truncated processing after a valid alpha list.
        reject(invite, 332, 'Z'); // Invalid flow after both lists.
    }
    SECTION("1089-byte invitation with options and channels")
    {
        // Only the overall transfer length is based on the device. All field sizes are synthetic.
        invite[120] = 72; // Requested rate.
        invite[124] = 1; // Current streaming version, minimum zero.
        invite[134] = 1;
        invite.insert(invite.begin() + 135, {1, 0}); // One 16-bit option.
        invite[285] = 0x99; // 153-byte app version, compact count 99 01.
        invite.insert(invite.begin() + 286, 1);
        invite.insert(invite.begin() + 287, 153, 'X');
        invite.resize(invite.size() - 2);
        const auto channelOffset = invite.size();
        invite.insert(invite.end(), {
            54, 2, 25, 0, // Two 12-byte channel records with a shared descriptor.
            1, 0, 0, 0, 0, 4, 0, 0, 2, 0, 0, 0,
            2, 0, 0, 0, 0, 8, 0, 0, 3, 0, 0, 0
        });
        invite[57] = 0x8c; // 1030-byte message.
        invite[58] = 16;
        invite[59] = 0xc0; // 416-byte invitation.
        invite[60] = 6;
        SetBodySize(invite);
        REQUIRE(invite.size() == 1089);
        reject(invite, channelOffset, 56); // Last field is one byte shorter than its declared length.
    }
    SECTION("Quest 3S streaming HELLO word and channel counts")
    {
        // Match the observed structure sizes with synthetic strings and channel records.
        invite[70] = 31;
        invite[120] = 72;
        invite[124] = 1;
        invite[321] = 46; // Eleven 16-bit features.
        invite[322] = 11;
        invite.insert(invite.begin() + 331, {5, 0, 6, 0, 7, 0, 8, 0, 9, 0, 10, 0, 11, 0});
        invite[86] = 0;
        invite.erase(invite.begin() + 87, invite.begin() + 90);
        invite[65] = 16;
        invite.insert(invite.begin() + 70, 12, 'X'); // 248 bytes remain after the serial.
        invite.resize(invite.size() - 2);
        invite.insert(invite.end(), {0xbe, 2, 13, 25, 0}); // Shared descriptor, 159 channel bytes.
        for (uint8_t channel = 0; channel < 13; ++channel)
            invite.insert(invite.end(), {channel, 0, 0, 0, 0, 4, 0, 0, 2, 0, 0, 0});
        invite[57] = 0x8c; // 1030-byte message.
        invite[58] = 16;
        invite[59] = 0x9a; // 269-byte invitation.
        invite[60] = 4;
        SetBodySize(invite);
        REQUIRE(invite.size() == 1089);
        reject(invite, 129, 90); // Unsupported launch rate.
        reject(invite, 137, 2); // Unsupported minimum streaming version.
        reject(invite, 141, 1); // Unexpected pairing data.
        reject(invite, 143, 1); // Misaligned option list despite a valid transport marker.
        reject(invite, 147, 'Z'); // Invalid USB transport.
        reject(invite, 329, 'Z'); // Invalid flow UUID.
    }
    SECTION("Quest 3S Streaming reuses the established USB transport with a fresh flow")
    {
        invite[70] = 31;
        invite[120] = 72;
        invite[124] = 1;
        Bytes options{
            2, 0, 0, 2, 0, // Camera
            2, 1, 0, 2, 0, // Alpha
            2, 0, 0, 1, 0, // Image processing
            0               // Empty transport name
        };
        options.resize(options.size() + 20);
        options.insert(options.end(), {0, 16});
        options.insert(options.end(), 16, 'A');
        options.push_back(36);
        options.insert(options.end(), 36, 'B');
        options.insert(options.end(), {0, 0});
        // Keep the length-prefixed flow at the end of the invitation.
        invite.erase(invite.begin() + 134, invite.begin() + 284);
        invite.insert(invite.begin() + 134, options.begin(), options.end());
        invite[57] = 0xae; // 791-byte message without channel records.
        invite[58] = 12;
        invite[59] = 0x96; // 203-byte invitation.
        invite[60] = 3;
        SetBodySize(invite);
        auto empty = session;
        CHECK_FALSE(empty.ReceiveStreaming(invite, reply));
        CHECK(reply.empty());

        invite.resize(invite.size() - 2);
        const auto channels = invite.size();
        invite.insert(invite.end(), {0xbe, 2, 13, 25, 0});
        for (uint8_t channel = 0; channel <= 13; ++channel)
            if (channel != 12)
                invite.insert(invite.end(), {channel, 0, 0, 0, 0, 4, 0, 0, 2, 0, 0, 0});
        invite[57] = 0xec; // 950-byte message with a 159-byte channel list.
        invite[58] = 14;
        SetBodySize(invite);
        REQUIRE(invite.size() == 1009);
        alpha = {1, 2};
        processing = {0, 1};
        for (const size_t index : {140u, 145u})
        {
            auto missing = invite;
            missing[index] = 3; // Remove alpha 1 or processing 0 from this offer.
            auto probe = session;
            REQUIRE(probe.ReceiveStreaming(missing, reply));
            CHECK(probe.AcceptStreaming(LinkIpc::VideoMode::ProbeAlpha).empty());
            CHECK(probe.StreamingInvitationReceived());
            CHECK(probe.AcceptStreaming() == opaqueAcceptance);
        }
        reject(invite, 70, 1); // Basic HELLO cannot omit the transport.
        reject(invite, 120, 90);
        reject(invite, 124, 2);
        reject(invite, 128, 1);
        reject(invite, 144, 1); // Misaligned option list.
        reject(invite, 149, 1); // Nonempty malformed transport.
        reject(invite, 171, 15); // Shift the remaining metadata.
        reject(invite, 263, 'Z'); // Invalid flow UUID.
        reject(invite, channels + 2, 12); // Wrong record count.
        reject(invite, channels + 3, 24); // Wrong shared descriptor.
        reject(invite, channels + 5 + 12, 0); // Duplicate.
        reject(invite, channels + 5 + 11 * 12, 14); // Out of order.
        auto shifted = invite;
        for (size_t i = channels + 5 + 12; i < shifted.size(); i += 12)
            ++shifted[i];
        reject(shifted, channels + 5, 1); // Sorted but missing channel zero.
    }
    reject(invite, 61, 1); // Basic session type on the streaming handle.
    reject(invite, 36, 2); // Stale sequence.
    reject(invite, 31, 2); // Basic handle.
    auto failed = session;
    auto unsupported = invite;
    unsupported[66 + invite[65]] = 0xff;
    REQUIRE_FALSE(failed.ReceiveStreaming(unsupported, reply));
    CHECK(failed.StreamingFailed());
    CHECK_FALSE(failed.StreamingClientReady());
    CHECK(reply.empty());
    CHECK_FALSE(failed.ReceiveStreaming(invite, reply));
    CHECK(failed.AcceptStreaming().empty());
    CHECK_FALSE(session.ReceiveStreaming(Ready(stream, 2), reply));
    CHECK_FALSE(session.StreamingFailed());
    REQUIRE(session.ReceiveStreaming(invite, reply));
    REQUIRE(session.StreamingInvitationReceived());
    CHECK(session.Display().offeredAlphaModes == alpha);
    CHECK(session.Display().offeredImageProcessingModes == processing);
    const Bytes receipt{5, 0, 1, 0xb5, 0x6d, 0x4e, 0xf9, 2, 1};
    CheckServiceReply(reply, invite, receipt.size());
    CHECK(std::equal(receipt.begin(), receipt.end(), reply.begin() + 50));
    const auto ack = StreamingAck(stream, flow);
    REQUIRE(ack.size() == 128);
    auto probe = session;
    const auto alphaEvent = probe.AcceptStreaming(LinkIpc::VideoMode::ProbeAlpha);
    if (alpha == std::vector<uint16_t>{1, 2})
    {
        // The probe changes only the alpha word. No camera mode, optional
        // feature or channel may be added when asking about compositing.
        auto expected = opaqueAcceptance;
        constexpr std::string_view transportName = "USB_DISCO";
        const auto start = std::search(expected.begin(), expected.end(), transportName.begin(), transportName.end());
        REQUIRE(start != expected.end());
        const auto offset = size_t(start - expected.begin()) + transportName.size();
        REQUIRE(expected.size() > offset + 8);
        CHECK(OSReadLittleInt32(expected.data(), offset) == 0);
        CHECK(expected[offset + 8] == 0);
        expected[offset] = 1;
        CHECK(alphaEvent == expected);
        CHECK_FALSE(probe.StreamingAccepted());
        auto mismatched = probe;
        auto wrongFlow = ack;
        wrongFlow.back() = basicFlow.back();
        CHECK_FALSE(mismatched.ReceiveStreaming(wrongFlow, reply));
        CHECK_FALSE(mismatched.StreamingAccepted());
        REQUIRE(probe.ReceiveStreaming(ack, reply));
        CHECK(probe.StreamingAccepted());
        CheckAckReply(reply, ack);
        REQUIRE(probe.ReceiveCommand(DeliveryCommand(stream, 8), reply));
        CHECK(probe.StartVideo(1920, 1088).empty()); // An alpha probe cannot open video.
    }
    else
    {
        CHECK(alphaEvent.empty());
        CHECK_FALSE(probe.StreamingAccepted());
    }
    reject(ack, 36, 7); // No acceptance event yet.
    const auto acceptance = session.AcceptStreaming();
    CheckAcceptanceEvent(acceptance, stream, 3, flow);
    CHECK(acceptance == opaqueAcceptance);
    CHECK(session.AcceptStreaming().empty());
    CHECK_FALSE(session.StreamingAccepted());

    reject(ack, 36, 6);
    reject(ack, 31, 2);
    reject(ack, 45, 1); // Reply instead of a call.
    reject(ack, 59, 1); // Basic type.
    reject(ack, 63, 0); // Missing refresh selection.
    reject(BasicAck(stream, flow), 58, 3); // Well-formed optional without a rate.
    reject(ack, 65, 90); // Valid panel rate, different from the offer.
    reject(ack, ack.size() - 1, basicFlow.back());
    REQUIRE(session.ReceiveStreaming(ack, reply));
    REQUIRE(session.StreamingAccepted());
    CHECK(session.BasicAccepted());
    CheckAckReply(reply, ack);
    CHECK_FALSE(session.ReceiveStreaming(ack, reply));
    CHECK(reply.empty());
    CHECK(session.AcceptStreaming().empty());
}

TEST_CASE("USB Link acknowledges command delivery only on the accepted streaming handle", "[link][ipc]")
{
    constexpr uint64_t client = 0x200000001, stream = 0x300000001;
    constexpr std::string_view basicFlow = "00000000-0000-4000-8000-000000000004";
    constexpr std::string_view flow = "00000000-0000-4000-8000-000000000005";
    LinkIpc session;
    Bytes reply;
    CHECK(session.StartVideo(1920, 1088).empty());
    PrepareBasic(session, client);
    REQUIRE(session.ReceiveService(BasicInvitation(client, basicFlow), reply));
    REQUIRE_FALSE(session.AcceptBasic().empty());
    REQUIRE(session.ReceiveService(BasicAck(client, basicFlow), reply));
    REQUIRE(session.ReceiveStreaming(Lookup(stream, 1, false, {"LinkStreamingClient"}), reply));
    REQUIRE(session.ReceiveStreaming(Ready(stream, 2), reply));
    auto invite = BasicInvitation(stream, flow);
    invite[61] = 3;
    auto large = session;
    auto largeDisplay = invite;
    // Decoder limits in the extended invitation. A 32768-square BGRA image exceeds uint32_t.
    OSWriteLittleInt32(largeDisplay.data(), 326 + 187, 32768);
    OSWriteLittleInt32(largeDisplay.data(), 330 + 187, 32768);
    REQUIRE(large.ReceiveStreaming(largeDisplay, reply));
    REQUIRE_FALSE(large.AcceptStreaming().empty());
    REQUIRE(large.ReceiveStreaming(StreamingAck(stream, flow), reply));
    REQUIRE(large.ReceiveCommand(DeliveryCommand(stream, 8), reply));
    REQUIRE(large.Display().maxDecodeWidth == 32768);
    REQUIRE(large.Display().maxDecodeHeight == 32768);
    CHECK(large.StartVideo(32768, 32768).empty());
    CHECK_FALSE(large.StartVideo(1920, 1088).empty());

    REQUIRE(session.ReceiveStreaming(invite, reply));
    REQUIRE_FALSE(session.AcceptStreaming().empty());
    CHECK(session.StartVideo(1920, 1088).empty());
    auto command = DeliveryCommand(stream, 8);
    REQUIRE(command.size() == 4190);
    const auto reject = [&](const Bytes& request) {
        reply = {0xff};
        CHECK_FALSE(session.ReceiveCommand(request, reply));
        CHECK(reply.empty());
    };
    reject(command); // Streaming acknowledgement still pending.
    REQUIRE(session.ReceiveStreaming(StreamingAck(stream, flow), reply));
    REQUIRE(session.StreamingAccepted());
    CHECK(session.StartVideo(1920, 1088).empty());
    for (size_t offset : {19, 23, 31, 40, 45, 52, 56, 57, 58, 88, 89})
    {
        CAPTURE(offset);
        auto invalid = command;
        invalid[offset] ^= 1;
        reject(invalid);
    }
    auto stale = command;
    OSWriteLittleInt32(stale.data(), 36, 7);
    reject(stale);
    auto truncated = command;
    truncated.pop_back();
    SetBodySize(truncated);
    reject(truncated);
    CHECK(session.StartVideo(1920, 1088).empty());

    const auto setup = VideoSetup(stream, 10);
    REQUIRE(setup.size() == 269);
    const Bytes expected{5, 0, 1, 0xf1, 0x87, 0xf0, 0xc0, 2, 1};
    for (uint32_t sequence : {8u, 9u})
    {
        OSWriteLittleInt32(command.data(), 36, sequence);
        REQUIRE(session.ReceiveCommand(command, reply));
        CheckServiceReply(reply, command, expected.size());
        CHECK(std::equal(expected.begin(), expected.end(), reply.begin() + 50));
        reject(command); // Duplicate.
        CHECK(session.StreamingAccepted());
        if (sequence == 8)
        {
            CHECK_FALSE(session.ReceiveVideoSetup(setup)); // No channel announcement yet.
            CHECK(session.StartVideo(0, 1088).empty());
            CHECK(session.StartVideo(1920, 0).empty());
            CHECK(session.StartVideo(1919, 1088).empty());
            CHECK(session.StartVideo(1920, 1080).empty());
            CHECK(session.StartVideo(4112, 1088).empty());
            CHECK(session.StartVideo(1920, 2176).empty());
            auto video = ServiceRequest(11, stream, 0);
            video[45] = 1;
            video.insert(video.end(), {
                2, 0, 0xdb, 0xf8, 0x64, 0x5b, 0x4c, 0xb6, 0x7a, 0xb6,
                58, 0x80, 7, 0, 0, 0x40, 4, 0, 0, 0, 0x80, 0x7f, 0, // 1920 x 1088, BGRA bytes.
                32, 5, 0, 0, 0, 1, 0, 0, 0, 0, 0, 72, 0, 0, 0, 0, 1
            });
            SetBodySize(video);
            CHECK(session.StartVideo(1920, 1088) == video);
        }
        CHECK(session.StartVideo(1920, 1088).empty()); // Later commands must not rearm the proposal.
    }

    CHECK_FALSE(session.ReceiveVideoSetup(VideoSetup(client, 10)));
    CHECK_FALSE(session.ReceiveVideoSetup(VideoSetup(stream, 9)));
    for (size_t offset : {19, 23, 40, 45, 50, 53, 73, 89, 114, 117, 146, 149, 169, 175, 233, 251, 260})
    {
        CAPTURE(offset);
        auto invalid = setup;
        invalid[offset] ^= 1;
        CHECK_FALSE(session.ReceiveVideoSetup(invalid));
    }
    auto shortSetup = setup;
    shortSetup.pop_back();
    shortSetup[50] -= 2; // Valid structure, incomplete opaque suffix.
    SetBodySize(shortSetup);
    CHECK_FALSE(session.ReceiveVideoSetup(shortSetup));
    auto extra = setup;
    extra.push_back(0);
    SetBodySize(extra);
    CHECK_FALSE(session.ReceiveVideoSetup(extra));
    auto other = session;
    auto changed = setup;
    std::fill_n(changed.end() - 8, 8, 0);
    CHECK(other.ReceiveVideoSetup(changed));
    REQUIRE(session.ReceiveVideoSetup(setup));
    CHECK_FALSE(session.ReceiveVideoSetup(VideoSetup(stream, 11))); // One request per announcement.
    reject(DeliveryCommand(stream, 10)); // Setup consumed this sequence number.
    CHECK(session.ReceiveCommand(DeliveryCommand(stream, 11), reply));
    CHECK(session.StartVideo(1920, 1088).empty());
}

TEST_CASE("USB Link negotiates only common IPC capabilities with a transient endpoint", "[link][ipc]")
{
    auto offer = Packet(1, {2, 5, 4, 3, 6, 1}, transport);
    REQUIRE(offer.size() == 115);
    REQUIRE(offer[26] == 0xae);
    REQUIRE(offer[27] == 1);
    std::fill_n(offer.begin() + 53, 12, 0xcc);
    LinkIpc session;
    Bytes reply;
    REQUIRE(session.Receive(offer, reply));
    CHECK_FALSE(session.Negotiated());
    CheckServerOffer(reply, Packet(2, {1, 2}, "OXRSys"));
    LinkIpc another;
    Bytes other;
    REQUIRE(another.Receive(offer, other));
    REQUIRE(other.size() == reply.size());
    CHECK_FALSE(std::equal(reply.begin() + 36, reply.begin() + 44, other.begin() + 36));
    REQUIRE(session.Receive(Packet(3, {2, 1}), reply));
    CHECK(reply.empty());
    CHECK(session.Negotiated());
}

TEST_CASE("USB Link accepts short and plain doubled IPC field lengths", "[link][ipc]")
{
    for (uint8_t id : {1, 2})
    {
        auto offer = Packet(1, {id, 3, 4}, transport);
        REQUIRE(offer[27] == 1);
        offer.erase(offer.begin() + 27);
        --offer[10];
        LinkIpc session;
        Bytes reply;
        REQUIRE(session.Receive(offer, reply));
        CheckServerOffer(reply, Packet(2, {id}, "OXRSys"));
        REQUIRE(session.Receive(Packet(3, {id}), reply));
        CHECK(session.Negotiated());
    }
}

TEST_CASE("USB Link rejects malformed or fragmented IPC offers and invalid capabilities", "[link][ipc]")
{
    const auto reject = [](const Bytes& packet) {
        LinkIpc session;
        Bytes reply{0xff};
        CHECK_FALSE(session.Receive(packet, reply));
        CHECK(reply.empty());
        CHECK_FALSE(session.Negotiated());
        CHECK_FALSE(session.Receive(Packet(3, {1, 2}), reply));
    };
    const auto offer = Packet(1, {2, 5, 4, 3, 6, 1}, transport);
    for (size_t length = 0; length < offer.size(); ++length)
        reject(Bytes(offer.begin(), offer.begin() + length));
    for (size_t offset : {0, 1, 2, 9, 10, 17, 18, 22, 24, 26, 27, 28, 65})
    {
        CAPTURE(offset);
        auto damaged = offer;
        damaged[offset] ^= 0x80;
        reject(damaged);
    }
    reject(Packet(1, {3, 4, 5}));
    reject(Packet(1, {0, 1}));
    reject(Packet(1, {1, 2, 1}));
    reject(Packet(2, {1, 2}));
    reject(Packet(3, {1, 2}));
}

TEST_CASE("USB Link requires an exact IPC confirmation before completing negotiation", "[link][ipc]")
{
    const auto offer = Packet(1, {3, 1}, "link");
    for (const auto& invalid : {offer, Packet(3, {}), Packet(3, {1, 2}), Packet(3, {1, 3}),
                                Packet(3, {2}), Packet(3, {1}, "link")})
    {
        LinkIpc session;
        Bytes reply;
        REQUIRE(session.Receive(offer, reply));
        CHECK_FALSE(session.Receive(invalid, reply));
        CHECK_FALSE(session.Negotiated());
        CHECK(reply.empty());
        CHECK_FALSE(session.Receive(Packet(3, {1}), reply));
    }
}

// SPDX-License-Identifier: MPL-2.0

#include "LinkDiscovery.h"

#include <catch2/catch_test_macros.hpp>
#include <uuid/uuid.h>

#include <algorithm>
#include <cstdlib>
#include <fstream>
#include <future>
#include <string_view>

namespace
{
using namespace oxrsys::link;
using State = LinkDiscovery::State;
using Control = LinkDiscovery::Control;
using Bytes = std::vector<uint8_t>;
const Bytes version{'0', '0', '0', '1', '0', '0', '0', '1'};
constexpr std::string_view service = "HighwindService";

// Never use a developer's real host ID, including when running outside CTest.
struct DiscoveryHome
{
    std::filesystem::path root;
    std::filesystem::path id;

    DiscoveryHome()
    {
        auto pattern = (std::filesystem::temp_directory_path() / "oxrsys-discovery-XXXXXX").string();
        REQUIRE(mkdtemp(pattern.data()) != nullptr);
        root = pattern;
        id = root / "Library/Application Support/OXRSys/link-host-id";
    }

    ~DiscoveryHome()
    {
        std::error_code error;
        std::filesystem::remove_all(root, error);
    }
};

const std::filesystem::path& TestHostId()
{
    static const DiscoveryHome home;
    return home.id;
}

Bytes ConnectRequest()
{
    Bytes request(208);
    request[0] = 2;
    request[4] = 16;
    std::copy(service.begin(), service.end(), request.begin() + 120);
    request[188] = 5;
    request[200] = 8;
    request[204] = 10;
    return request;
}

Bytes PairingRequest()
{
    Bytes request(48);
    request[0] = 3;
    request[4] = 0x10;
    request[12] = 1;
    request[32] = 0xa2;
    return request;
}

Bytes PairingData()
{
    Bytes data(304, 0x2a);
    std::fill_n(data.begin(), 16, 0);
    data[0] = 1;
    data[4] = 0x20;
    data[13] = 1; // 256-byte opaque field, followed by the client nonce
    return data;
}

Bytes TopicRequest(uint8_t token)
{
    Bytes request(56);
    request[0] = 2;
    request[4] = 0x50;
    for (uint8_t i = 0; i < 15; ++i)
        request[8 + i] = i + 1;
    request[23] = token;
    request[40] = 3;
    request[44] = token - 1;
    return request;
}

struct TestDiscovery
{
    LinkDiscovery host;
    LinkIdentity peer;
    std::vector<Bytes> replies;
    Bytes hostCertificate;

    void Greet(std::string_view request, std::string_view expected)
    {
        std::string response;
        for (const uint8_t c : request)
        {
            REQUIRE(host.Receive({&c, 1}, replies));
            for (const auto& reply : replies)
            {
                REQUIRE(reply.size() == 1);
                response.push_back(char(reply.front()));
            }
        }
        REQUIRE(response == expected);
    }

    void Start()
    {
        if (host.GetState() != State::Welcome)
            REQUIRE(host.Initialize(TestHostId()));
        Greet("047200010001commlib_client_welcome_message", "047200010001commlib_server_welcome_ack");
        REQUIRE(host.GetState() == State::Welcome2);
        Greet("153000010001commlib_client_phase2_welcome_message", "153000010001commlib_server_phase2_welcome_ack");
        REQUIRE(host.GetState() == State::Version);
    }

    void Version()
    {
        const auto packet = LinkMessage(205, version);
        REQUIRE(host.Receive(packet, replies));
        REQUIRE(replies.size() == 1);
        REQUIRE(replies.front() == packet);
        REQUIRE(host.GetState() == State::Certificate);
    }

    Bytes Challenge()
    {
        if (peer.Certificate().empty())
            REQUIRE(peer.Initialize());
        REQUIRE(host.Receive(LinkMessage(205, peer.Certificate()), replies));
        REQUIRE(host.GetState() == State::Challenge);
        REQUIRE(replies.size() == 1);
        REQUIRE(replies[0].size() > 8);
        hostCertificate.assign(replies[0].begin() + 8, replies[0].end());
        REQUIRE(peer.SetPeer(hostCertificate));
        const Bytes challenge{0xff, 0, 3, 4, 5, 6, 7, 8};
        REQUIRE(host.Receive(LinkMessage(205, peer.Encrypt(challenge)), replies));
        REQUIRE(host.GetState() == State::Confirmation);
        REQUIRE(replies.size() == 2);
        for (const auto& reply : replies)
        {
            REQUIRE(reply.size() == 264);
            REQUIRE(reply == LinkMessage(205, std::span(reply).subspan(8)));
        }
        REQUIRE(peer.Decrypt(std::span(replies[0]).subspan(8)) == challenge);
        auto answer = peer.Decrypt(std::span(replies[1]).subspan(8));
        REQUIRE(answer.size() == 8);
        return answer;
    }

    void Verify()
    {
        Start();
        Version();
        const auto answer = Challenge();
        REQUIRE(host.Receive(LinkMessage(205, peer.Encrypt(answer)), replies));
        REQUIRE(replies.empty());
        REQUIRE(host.GetState() == State::Connect);
    }

    void Connect()
    {
        Verify();
        REQUIRE(host.Receive(LinkMessage(205, ConnectRequest()), replies));
        REQUIRE(host.GetState() == State::Connected);
        REQUIRE(replies.size() == 1);
    }

    void BeginPairing()
    {
        REQUIRE(host.Receive(LinkMessage(206, PairingRequest()), replies));
        REQUIRE(host.GetState() == State::Pairing);
        REQUIRE(replies.size() == 1);
        REQUIRE(replies.front() == LinkMessage(206, Bytes{3, 0, 0, 0, 0x11, 0, 0, 0}));
    }

    Bytes Exchange()
    {
        REQUIRE(host.Receive(LinkMessage(206, PairingData()), replies));
        REQUIRE(host.GetState() == State::AwaitingConfirmation);
        REQUIRE(replies.size() == 1);
        const auto& reply = replies.front();
        REQUIRE(reply.size() == 56);
        Bytes expected(48);
        expected[0] = 1;
        expected[4] = 0x21;
        std::copy(reply.begin() + 24, reply.end(), expected.begin() + 16);
        CHECK(reply == LinkMessage(206, expected));
        return {reply.begin() + 24, reply.end()};
    }

    void Confirm()
    {
        REQUIRE(host.Receive(LinkMessage(206, Bytes{1, 0, 0, 0, 0x30, 0, 0, 0}), replies));
        REQUIRE(host.GetState() == State::Confirming);
        REQUIRE(replies.size() == 1);
        CHECK(replies.front() == LinkMessage(206, Bytes{1, 0, 0, 0, 0x31, 0, 0, 0}));
    }

    void Pair()
    {
        Connect();
        BeginPairing();
        Exchange();
        Confirm();
        Bytes result(16);
        result[0] = 1;
        result[4] = 0x41;
        result[8] = 2;
        REQUIRE(host.Receive(LinkMessage(206, result), replies));
        REQUIRE(host.GetState() == State::Paired);
    }
};
} // namespace

TEST_CASE("USB Link discovery resumes partial greetings and acknowledges repeats byte by byte", "[link][discovery]")
{
    TestDiscovery session;
    REQUIRE(session.host.Initialize(TestHostId()));
    session.Greet("001commlib_client_welcome_message", "");
    session.Greet("123X00010001commlib_client_welcome_message", "");
    REQUIRE(session.host.GetState() == State::Welcome);
    for (int i = 0; i < 2; ++i)
        session.Greet("047200010001commlib_client_welcome_message", "047200010001commlib_server_welcome_ack");
    for (int i = 0; i < 2; ++i)
        session.Greet("975300010001commlib_client_phase2_welcome_message", "975300010001commlib_server_phase2_welcome_ack");
    session.Version();
}

TEST_CASE("USB Link discovery rejects invalid framing and out-of-order messages", "[link][discovery]")
{
    TestDiscovery session;
    REQUIRE(LinkMessage(0x10203040, Bytes{1, 2}) == Bytes{0, 0, 0, 2, 0x10, 0x20, 0x30, 0x40, 1, 2});
    auto packet = LinkMessage(205, version);
    SECTION("Framed message before greetings") { REQUIRE(session.host.Initialize(TestHostId())); }
    SECTION("Truncated header") { session.Start(); packet.resize(7); }
    SECTION("Incorrect payload length") { session.Start(); packet.pop_back(); }
    SECTION("Incorrect topic") { session.Start(); packet[4] = 1; }
    SECTION("Unsupported version") { session.Start(); packet.back() = '2'; }
    SECTION("Invalid peer certificate") { session.Start(); session.Version(); }
    REQUIRE_FALSE(session.host.Receive(packet, session.replies));
    CHECK(session.replies.empty());
    CHECK(session.host.GetState() == State::Failed);
}

TEST_CASE("USB Link discovery requires a verified challenge before accepting HighwindService", "[link][discovery]")
{
    TestDiscovery session;
    session.Start();
    session.Version();
    auto answer = session.Challenge();
    answer[7] ^= 1;
    REQUIRE_FALSE(session.host.Receive(LinkMessage(205, session.peer.Encrypt(answer)), session.replies));
    CHECK(session.replies.empty());
    CHECK(session.host.GetState() == State::Failed);
}

TEST_CASE("USB Link discovery negotiates HighwindService and identifies OXRSys", "[link][discovery]")
{
    TestDiscovery session;
    session.Verify();
    auto request = ConnectRequest();

    SECTION("ConnectAck identifies this host and the negotiated service")
    {
        REQUIRE(session.host.Receive(LinkMessage(205, request), session.replies));
        REQUIRE(session.host.GetState() == State::Connected);
        REQUIRE(session.replies.size() == 1);
        const auto& reply = session.replies.front();
        REQUIRE(reply.size() == 184);
        Bytes expected(176);
        expected[0] = 2;
        expected[4] = 17;
        expected[8] = 10;
        std::copy_n(reply.begin() + 24, 16, expected.begin() + 16);
        CHECK((expected[22] & 0xf0) == 0x40);
        CHECK((expected[24] & 0xc0) == 0x80);
        std::copy_n("OXRSys USB", 10, expected.begin() + 32);
        std::copy(service.begin(), service.end(), expected.begin() + 96);
        expected[164] = 5;
        CHECK(reply == LinkMessage(205, expected));
    }
    SECTION("Invalid requests never get an acknowledgement")
    {
        SECTION("Truncated request") { request.pop_back(); }
        SECTION("Wrong service") { request[120] = 'X'; }
        SECTION("Wrong revision") { request[188] = 4; }
        SECTION("Unsupported version range") { request[204] = 9; }
        REQUIRE_FALSE(session.host.Receive(LinkMessage(205, request), session.replies));
        CHECK(session.replies.empty());
        CHECK(session.host.GetState() == State::Failed);
    }
}

TEST_CASE("USB Link publishes one public host UUID for concurrent apps and later launches", "[link][discovery]")
{
    DiscoveryHome home;
    TestDiscovery first, second, later;
    auto starting = std::async(std::launch::async, [&] { return first.host.Initialize(home.id); });
    REQUIRE(second.host.Initialize(home.id));
    REQUIRE(starting.get());
    first.Connect();
    second.Connect();
    REQUIRE(later.host.Initialize(home.id));
    later.Connect();
    const auto& ack = first.replies.front();
    REQUIRE(ack.size() == 184);
    CHECK(second.replies.front() == ack);
    CHECK(later.replies.front() == ack);
    CHECK(first.hostCertificate != second.hostCertificate);
    CHECK(first.hostCertificate != later.hostCertificate);

    std::ifstream input(home.id);
    const std::string saved{std::istreambuf_iterator<char>(input), {}};
    REQUIRE(saved.size() == 36);
    uuid_t id;
    REQUIRE(uuid_parse(saved.c_str(), id) == 0);
    CHECK(std::equal(std::begin(id), std::end(id), ack.begin() + 24));
    for (const auto& entry : std::filesystem::directory_iterator(home.id.parent_path()))
        CHECK(entry.path() == home.id);
}

TEST_CASE("USB Link preserves an invalid host ID instead of registering another PC", "[link][discovery]")
{
    DiscoveryHome home;
    std::filesystem::create_directories(home.id.parent_path());
    for (const auto* invalid : {"", "incomplete", "00000000-0000-0000-0000-000000000000",
                                "00000000-0000-1000-8000-000000000001", "00000000-0000-4000-8000-000000000001x"})
    {
        CAPTURE(invalid);
        std::ofstream(home.id) << invalid;
        LinkDiscovery host;
        CHECK_FALSE(host.Initialize(home.id));
        CHECK(host.GetState() == State::Failed);
        std::ifstream input(home.id);
        REQUIRE(input.good());
        const std::string saved{std::istreambuf_iterator<char>(input), {}};
        CHECK(saved == invalid);
    }
}

TEST_CASE("USB Link pairs only after a successful wired confirmation and reuses the XR session identity", "[link][discovery]")
{
    TestDiscovery session;
    session.Connect();
    const auto ack = session.replies.front();
    const auto certificate = session.hostCertificate;
    session.BeginPairing();
    const auto nonce = session.Exchange();
    session.Confirm();
    Bytes result(16);
    result[0] = 1;
    result[4] = 0x41;
    SECTION("Success and reconnect")
    {
        result[8] = 2;
        REQUIRE(session.host.Receive(LinkMessage(206, result), session.replies));
        CHECK(session.replies.empty());
        CHECK(session.host.GetState() == State::Paired);
        session.Connect();
        CHECK(session.replies.front() == ack);
        CHECK(session.hostCertificate == certificate);
        session.BeginPairing();
        CHECK(session.Exchange() != nonce);
    }
    SECTION("Rejected by the headset")
    {
        result[8] = 1;
        REQUIRE_FALSE(session.host.Receive(LinkMessage(206, result), session.replies));
        CHECK(session.replies.empty());
        CHECK(session.host.GetState() == State::Failed);
        Bytes reply{0xff};
        CHECK(session.host.ReceiveControl(LinkMessage(205, TopicRequest(1)), 1, reply) == Control::Invalid);
        CHECK(reply.empty());
    }
}

TEST_CASE("USB Link refuses unsolicited confirmations and invalid pairing packets", "[link][discovery]")
{
    TestDiscovery session;
    session.Connect();
    auto topic = 206u;
    auto request = PairingRequest();
    SECTION("Unexpected topic") { topic = 205; }
    SECTION("Automatic USB confirmation not requested") { request[12] = 0; }
    SECTION("Unknown capability") { request[31] = 1; }
    SECTION("No pairing attempt UUID") { request[32] = 0; }
    SECTION("Early confirmation") { request = Bytes{1, 0, 0, 0, 0x30, 0, 0, 0}; }
    SECTION("Invalid exchange size or metadata")
    {
        session.BeginPairing();
        request = PairingData();
        SECTION("Truncated nonce") { request.pop_back(); }
        SECTION("Inconsistent lengths") { request[12] = 255; }
    }
    REQUIRE_FALSE(session.host.Receive(LinkMessage(topic, request), session.replies));
    CHECK(session.replies.empty());
    CHECK(session.host.GetState() == State::Failed);
}

TEST_CASE("USB Link only admits negotiated IPC topics after pairing", "[link][discovery]")
{
    TestDiscovery session;
    auto& host = session.host;
    Bytes reply{0xff};
    session.Connect();
    CHECK(host.ReceiveControl(LinkMessage(205, TopicRequest(1)), 1, reply) == Control::Invalid);
    CHECK(reply.empty());
    session.Pair();
    const auto data0 = LinkMessage(0, Bytes{1});
    const auto data1 = LinkMessage(1, Bytes(16320));
    CHECK(host.ReceiveControl(data0, 1, reply) == Control::Invalid);

    auto checkAck = [&](uint8_t token) {
        auto request = TopicRequest(token);
        // The second request has extra metadata. Only the 16-byte token
        // belongs in the reply, even for a repeated request.
        if (token == 2)
        {
            std::fill_n(request.begin() + 24, 16, 0xaa);
            std::fill(request.begin() + 48, request.end(), 0xbb);
        }
        REQUIRE(host.ReceiveControl(LinkMessage(205, request), 1, reply) == Control::Topic);
        Bytes expected(56);
        expected[3] = 48;
        expected[7] = 205;
        expected[8] = 2;
        expected[12] = 0x51;
        std::copy_n(request.begin() + 8, 16, expected.begin() + 16);
        expected[48] = 0xc0; // 16320 bytes, little-endian
        expected[49] = 0x3f;
        CHECK(reply == expected);
    };
    checkAck(1);
    checkAck(1);
    CHECK_FALSE(host.HasTopics());
    auto collision = TopicRequest(1);
    collision[44] = 1;
    CHECK(host.ReceiveControl(LinkMessage(205, collision), 1, reply) == Control::Invalid);
    collision = TopicRequest(2);
    collision[44] = 0;
    CHECK(host.ReceiveControl(LinkMessage(205, collision), 1, reply) == Control::Invalid);
    CHECK_FALSE(host.HasTopics());
    CHECK(host.ReceiveControl(data0, 1, reply) == Control::Data);
    CHECK(reply.empty());
    CHECK(host.ReceiveControl(data1, 1, reply) == Control::Invalid);
    checkAck(2);
    REQUIRE(host.HasTopics());
    checkAck(1);
    checkAck(2);
    CHECK(host.ReceiveControl(LinkMessage(205, TopicRequest(3)), 1, reply) == Control::Invalid);
    CHECK(reply.empty());
    CHECK(host.ReceiveControl(LinkMessage(2, Bytes{1}), 1, reply) == Control::Invalid);
    CHECK(host.ReceiveControl(LinkMessage(1, Bytes{}), 1, reply) == Control::Invalid);
    CHECK(host.ReceiveControl(LinkMessage(1, Bytes(16321)), 1, reply) == Control::Invalid);
    CHECK(host.ReceiveControl(data1, 1, reply) == Control::Data);
}

TEST_CASE("USB Link discovery accepts only the two control topics", "[link][discovery]")
{
    TestDiscovery session;
    session.Pair();
    auto& host = session.host;
    Bytes reply;
    for (uint8_t token : {1, 2})
        REQUIRE(host.ReceiveControl(LinkMessage(205, TopicRequest(token)), 1, reply) == Control::Topic);

    for (uint8_t index : {2, 3, 4})
    {
        CHECK(host.ReceiveControl(LinkMessage(205, TopicRequest(index + 1)), 1, reply) == Control::Invalid);
        CHECK(reply.empty());
        CHECK(host.ReceiveControl(LinkMessage(index, Bytes{1}), 1, reply) == Control::Invalid);
        CHECK(host.HasTopics());
        CHECK(host.ReceiveControl(LinkMessage(1, Bytes{1}), 1, reply) == Control::Data);
    }
}

TEST_CASE("USB Link rejects invalid topic requests without allocating a topic", "[link][discovery]")
{
    TestDiscovery session;
    session.Pair();
    auto request = TopicRequest(1);
    auto packet = LinkMessage(205, request);
    packet.pop_back();
    auto zeroToken = request;
    std::fill_n(zeroToken.begin() + 8, 16, 0);
    auto wrongVersion = request;
    wrongVersion[0] = 1;
    auto wrongType = request;
    wrongType[4] = 0x51;
    auto otherClass = request;
    otherClass[40] = 2;
    request.pop_back();
    for (const auto& invalid : {Bytes(7), packet, LinkMessage(205, request), LinkMessage(205, zeroToken),
                                LinkMessage(205, wrongVersion), LinkMessage(205, wrongType),
                                LinkMessage(205, otherClass), LinkMessage(205, TopicRequest(2)),
                                LinkMessage(206, TopicRequest(1))})
    {
        Bytes reply{0xff};
        CHECK(session.host.ReceiveControl(invalid, 1, reply) == Control::Invalid);
        CHECK(reply.empty());
        CHECK(session.host.ReceiveControl(LinkMessage(0, Bytes{1}), 1, reply) == Control::Invalid);
    }
}

TEST_CASE("USB Link closes only its own active DISCO connection", "[link][discovery]")
{
    TestDiscovery session;
    auto& host = session.host;
    CHECK(host.BeginClose().empty());
    session.Pair();
    Bytes reply;
    REQUIRE(host.ReceiveControl(LinkMessage(205, TopicRequest(1)), 1, reply) == Control::Topic);
    REQUIRE(host.ReceiveControl(LinkMessage(205, TopicRequest(2)), 1, reply) == Control::Topic);
    SECTION("Host requests a disconnect")
    {
        CHECK(host.BeginClose() == LinkMessage(205, Bytes{1, 0, 0, 0, 0x22, 0, 0, 0}));
        CHECK_FALSE(host.HasTopics());
        CHECK(host.BeginClose().empty());
        CHECK(host.ReceiveControl(LinkMessage(205, TopicRequest(1)), 1, reply) == Control::Invalid);
        CHECK(reply.empty());
    }
    SECTION("Quest closes the session")
    {
        CHECK(host.GetState() == State::Paired);
    }
    const auto end = LinkMessage(205, Bytes{1, 0, 0, 0, 0x20, 0, 0, 0});
    CHECK(host.ReceiveControl(end, 2, reply) == Control::Disconnected);
    CHECK(reply == LinkMessage(205, Bytes{1, 0, 0, 0, 0x21, 0, 0, 0}));
    CHECK(host.GetState() == State::Closed);
    CHECK_FALSE(host.HasTopics());
    CHECK(host.ReceiveControl(end, 2, reply) == Control::Invalid);
    CHECK(reply.empty());
}

TEST_CASE("USB Link matches clock acknowledgements once and clears negotiation on reconnect", "[link][discovery]")
{
    TestDiscovery session;
    session.Pair();
    auto& host = session.host;
    Bytes reply;
    constexpr uint64_t stamp = 0x1122334455667788ULL;
    const auto ping = LinkMessage(205, Bytes{1, 0, 0, 0, 0x30, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8});
    const Bytes expected{1, 0, 0, 0, 0x31, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8,
                         0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11,
                         0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11};
    Bytes ack(32);
    ack[0] = 1;
    ack[4] = 0x32;
    std::copy_n(expected.begin() + 16, 8, ack.begin() + 8);
    const auto clock = LinkMessage(205, ack);
    CHECK(host.ReceiveControl(clock, stamp, reply) == Control::Invalid);
    CHECK(host.ReceiveControl(ping, 0, reply) == Control::Invalid);
    REQUIRE(host.ReceiveControl(ping, stamp, reply) == Control::Ping);
    CHECK(reply == LinkMessage(205, expected));
    ack[15] ^= 1;
    CHECK(host.ReceiveControl(LinkMessage(205, ack), stamp + 1, reply) == Control::Invalid);
    CHECK(reply.empty());
    CHECK(host.ReceiveControl(clock, stamp + 2, reply) == Control::Clock);
    CHECK(reply.empty());
    CHECK(host.ReceiveControl(clock, stamp + 3, reply) == Control::Invalid);

    REQUIRE(host.ReceiveControl(LinkMessage(205, TopicRequest(1)), stamp, reply) == Control::Topic);
    REQUIRE(host.ReceiveControl(LinkMessage(205, TopicRequest(2)), stamp, reply) == Control::Topic);
    REQUIRE(host.HasTopics());
    REQUIRE(host.ReceiveControl(ping, stamp, reply) == Control::Ping);
    session.Pair();
    CHECK_FALSE(host.HasTopics());
    CHECK(host.ReceiveControl(clock, stamp + 4, reply) == Control::Invalid);
    CHECK(reply.empty());
    CHECK(host.ReceiveControl(LinkMessage(0, Bytes{1}), stamp, reply) == Control::Invalid);
}

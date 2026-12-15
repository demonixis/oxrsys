// SPDX-License-Identifier: MPL-2.0

#include "LinkHomeBridge.h"
#include "RuntimeSockets.h"

#include <catch2/catch_test_macros.hpp>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>

namespace
{
using namespace oxrsys::link;
namespace net = oxrsys::runtime_socket;

struct Endpoints
{
    char directory[32] = "/tmp/oxrsys-link-XXXXXX";
    std::string path;
    LinkHomeBridge host, game;

    Endpoints()
    {
        REQUIRE(mkdtemp(directory));
        path = std::string(directory) + "/video";
    }

    ~Endpoints()
    {
        game.Close();
        host.Close();
        std::error_code error;
        std::filesystem::remove_all(directory, error);
    }

    void Connect()
    {
        REQUIRE(host.Listen(path));
        REQUIRE(game.Join(path));
        REQUIRE_FALSE(host.HasPeer());
        host.Poll();
        REQUIRE(host.HasPeer());
    }

    bool Pump(auto receive)
    {
        for (int i = 0; i < 128; ++i)
        {
            host.Poll();
            game.Poll();
            if (receive())
                return true;
        }
        return false;
    }
};

HomeTracking Tracking()
{
    HomeTracking t;
    t.codec = qb::codec::kHevc;
    t.limit = qb::kConservativeCap.slice;
    t.width = 1600;
    t.height = 896;
    t.legacy = 1;
    std::strcpy(t.product, "Oculus Quest");
    t.packet.timestampNs = 1234567;
    t.packet.headOrientation[3] = 1;
    t.packet.rightTrigger = 0.75f;
    return t;
}

TEST_CASE("Link Home transfers tracking, an encoded frame and haptics in opposite directions", "[link][bridge]")
{
    Endpoints ep;
    ep.Connect();
    const auto source = Tracking();
    HomeTracking tracking;
    REQUIRE_FALSE(ep.game.ReceiveTracking(tracking));
    REQUIRE_FALSE(ep.game.SendTracking(source));
    auto invalid = source;
    invalid.width = UINT32_MAX;
    CHECK_FALSE(ep.host.SendTracking(invalid));
    REQUIRE(ep.host.SendTracking(source));
    REQUIRE(ep.Pump([&] { return ep.game.ReceiveTracking(tracking); }));
    CHECK(tracking.codec == source.codec);
    CHECK(tracking.limit == source.limit);
    CHECK(tracking.width == 1600);
    CHECK(tracking.height == 896);
    CHECK(tracking.legacy == 1);
    CHECK(std::strcmp(tracking.product, source.product) == 0);
    CHECK(tracking.packet.timestampNs == 1234567);
    CHECK(tracking.packet.rightTrigger == 0.75f);

    Picture picture, received;
    picture.options.picture_height = 896;
    picture.options.vsync_lead_ns = 16'000'000;
    const float rotation[]{0, 0, 0, 1}, position[]{0.5f, 1.6f, -2}, fov[]{-0.8f, 0.7f, 0.8f, -0.75f};
    picture.SetRenderPose(rotation, position, fov, fov);
    for (uint8_t type : {64, 66, 68, 38})
        picture.Append(qb::Bytes{0, 0, 0, 1, type, 1}, tracking.codec, tracking.limit);
    REQUIRE(picture.Complete(tracking.codec));
    HomeHaptics commands, output;
    auto& command = commands[1].emplace();
    command.hand = 1;
    command.amplitude = 0.5f;
    command.durationMs = 100;
    command.frequency = 50;
    auto bad = commands;
    bad[1]->amplitude = std::numeric_limits<float>::quiet_NaN();
    CHECK_FALSE(ep.game.SendFrame(picture, bad));
    REQUIRE(ep.game.SendFrame(picture, commands));
    REQUIRE(ep.Pump([&] { return ep.host.ReceiveFrame(received, output); }));
    CHECK(received.video == picture.video);
    CHECK(received.parameters == picture.parameters);
    CHECK(received.options.intra);
    CHECK(received.options.picture_height == 896);
    CHECK(received.options.vsync_lead_ns == 16'000'000);
    REQUIRE(received.options.render_pose);
    CHECK(received.options.render_pose->position[0] == 0.5f);
    CHECK(received.options.rectify_mesh_id == 1001);
    REQUIRE(received.options.fov);
    CHECK((*received.options.fov)[1].down == (*picture.options.fov)[1].down);
    CHECK_FALSE(output[0]);
    REQUIRE(output[1]);
    CHECK(output[1]->hand == 1);
    CHECK(output[1]->amplitude == 0.5f);
    CHECK(output[1]->durationMs == 100);
    CHECK(output[1]->frequency == 50);

    Picture predicted;
    predicted.options.picture_height = 896;
    predicted.options.intra = false;
    predicted.video = {0, 0, 0, 1, 2, 1};
    REQUIRE(ep.game.SendFrame(predicted, {}));
    REQUIRE(ep.Pump([&] { return ep.host.ReceiveFrame(received, output); }));
    CHECK(received.video == predicted.video);
    CHECK(received.parameters.empty());
    CHECK_FALSE(received.options.intra);
    CHECK_FALSE(received.options.render_pose);
    CHECK_FALSE(received.options.fov);
    CHECK_FALSE(received.options.rectify_mesh_id);
    CHECK_FALSE(output[1]);
}

TEST_CASE("Link Home bounds backpressure and clears partial data before the next game", "[link][bridge]")
{
    Endpoints ep;
    ep.Connect();
    HomeTracking tracking;
    REQUIRE(ep.host.SendTracking(Tracking()));
    REQUIRE(ep.Pump([&] { return ep.game.ReceiveTracking(tracking); }));
    Picture frame, result;
    HomeHaptics haptics;
    frame.options.intra = false;
    frame.options.picture_height = 896;
    frame.video.resize(tracking.limit + 1, 0x5a);
    CHECK_FALSE(ep.game.SendFrame(frame, {}));
    frame.video.pop_back();
    unsigned queued = 0;
    while (queued < 64)
    {
        frame.video.front() = uint8_t(queued);
        if (!ep.game.SendFrame(frame, {}))
            break;
        ++queued;
    }
    REQUIRE(queued > 0);
    REQUIRE(queued < 64);
    REQUIRE(ep.game.HasPeer());
    for (unsigned i = 0; i < queued; ++i)
    {
        REQUIRE(ep.Pump([&] { return ep.host.ReceiveFrame(result, haptics); }));
        frame.video.front() = uint8_t(i);
        CHECK(result.video == frame.video);
    }
    REQUIRE(ep.game.SendFrame(frame, {}));
    ep.host.DropPeer();
    REQUIRE(ep.Pump([&] { ep.game.ReceiveTracking(tracking); return !ep.game.HasPeer(); }));
    REQUIRE(ep.game.Join(ep.path));
    ep.host.Poll();
    REQUIRE(ep.host.HasPeer());
    CHECK_FALSE(ep.host.ReceiveFrame(result, haptics));
    REQUIRE(ep.host.SendTracking(Tracking()));
    REQUIRE(ep.Pump([&] { return ep.game.ReceiveTracking(tracking); }));
    frame.video = {0, 0, 0, 1, 2, 1};
    REQUIRE(ep.game.SendFrame(frame, {}));
    REQUIRE(ep.Pump([&] { return ep.host.ReceiveFrame(result, haptics); }));
    CHECK(result.video == frame.video);
    ep.game.Close();
    CHECK_FALSE(ep.host.ReceiveFrame(result, haptics));
    CHECK_FALSE(ep.host.HasPeer());
}

TEST_CASE("Link Home refuses unsafe paths and leaves replacement files alone", "[link][bridge]")
{
    Endpoints ep;
    CHECK_FALSE(ep.game.Join(ep.path));
    CHECK_FALSE(ep.host.Listen(ep.path + std::string(120, 'a')));
    REQUIRE(chmod(ep.directory, 0755) == 0);
    CHECK_FALSE(ep.host.Listen(ep.path));
    REQUIRE(chmod(ep.directory, 0700) == 0);
    REQUIRE(ep.host.Listen(ep.path));
    CHECK_FALSE(ep.game.Listen(ep.path));
    REQUIRE(chmod(ep.directory, 0755) == 0);
    CHECK_FALSE(ep.game.Join(ep.path));
    REQUIRE(chmod(ep.directory, 0700) == 0);
    REQUIRE(unlink(ep.path.c_str()) == 0);
    std::ofstream(ep.path) << "unrelated";
    ep.host.Close();
    REQUIRE(std::filesystem::is_regular_file(ep.path));
    CHECK_FALSE(ep.host.Listen(ep.path));
    CHECK_FALSE(ep.game.Join(ep.path));
    CHECK(std::filesystem::file_size(ep.path) == 9);
}

TEST_CASE("Link Home rejects a partial or invalid wire header without publishing a frame", "[link][bridge]")
{
    Endpoints ep;
    REQUIRE(ep.host.Listen(ep.path));
    int fd = net::Create(AF_UNIX, SOCK_STREAM, 0);
    REQUIRE(fd >= 0);
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    address.sun_len = sizeof(address);
    std::strcpy(address.sun_path, ep.path.c_str());
    REQUIRE(connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0);
    ep.host.Poll();
    REQUIRE(ep.host.HasPeer());
    Picture picture;
    picture.video = {42};
    HomeHaptics haptics;
    uint8_t invalid[128]{};
    REQUIRE(net::Send(fd, invalid, 7, 0) == 7);
    CHECK_FALSE(ep.host.ReceiveFrame(picture, haptics));
    REQUIRE(ep.host.HasPeer());
    REQUIRE(net::Send(fd, invalid + 7, sizeof(invalid) - 7, 0) == sizeof(invalid) - 7);
    CHECK_FALSE(ep.host.ReceiveFrame(picture, haptics));
    CHECK_FALSE(ep.host.HasPeer());
    CHECK(picture.video == qb::Bytes{42});
    net::Close(fd);
}
} // namespace

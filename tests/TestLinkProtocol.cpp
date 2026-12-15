// SPDX-License-Identifier: MPL-2.0

#include "LinkProtocol.h"
#include "LinkTracking.h"
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <json.hpp>

using namespace oxrsys::link;

TEST_CASE("USB Link selects the original Quest profile independently of the app render preset", "[link]")
{
    CHECK(IsOriginalQuest("Oculus Quest"));
    for (auto product : {"Oculus Quest 2", "Meta Quest Pro", "Meta Quest 3", "Meta Quest 3S", ""})
        CHECK_FALSE(IsOriginalQuest(product));
    for (auto eyeHeight : {1584u, 1600u})
    {
        const auto size = LinkEncodeSize(1440, eyeHeight, 1, true);
        CHECK(size.width == 1600);
        CHECK(size.height == 896);
        const auto smaller = LinkEncodeSize(1440, eyeHeight, .4f, true);
        CHECK(smaller.width < size.width);
        CHECK(smaller.height < size.height);
        CHECK(smaller.height % 32 == 0);
    }
    const auto modern = LinkEncodeSize(1440, 1584, 1);
    CHECK(modern.width == 1920);
    CHECK(modern.height == 1056);
}

TEST_CASE("USB Link echoes only the matching clock ping ID in its pong", "[link][clock]")
{
    const auto clock = [](uint8_t type, uint16_t sequence, uint32_t id) {
        qb::Bytes body(40);
        body[0] = type;
        body[1] = qb::control::kClockFlags;
        qb::wr16(body.data() + 2, 2);
        qb::wr32(body.data() + 4, id);
        return qb::encode_message(qb::kFlagsNormal, qb::topic::kControl, sequence, body);
    };
    auto request = clock(qb::control::kClockPing, 17, 0x12345678);
    auto reply = clock(qb::control::kClockPong, 93, 0xabcdef01);
    qb::wr64(request.data() + 32, 0x123456789abcdef0);
    qb::wr64(reply.data() + 16, qb::rd64(request.data() + 32));
    qb::wr64(reply.data() + 24, 5'000'000'000);
    qb::wr64(reply.data() + 32, 5'000'001'000);

    bool matches = false;
    SECTION("Matched echo") { matches = true; }
    SECTION("Wrong request type") { request[8] = qb::control::kClockPong; }
    SECTION("Wrong reply type") { reply[8] = qb::control::kClockPing; }
    SECTION("Wrong request topic") { request[1] = qb::topic::kHeadPose; }
    SECTION("Wrong reply topic") { reply[1] = qb::topic::kHeadPose; }
    SECTION("Wrong request flags") { request[9] = 0; }
    SECTION("Wrong reply flags") { reply[9] = 0; }
    SECTION("Different echoed timestamp") { reply[23] ^= 1; }
    SECTION("Truncated request") { request.pop_back(); }
    SECTION("Truncated reply") { reply.pop_back(); }

    auto expected = reply;
    if (matches)
        qb::wr32(expected.data() + 12, 0x12345678);
    MatchClockReply(request, reply);
    CHECK(reply == expected);
}

TEST_CASE("USB Link only rewrites the slice count of CONFIG v3", "[link]")
{
    const auto recorded = qb::json::parse_file(OXRSYS_LINK_FIXTURES "/handshake/control.json");
    int changed = 0;
    for (const auto& entry : recorded.items())
    {
        if (entry["dir"].as_string() != "pc_to_quest")
            continue;
        auto raw = entry["raw"].as_hex();
        auto expected = raw;
        if (raw[8] == qb::control::kConfig && raw[32] == 3)
        {
            REQUIRE(raw[40] == 5);
            expected[40] = 1;
            ++changed;
        }
        REQUIRE(ConfigureSingleSlice(raw));
        CHECK(raw == expected);
    }
    CHECK(changed == 1);
    qb::Bytes truncated(9);
    truncated[1] = qb::topic::kControl;
    truncated[8] = qb::control::kConfig;
    CHECK_FALSE(ConfigureSingleSlice(truncated));
}

TEST_CASE("USB Link separates Annex B parameter sets and rejects truncated or oversized pictures", "[link]")
{
    for (auto codec : {qb::codec::kHevc, qb::codec::kH264})
    {
        const bool hevc = codec == qb::codec::kHevc;
        Picture picture;
        const qb::Bytes idr{0, 0, 0, 1, uint8_t(hevc ? 38 : 0x65), 1};
        picture.Append(idr, codec, 32);
        CHECK_FALSE(picture.Complete(codec));
        if (hevc)
            picture.Append(qb::Bytes{0, 0, 0, 1, 64, 1}, codec, 32);
        picture.Append(qb::Bytes{0, 0, 0, 1, uint8_t(hevc ? 66 : 0x67), 1}, codec, 32);
        picture.Append(qb::Bytes{0, 0, 0, 1, uint8_t(hevc ? 68 : 0x68), 1}, codec, 32);
        CHECK(picture.Complete(codec));
        CHECK(picture.parameters.size() == (hevc ? 18 : 12));
        CHECK(picture.video == idr);
        CHECK(picture.options.intra);
        Picture predicted;
        qb::Bytes slice{0, 0, 0, 1, uint8_t(hevc ? 2 : 1), 1};
        predicted.Append(slice, codec, 6);
        CHECK(predicted.Complete(codec));
        CHECK_FALSE(predicted.options.intra);
        predicted.Append(slice, codec, 6);
        CHECK_FALSE(predicted.Complete(codec));
        CHECK(predicted.tooLarge);
        CHECK(predicted.video.size() == 6);
        Picture oversizedP;
        oversizedP.Append(slice, codec, 5);
        CHECK(oversizedP.tooLarge);
        CHECK_FALSE(oversizedP.options.intra);
        Picture oversizedIdr;
        oversizedIdr.Append(idr, codec, 5);
        CHECK(oversizedIdr.tooLarge);
        CHECK(oversizedIdr.options.intra);
        picture.Append(qb::Bytes{0, 0, 0, 1}, codec, 32);
        CHECK_FALSE(picture.Complete(codec));
    }
}

TEST_CASE("USB Link encodes the submitted per-eye projections and eye-level pose", "[link]")
{
    const auto size = LinkEncodeSize(1512, 1680, 1);
    CHECK(size.width <= 1920);
    CHECK(size.height <= 1088);
    CHECK(size.width % 32 == 0);
    CHECK(size.height % 16 == 0);
    Picture picture;
    float orientation[] = {0, 0, 0, 1};
    float position[] = {0, LinkEyeHeightM, -1};
    float left[] = {-0.9f, 0.7f, 0.8f, -0.75f};
    float right[] = {-0.65f, 0.95f, 0.8f, -0.75f};
    picture.SetRenderPose(orientation, position, left, right);
    REQUIRE(picture.options.render_pose);
    CHECK(picture.options.render_pose->position[1] == 0);
    CHECK(picture.options.render_pose->position[2] == -1);
    REQUIRE(picture.options.fov);
    CHECK(picture.options.rectify_mesh_id == 1001);
    CHECK_THAT((*picture.options.fov)[0].left, Catch::Matchers::WithinAbs(std::tan(0.9f), 1e-5));
    CHECK_THAT((*picture.options.fov)[1].left, Catch::Matchers::WithinAbs(std::tan(0.65f), 1e-5));
}

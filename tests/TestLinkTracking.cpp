// SPDX-License-Identifier: MPL-2.0

#include "LinkProtocol.h"
#include "LinkTracking.h"

#include <HandOrientationPacking.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <json.hpp>
#include <session.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <limits>
#include <utility>
#include <vector>

namespace
{
using namespace oxr::protocol;
using oxrsys::link::AdaptLegacyPose;
using oxrsys::link::BuildTrackingPacket;
using oxrsys::link::LinkEyeHeightM;
using Catch::Matchers::WithinAbs;

// Synthetic topic 3 segment. The optional composite list has two 7:2
// controller entries, each with a separate status and pose.
qb::Bytes LegacyPose(bool controllers = false, uint64_t sample = 998'000'000)
{
    qb::Bytes body(controllers ? 608 : 264);
    auto word = [&](size_t i, uint64_t value) { qb::wr64(body.data() + i * 8, value); };
    auto pose = [&](size_t pointer, size_t status, float x) {
        word(pointer, (uint64_t{11} << 32) | ((status - pointer) << 2));
        word(pointer + 1, (uint64_t{1} << 32) | ((status - pointer - 2) << 2));
        word(status, 15);
        auto* data = body.data() + (status + 1) * 8;
        qb::wr32(data + 60, std::bit_cast<uint32_t>(1.0f));
        qb::wr32(data + 64, std::bit_cast<uint32_t>(x));
        qb::wr32(data + 68, std::bit_cast<uint32_t>(0.125f));
        qb::wr64(data + 80, sample);
    };
    word(0, (uint64_t{3} << 48) | (uint64_t{17} << 32));
    word(2, 1'012'000'000); // Root word 1 is the predicted vsync.
    word(17, 1'000'000'000); // Root word 16 is the send time.
    pose(19, controllers ? 64 : 21, 0.25f);
    if (controllers)
    {
        word(18, (uint64_t{18} << 35) | (uint64_t{7} << 32) | 9); // Tag at word 21.
        word(21, (uint64_t{2} << 48) | (uint64_t{7} << 32) | 8);
        for (auto index : {22, 31})
        {
            const bool left = index == 22;
            auto* entry = body.data() + index * 8;
            entry[0] = left ? 0 : 1;
            entry[1] = 70;
            entry[2] = 1;
            qb::wr32(entry + 4, left ? qb::raw_button::kX : qb::raw_button::kB);
            qb::wr32(entry + 8, qb::raw_touch::kTrigger);
            qb::wr32(entry + 12, std::bit_cast<uint32_t>(left ? 0.25f : 1.f));
            qb::wr32(entry + 16, std::bit_cast<uint32_t>(left ? 1.f : 0.5f));
            qb::wr32(entry + 20, std::bit_cast<uint32_t>(left ? -0.75f : 0.25f));
        }
        pose(29, 40, -0.5f);
        pose(38, 52, 0.5f);
    }
    return qb::encode_message(qb::kFlagsNormal, 3, 42, body);
}

TEST_CASE("Legacy Link poses reach tracking with the original head sample and optics", "[link][tracking]")
{
    using namespace qb::capnp;
    qb::Session session({.send_setup = false}, [] { return 1'000'000'000; });
    session.start();
    // Supply known lens angles through a synthetic HELLO, independent of headset recordings.
    const Ptr lens(Node::make_struct({std::bit_cast<uint64_t>(std::array{45.f, 30.f}),
                                      std::bit_cast<uint64_t>(std::array{60.f, 45.f})}, {}));
    const Ptr display(Node::make_struct(std::vector<uint64_t>(6), {nullptr, nullptr, nullptr, lens, lens}));
    const Ptr descriptor(Node::make_struct({}, {display}));
    const Ptr hello(Node::make_struct({3}, {nullptr, nullptr, nullptr, descriptor}));
    uint16_t seq = 0;
    for (auto type : {qb::control::kHello, qb::control::kAck, qb::control::kConfirmAck, qb::control::kReady})
    {
        auto data = encode(type == qb::control::kHello ? hello : Ptr(Node::make_struct({3}, {})));
        qb::Bytes body{type, 0x0c, uint8_t((data.size() + 15) / 16), 0, 1, 0, 0, 0};
        body.insert(body.end(), data.begin(), data.end());
        session.on_message(qb::encode_message(qb::kFlagsNormal, qb::topic::kControl, seq++, body));
    }
    REQUIRE(session.state() == qb::State::Streaming);
    bool controllers = false;
    SECTION("Head only") { controllers = false; }
    SECTION("Two controllers") { controllers = true; }
    auto message = LegacyPose(controllers);
    REQUIRE(AdaptLegacyPose(message));
    CHECK(message[1] == qb::topic::kHeadPose);
    CHECK(qb::rd16(message.data() + 4) == 42);
    CHECK(4u + 4u * qb::rd16(message.data() + 2) == message.size());
    session.on_message(message);
    REQUIRE(session.head_pose());
    CHECK(session.head_pose()->vsync_ns == 1'012'000'000);
    CHECK(session.head_pose()->send_time_ns == 1'000'000'000);
    TrackingPacket packet{};
    REQUIRE(BuildTrackingPacket(session, packet, false));
    CHECK(packet.timestampNs == 998'000'000);
    CHECK(packet.headPosition[0] == 0.25f);
    CHECK(packet.headPosition[1] == LinkEyeHeightM + 0.125f);
    CHECK(packet.headOrientation[3] == 1.0f);
    CHECK_THAT(packet.eyeFov[0], WithinAbs(-1.047198, 1e-5));
    CHECK_THAT(packet.eyeFov[1], WithinAbs(0.785398, 1e-5));
    CHECK_THAT(packet.eyeFov[2], WithinAbs(0.785398, 1e-5));
    CHECK_THAT(packet.eyeFov[3], WithinAbs(-0.523599, 1e-5));
    for (int hand = 0; hand < 2; ++hand)
    {
        const auto& controller = session.controller_poses()[hand];
        CHECK(controller.has_pose == controllers);
        if (controllers)
            CHECK(controller.position[0] == (hand ? 0.5f : -0.5f));
    }
    auto stale = LegacyPose(false, 700'000'000);
    REQUIRE(AdaptLegacyPose(stale));
    session.on_message(stale);
    CHECK_FALSE(BuildTrackingPacket(session, packet, false));
}

TEST_CASE("Legacy Link adaptation leaves malformed and modern messages untouched", "[link][tracking]")
{
    auto message = LegacyPose();
    SECTION("Empty message") { message.clear(); }
    SECTION("Zero header") { std::fill_n(message.begin(), qb::kHeaderSize, 0); }
    SECTION("Bad XRSP length") { ++message[2]; }
    SECTION("Modern topic") { message[1] = qb::topic::kHeadPose; }
    SECTION("Already adapted") { REQUIRE(AdaptLegacyPose(message)); }
    SECTION("Zero root") { qb::wr64(message.data() + qb::kHeaderSize, 0); }
    SECTION("Wrong root offset") { message[qb::kHeaderSize] = 4; }
    SECTION("Wrong root layout") { message[qb::kHeaderSize + 4] = 18; }
    SECTION("Missing head pose") { qb::wr64(message.data() + qb::kHeaderSize + 19 * 8, 0); }
    SECTION("Missing head status") { qb::wr64(message.data() + qb::kHeaderSize + 20 * 8, 0); }
    SECTION("Unexpected hand index") { message = LegacyPose(true); message[qb::kHeaderSize + 22 * 8] = 3; }
    SECTION("Duplicate hands") { message = LegacyPose(true); message[qb::kHeaderSize + 31 * 8] = 0; }
    SECTION("Truncated pose")
    {
        message.resize(message.size() - 8);
        qb::wr16(message.data() + 2, uint16_t((message.size() - 4) / 4));
    }
    const auto original = message;
    CHECK_FALSE(AdaptLegacyPose(message));
    CHECK(message == original);
}

TEST_CASE("Quest 1 Touch inputs are paired with the current tracked hand only", "[link][tracking]")
{
    qb::Session session({.attach = true}, [] { return 1'000'000'000; });
    session.start();
    qb::DeviceInput input;
    TrackingPacket packet{};
    const auto receive = [&](qb::Bytes message) {
        REQUIRE(AdaptLegacyPose(message, &input));
        session.on_message(message);
        REQUIRE(BuildTrackingPacket(session, packet, false, &input));
    };
    receive(LegacyPose(true));
    constexpr uint32_t both = TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE | TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    CHECK((packet.trackingFlags & both) == both);
    CHECK(packet.leftControllerPos[0] == -0.5f);
    CHECK(packet.rightControllerPos[0] == 0.5f);
    CHECK(packet.buttonState == (BUTTON_X | BUTTON_B));
    CHECK(packet.touchState == (BUTTON_LEFT_TRIGGER | BUTTON_RIGHT_TRIGGER));
    CHECK(packet.leftTrigger == 0.75f);
    CHECK(packet.rightTrigger == 0.f);
    CHECK(packet.leftGrip == 0.f);
    CHECK(packet.rightGrip == 0.5f);
    CHECK(packet.leftThumbstick[0] == -0.75f);
    CHECK(packet.rightThumbstick[0] == 0.25f);

    auto lost = LegacyPose(true);
    qb::wr64(lost.data() + qb::kHeaderSize + 40 * 8, 0); // Left lost tracking.
    receive(lost);
    CHECK((packet.trackingFlags & both) == TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE);
    CHECK(packet.buttonState == BUTTON_B);
    CHECK(packet.leftTrigger == 0.f);
    receive(LegacyPose());
    CHECK((packet.trackingFlags & both) == 0);
    CHECK(packet.buttonState == 0);
    CHECK(packet.touchState == 0);
    CHECK(input.controller_mask == 0);
}

qb::Bytes ControllerSample(const char* label)
{
    static const auto samples = qb::json::parse_file(OXRSYS_LINK_FIXTURES "/sensors/controllers.json");
    for (const auto& entry : samples.items())
    {
        if (entry["label"].as_string() == label)
        {
            const auto body = entry["capnp"].as_hex();
            return qb::encode_message(qb::kFlagsNormal, static_cast<uint8_t>(entry["topic"].as_u64()),
                                      0, std::span(body).subspan(8));
        }
    }
    FAIL("Missing Link controller sample " << label);
    return {};
}

TEST_CASE("Link tracking maps Quest poses, optics and active Touch controllers", "[link][tracking]")
{
    qb::Session session({.send_setup = false}, [] { return 1'000'000'000; });
    session.start();
    TrackingPacket packet = {};
    CHECK_FALSE(BuildTrackingPacket(session, packet, true));

    const auto control = qb::json::parse_file(OXRSYS_LINK_FIXTURES "/handshake/control.json");
    for (const auto& entry : control.items())
    {
        if (entry["dir"].as_string() == "quest_to_pc")
        {
            session.on_message(entry["raw"].as_hex());
        }
    }
    REQUIRE(session.state() == qb::State::Streaming);
    CHECK_FALSE(BuildTrackingPacket(session, packet, true));

    session.on_message(ControllerSample("pose_both_tracked"));
    REQUIRE(BuildTrackingPacket(session, packet, true));
    CHECK(packet.timestampNs == 356340934996000);
    CHECK_THAT(packet.headPosition[1] - LinkEyeHeightM, WithinAbs(0.470037, 1e-5));
    CHECK_THAT(packet.headOrientation[3], WithinAbs(-0.522700, 1e-5));
    CHECK_THAT(packet.ipd, WithinAbs(0.0635, 1e-6));
    CHECK_THAT(packet.eyeFov[0], WithinAbs(-0.942478, 1e-5));
    CHECK_THAT(packet.eyeFov[1], WithinAbs(0.698132, 1e-5));
    CHECK_THAT(packet.eyeFov[2], WithinAbs(0.767945, 1e-5));
    CHECK_THAT(packet.eyeFov[3], WithinAbs(-0.959931, 1e-5));
    CHECK(packet.trackingFlags == (TRACKING_FLAG_HEAD_ANGULAR_VELOCITY_VALID |
                                   TRACKING_FLAG_HEAD_LINEAR_VELOCITY_VALID));

    session.on_message(ControllerSample("a"));
    REQUIRE(BuildTrackingPacket(session, packet, true));
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE) != 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE) != 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID) != 0);
    CHECK_THAT(packet.leftControllerLinearVelocity[2], WithinAbs(-0.02281, 1e-5));
    CHECK_THAT(packet.leftControllerPos[1] - LinkEyeHeightM, WithinAbs(-0.001323, 1e-5));
    CHECK_THAT(packet.rightControllerRot[1], WithinAbs(-0.596684, 1e-5));
    CHECK(packet.buttonState == BUTTON_A);
    CHECK((packet.touchState & BUTTON_A) != 0);
    CHECK(packet.leftTrigger == 0.0f);
    CHECK(packet.rightGrip == 0.0f);

    for (auto [label, expected] : {std::pair{"x", BUTTON_X}, {"menu", BUTTON_MENU},
                                   {"r_stick_click", BUTTON_RIGHT_THUMBSTICK}})
    {
        session.on_message(ControllerSample(label));
        REQUIRE(BuildTrackingPacket(session, packet, true));
        CHECK(packet.buttonState == expected);
    }

    auto input = ControllerSample("r_stick_x_max");
    // DeviceInput entries in this capture start at segment byte 40 and occupy 64 bytes.
    auto* left = input.data() + qb::kHeaderSize + 40;
    qb::wr32(left + 12, std::bit_cast<uint32_t>(0.25f));
    qb::wr32(left + 16, std::bit_cast<uint32_t>(0.0f));
    session.on_message(input);
    REQUIRE(BuildTrackingPacket(session, packet, true));
    CHECK(packet.rightThumbstick[0] > 0.95f);
    CHECK(packet.leftTrigger == 0.75f);
    CHECK(packet.leftGrip == 1.0f);

    REQUIRE(BuildTrackingPacket(session, packet, false));
    CHECK(packet.leftGrip == 0.0f);
    CHECK(packet.rightThumbstick[0] == 0.0f);
    CHECK((packet.trackingFlags & TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE) == 0);

    session.on_message(ControllerSample("hands_mode"));
    REQUIRE(BuildTrackingPacket(session, packet, true));
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE) == 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_HAND_ACTIVE) == 0);
    session.on_message(ControllerSample("a"));
    session.on_message(ControllerSample("pose_controllers_lost"));
    REQUIRE(BuildTrackingPacket(session, packet, true));
    CHECK((packet.trackingFlags & TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE) == 0);
    CHECK(packet.buttonState == 0);
}

TEST_CASE("Link rejects stale or invalid samples and isolates bad velocities", "[link][tracking]")
{
    qb::Session session({.attach = true}, [] { return 1'000'000'000; });
    session.start();
    auto sample = ControllerSample("pose_both_tracked");
    // The head is the last 88-byte pose state in this recording.
    auto* head = sample.data() + sample.size() - 88;
    qb::wr32(head, std::bit_cast<uint32_t>(std::numeric_limits<float>::quiet_NaN()));
    qb::wr64(head - 16, 1); // stale right controller pose
    session.on_message(sample);
    session.on_message(ControllerSample("a"));
    TrackingPacket packet = {};
    REQUIRE(BuildTrackingPacket(session, packet, true));
    CHECK((packet.trackingFlags & TRACKING_FLAG_HEAD_ANGULAR_VELOCITY_VALID) == 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_HEAD_LINEAR_VELOCITY_VALID) != 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE) != 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE) == 0);
    CHECK(packet.buttonState == 0);
    qb::wr64(head + 80, 1);
    session.on_message(sample);
    CHECK_FALSE(BuildTrackingPacket(session, packet, true));
    qb::wr64(head + 80, 356340934996000);
    qb::wr32(head + 48, std::bit_cast<uint32_t>(std::numeric_limits<float>::infinity()));
    session.on_message(sample);
    CHECK_FALSE(BuildTrackingPacket(session, packet, true));
}

TEST_CASE("Link hand joints require a live tracked hand and its headset skeleton", "[link][tracking]")
{
    qb::Session session({.attach = true}, [] { return 1'000'000'000; });
    session.start();
    session.on_message(ControllerSample("pose_controllers_lost"));
    const auto hands = qb::json::parse_file(OXRSYS_LINK_FIXTURES "/hands/messages.json");
    auto frame = hands["topic8"][0].as_hex();
    // Align these two independent captures to the same Quest clock.
    REQUIRE(session.head_pose());
    const double time = session.head_pose()->sample_time_ns / 1e9;
    auto* first = frame.data() + qb::kHeaderSize + 4;
    auto* second = first + 0x290;
    qb::wr64(first + 0x1b4, std::bit_cast<uint64_t>(time));
    qb::wr64(second + 0x1b4, std::bit_cast<uint64_t>(time));
    session.on_message(frame);
    TrackingPacket packet = {};
    REQUIRE(BuildTrackingPacket(session, packet, false));
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_HAND_ACTIVE) == 0);
    for (const auto& chunk : hands["topic9_first_chunks"].items())
    {
        session.on_message(chunk.as_hex());
    }
    REQUIRE(BuildTrackingPacket(session, packet, false));
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_HAND_ACTIVE) != 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_RIGHT_HAND_ACTIVE) != 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_HAND_JOINT_ORIENTATIONS_VALID) != 0);
    CHECK(packet.leftHandJointValidMask == (1u << HAND_JOINT_COUNT) - 1);
    CHECK(packet.rightHandJointValidMask == (1u << HAND_JOINT_COUNT) - 1);
    CHECK_THAT(packet.leftHandJoints[1][1] - LinkEyeHeightM, WithinAbs(-0.349098, 1e-5));
    CHECK_THAT(packet.leftHandJoints[5][0], WithinAbs(0.182576, 1e-5));
    CHECK(packet.leftHandJoints[5][3] > 0.0f);
    const auto joints = qb::hand_joints(0, session.hands()->hands[0], *session.skeleton(0));
    float x, y, z, w;
    UnpackSmallestThreeQuaternion(packet.leftHandJointOrientations[5], x, y, z, w);
    const auto& q = joints[5].rot;
    CHECK(std::fabs(x * q[0] + y * q[1] + z * q[2] + w * q[3]) > 0.999f);

    qb::wr32(first + 8, 0); // tracking lost
    qb::wr64(second + 0x1b4, std::bit_cast<uint64_t>(time - 0.25));
    session.on_message(frame);
    REQUIRE(BuildTrackingPacket(session, packet, false));
    CHECK((packet.trackingFlags & TRACKING_FLAG_LEFT_HAND_ACTIVE) == 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_RIGHT_HAND_ACTIVE) == 0);
    CHECK((packet.trackingFlags & TRACKING_FLAG_HAND_JOINT_ORIENTATIONS_VALID) == 0);
    CHECK(packet.rightHandJointValidMask == 0u);
}
} // namespace

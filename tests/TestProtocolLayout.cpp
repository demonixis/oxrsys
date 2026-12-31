// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include <Foveation.h>
#include <HandOrientationPacking.h>
#include <Protocol.h>

#include <cmath>
#include <cstddef>
#include <limits>

using namespace oxr::protocol;

TEST_CASE("C++ protocol layouts match the documented wire format", "[protocol]")
{
    STATIC_REQUIRE(SERVER_ANNOUNCE_BASE_SIZE == 92);
    STATIC_REQUIRE(CLIENT_CONNECT_BASE_SIZE == 80);
    STATIC_REQUIRE(LATENCY_REPORT_BASE_SIZE == 20);
    STATIC_REQUIRE(sizeof(ServerAnnounce) == 152);
    STATIC_REQUIRE(offsetof(ServerAnnounce, serverFeatures) == SERVER_ANNOUNCE_BASE_SIZE);
    STATIC_REQUIRE(offsetof(ServerAnnounce, spatialPort) == 144);
    STATIC_REQUIRE(offsetof(ServerAnnounce, clientSharpeningPercent) == 148);
    STATIC_REQUIRE(sizeof(ClientConnect) == 96);
    STATIC_REQUIRE(offsetof(ClientConnect, clientCapabilities) == CLIENT_CONNECT_BASE_SIZE);
    STATIC_REQUIRE(offsetof(ClientConnect, supportedCodecs) == 88);
    STATIC_REQUIRE(CLIENT_CODEC_CAPABILITY_H265 == 0x00000001);
    STATIC_REQUIRE(CLIENT_CODEC_CAPABILITY_H264 == 0x00000002);
    STATIC_REQUIRE(CLIENT_CAPABILITY_TEN_BIT_ENCODING == 0x00000400);
    STATIC_REQUIRE(CLIENT_CAPABILITY_FOVEATION_EYE_CENTER == 0x00000800);
    STATIC_REQUIRE(SERVER_FEATURE_FOVEATION_EYE_CENTER == 0x00000400);
    STATIC_REQUIRE(sizeof(VideoPacketHeader) == 24);
    STATIC_REQUIRE(offsetof(VideoPacketHeader, fecGroupLastPacketPayloadSize) == 12);
    STATIC_REQUIRE(offsetof(VideoPacketHeader, reserved) == 14);
    STATIC_REQUIRE(offsetof(VideoPacketHeader, presentationTimeNs) == 16);
    STATIC_REQUIRE(sizeof(TcpRecordHeader) == 12);
    STATIC_REQUIRE(sizeof(TcpVideoNalHeader) == 24);
    STATIC_REQUIRE(sizeof(TcpRenderPose) == 48);
    STATIC_REQUIRE(sizeof(TcpAudioHeader) == 24);
    STATIC_REQUIRE(sizeof(AudioPacketHeader) == 32);
    STATIC_REQUIRE(TCP_RECORD_MAGIC == 0x4f585255);
    STATIC_REQUIRE(STREAMING_MIN_BITRATE_MBPS == 1);
    STATIC_REQUIRE(STREAMING_MAX_BITRATE_MBPS == 200);
    STATIC_REQUIRE(CLIENT_MAX_BITRATE_USE_SERVER_CONFIG == 0);
    STATIC_REQUIRE(SPATIAL_PORT == 9948);
    STATIC_REQUIRE(static_cast<uint8_t>(MessageType::DiscoveryRequest) == 0x04);
    STATIC_REQUIRE(static_cast<uint8_t>(MessageType::StreamIdle) == 0x05);
    STATIC_REQUIRE(static_cast<uint8_t>(MessageType::ConnectResult) == 0x06);
    STATIC_REQUIRE(CLIENT_CAPABILITY_CONTROL_REPLIES == 0x00001000);
    STATIC_REQUIRE(sizeof(StreamIdle) == 2);
    STATIC_REQUIRE(offsetof(StreamIdle, reason) == 1);
    STATIC_REQUIRE(static_cast<uint8_t>(StreamIdleReason::NoFramesSubmitted) == 0);
    STATIC_REQUIRE(sizeof(ConnectResult) == 68);
    STATIC_REQUIRE(offsetof(ConnectResult, result) == 1);
    STATIC_REQUIRE(offsetof(ConnectResult, ownerName) == 4);
    STATIC_REQUIRE(static_cast<uint8_t>(ConnectResultCode::Accepted) == 0);
    STATIC_REQUIRE(static_cast<uint8_t>(ConnectResultCode::Busy) == 1);
    STATIC_REQUIRE(static_cast<uint8_t>(ConnectResultCode::EncoderFailed) == 2);

    STATIC_REQUIRE(sizeof(LatencyReport) == 40);
    STATIC_REQUIRE(sizeof(RequestKeyframe) == 12);
    STATIC_REQUIRE(sizeof(HapticsCommand) == 16);
    STATIC_REQUIRE(sizeof(NackRequest) == 24);
    STATIC_REQUIRE(offsetof(NackRequest, frameIndex) == 4);
    STATIC_REQUIRE(offsetof(NackRequest, packetIndexStart) == 8);
    STATIC_REQUIRE(offsetof(NackRequest, totalPackets) == 10);
    STATIC_REQUIRE(offsetof(NackRequest, reserved2) == 12);
    STATIC_REQUIRE(offsetof(NackRequest, missingBitmask) == 16);
    static_assert(offsetof(NackRequest, missingBitmask) == 16);
    STATIC_REQUIRE(sizeof(StreamConfigUpdate) == 68);
    STATIC_REQUIRE(sizeof(StreamConfigAck) == 16);
    STATIC_REQUIRE(SERVER_FEATURE_STREAM_RECONFIGURE == 0x00000010);
    STATIC_REQUIRE(CLIENT_CAPABILITY_STREAM_RECONFIGURE == 0x00000010);

    // Packed hand joint orientations and validity masks end at 1392 (8-byte aligned, <= 1400 B MTU).
    STATIC_REQUIRE(sizeof(TrackingPacket) == 1392);
    STATIC_REQUIRE(sizeof(TrackingPacket) <= MAX_PACKET_PAYLOAD);
    STATIC_REQUIRE(TRACKING_PACKET_BASE_SIZE == 1008);
    STATIC_REQUIRE(offsetof(TrackingPacket, headLinearVelocity) == 152);
    STATIC_REQUIRE(offsetof(TrackingPacket, headAngularVelocity) == 164);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftHandJoints) == 176);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightHandJoints) == 592);
    // Aim pose appended after the hand-joint payload (must match Swift Protocol.swift layout).
    STATIC_REQUIRE(offsetof(TrackingPacket, leftControllerAimPos) == 1008);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftControllerAimRot) == 1020);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightControllerAimPos) == 1036);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightControllerAimRot) == 1048);
    STATIC_REQUIRE(offsetof(TrackingPacket, stageBoundsWidth) == 1064);
    STATIC_REQUIRE(offsetof(TrackingPacket, stageBoundsHeight) == 1068);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftControllerLinearVelocity) == 1072);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftControllerAngularVelocity) == 1084);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightControllerLinearVelocity) == 1096);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightControllerAngularVelocity) == 1108);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftControllerAimLinearVelocity) == 1120);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftControllerAimAngularVelocity) == 1132);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightControllerAimLinearVelocity) == 1144);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightControllerAimAngularVelocity) == 1156);
    STATIC_REQUIRE(offsetof(TrackingPacket, controllerProfile) == 1168);
    STATIC_REQUIRE(offsetof(TrackingPacket, touchState) == 1172);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftHandJointOrientations) == 1176);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightHandJointOrientations) == 1280);
    STATIC_REQUIRE(offsetof(TrackingPacket, leftHandJointValidMask) == 1384);
    STATIC_REQUIRE(offsetof(TrackingPacket, rightHandJointValidMask) == 1388);
    STATIC_REQUIRE(TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE == 0x0004);
    STATIC_REQUIRE(TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE == 0x0008);
    STATIC_REQUIRE(TRACKING_FLAG_HEAD_LINEAR_VELOCITY_VALID == 0x0010);
    STATIC_REQUIRE(TRACKING_FLAG_HEAD_ANGULAR_VELOCITY_VALID == 0x0020);
    STATIC_REQUIRE(TRACKING_FLAG_STAGE_BOUNDS_VALID == 0x0040);
    STATIC_REQUIRE(TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID == 0x0080);
    STATIC_REQUIRE(TRACKING_FLAG_LEFT_CONTROLLER_ANGULAR_VELOCITY_VALID == 0x0100);
    STATIC_REQUIRE(TRACKING_FLAG_RIGHT_CONTROLLER_LINEAR_VELOCITY_VALID == 0x0200);
    STATIC_REQUIRE(TRACKING_FLAG_RIGHT_CONTROLLER_ANGULAR_VELOCITY_VALID == 0x0400);
    STATIC_REQUIRE(TRACKING_FLAG_LEFT_CONTROLLER_AIM_LINEAR_VELOCITY_VALID == 0x0800);
    STATIC_REQUIRE(TRACKING_FLAG_LEFT_CONTROLLER_AIM_ANGULAR_VELOCITY_VALID == 0x1000);
    STATIC_REQUIRE(TRACKING_FLAG_RIGHT_CONTROLLER_AIM_LINEAR_VELOCITY_VALID == 0x2000);
    STATIC_REQUIRE(TRACKING_FLAG_RIGHT_CONTROLLER_AIM_ANGULAR_VELOCITY_VALID == 0x4000);
    STATIC_REQUIRE(TRACKING_FLAG_HAND_JOINT_ORIENTATIONS_VALID == 0x8000);
}

TEST_CASE("Foveated encoding presets calculate ALVR-style optimized eye sizes", "[protocol][foveation]")
{
    const FoveationLayout light =
        CalculateFoveationLayout(2144, 2144, FoveationPreset::Light);
    CHECK(light.optimizedEyeWidth == 1728);
    CHECK(light.optimizedEyeHeight == 1504);
    CHECK(light.parameters.edgeRatioX == 2.0f);
    CHECK(light.parameters.edgeRatioY == 3.0f);

    const FoveationLayout medium =
        CalculateFoveationLayout(2144, 2144, FoveationPreset::Medium);
    CHECK(medium.optimizedEyeWidth == 1280);
    CHECK(medium.optimizedEyeHeight == 1120);
    CHECK(medium.eyeWidthRatio > 0.98f);
    CHECK(medium.eyeHeightRatio > 0.97f);

    const FoveationLayout high =
        CalculateFoveationLayout(2144, 2144, FoveationPreset::High);
    CHECK(high.optimizedEyeWidth == 992);
    CHECK(high.optimizedEyeHeight == 896);

    const FoveationLayout off =
        CalculateFoveationLayout(2144, 2144, FoveationPreset::Off);
    CHECK(off.optimizedEyeWidth == 2144);
    CHECK(off.optimizedEyeHeight == 2144);
}

TEST_CASE("Eye centre shift puts the full-resolution region on the eye's forward direction", "[protocol][foveation]")
{
    CHECK(EyeCenterShift(1.0f, 1.0f, 0.5f) == 0.0f);
    // Quest 3 left eye: about 49.8 degrees outwards and 37.9 inwards.
    const float shift = EyeCenterShift(std::tan(0.869f), std::tan(0.662f), 0.5f);
    CHECK(shift > 0.35f);
    CHECK(shift < 0.45f);
    CHECK(std::fabs(EyeCenterShift(std::tan(0.662f), std::tan(0.869f), 0.5f) + shift) < 1e-5f);
    CHECK(EyeCenterShift(10.0f, 0.1f, 0.5f) == 1.0f);
    CHECK(EyeCenterShift(0.0f, 0.0f, 0.5f) == 0.0f);
    CHECK(EyeCenterShift(1.0f, 2.0f, 1.0f) == 0.0f);

    float shiftX = 0.0f;
    float shiftY = 0.0f;
    EyeCenterShifts(-0.869f, 0.662f, 0.785f, -0.785f, 0.5f, 0.45f, shiftX, shiftY);
    CHECK(std::fabs(shiftX - shift) < 1e-5f);
    CHECK(std::fabs(shiftY) < 1e-5f);
}

TEST_CASE("Explicit foveation parameters: medium_plus sits between medium and light", "[protocol][foveation]")
{
    // The parameters overload given a preset's own parameters is the preset overload.
    const FoveationLayout medium =
        CalculateFoveationLayout(2160, 2160, FoveationPreset::Medium);
    const FoveationLayout mediumExplicit = CalculateFoveationLayout(
        2160, 2160, FoveationPreset::Medium, ParametersForPreset(FoveationPreset::Medium));
    CHECK(mediumExplicit.optimizedEyeWidth == medium.optimizedEyeWidth);
    CHECK(mediumExplicit.optimizedEyeHeight == medium.optimizedEyeHeight);
    CHECK(medium.optimizedEyeWidth == 1280);
    CHECK(medium.optimizedEyeHeight == 1120);

    const FoveationLayout plus = CalculateFoveationLayout(
        2160, 2160, FoveationPreset::Medium, MediumPlusParameters());
    CHECK(plus.optimizedEyeWidth == 1376);
    CHECK(plus.optimizedEyeHeight == 1216);
    CHECK(plus.parameters.centerSizeX == MediumPlusParameters().centerSizeX);
    CHECK(IsFoveatedEncodingLayoutUsable(plus, 2160, 2160));

    const FoveationLayout light =
        CalculateFoveationLayout(2160, 2160, FoveationPreset::Light);
    CHECK(light.optimizedEyeWidth == 1728);
    CHECK(light.optimizedEyeHeight == 1536);

    // Off ignores explicit parameters.
    const FoveationLayout off = CalculateFoveationLayout(
        2160, 2160, FoveationPreset::Off, MediumPlusParameters());
    CHECK(off.optimizedEyeWidth == 2160);
    CHECK(off.optimizedEyeHeight == 2160);
}

TEST_CASE("Quest foveated layout stays aligned and rejects incoherent targets", "[protocol][foveation]")
{
    const FoveationPreset presets[] = {
        FoveationPreset::Light,
        FoveationPreset::Medium,
        FoveationPreset::High,
    };

    for (FoveationPreset preset : presets)
    {
        const FoveationLayout layout =
            CalculateFoveationLayout(1512, 1680, preset);
        CHECK((layout.optimizedEyeWidth % 32) == 0);
        CHECK((layout.optimizedEyeHeight % 32) == 0);
        CHECK(layout.optimizedEyeWidth < layout.targetEyeWidth);
        CHECK(layout.optimizedEyeHeight < layout.targetEyeHeight);
        CHECK(layout.eyeWidthRatio > 0.0f);
        CHECK(layout.eyeWidthRatio <= 1.0f);
        CHECK(layout.eyeHeightRatio > 0.0f);
        CHECK(layout.eyeHeightRatio <= 1.0f);
        CHECK(IsFoveatedEncodingLayoutUsable(layout, 1512, 1680));
        CHECK_FALSE(IsFoveatedEncodingLayoutUsable(layout, 1520, 1680));
    }

    const FoveationLayout scaledLayout =
        CalculateFoveationLayout(1136, 1264, FoveationPreset::Light);
    CHECK_FALSE(IsFoveatedEncodingLayoutUsable(scaledLayout, 1512, 1680));
}

TEST_CASE("Packed alpha rows recover the eye height from the encoded height", "[protocol][passthrough]")
{
    STATIC_REQUIRE(VIDEO_FLAG_ALPHA_BLEND == 0x40);
    STATIC_REQUIRE(VIDEO_FLAG_PACKED_ALPHA == 0x80);
    CHECK(PackedAlphaRows(1264) == 316);
    CHECK(PackedAlphaRows(1680) == 420);
    CHECK(PackedAlphaRows(63) == 16);
    for (uint32_t eyeHeight = 1; eyeHeight <= 4096; ++eyeHeight)
    {
        INFO("eye height " << eyeHeight);
        CHECK(PackedAlphaEyeHeight(eyeHeight + PackedAlphaRows(eyeHeight)) == eyeHeight);
    }
}

TEST_CASE("Smallest-three quaternion packing round-trips accurately and canonicalizes -q", "[protocol][hand]")
{
    auto angularErrorDegrees = [](float ax, float ay, float az, float aw,
                                  float bx, float by, float bz, float bw) -> float {
        const float na = std::sqrt(ax * ax + ay * ay + az * az + aw * aw);
        const float nb = std::sqrt(bx * bx + by * by + bz * bz + bw * bw);
        const float dot = std::min(1.0f, std::fabs((ax * bx + ay * by + az * bz + aw * bw) / (na * nb)));
        return 2.0f * std::acos(dot) * (180.0f / 3.14159265358979323846f);
    };

    // Golden wire values synchronized with ProtocolLayoutTests.swift.
    constexpr float kInvSqrt2 = 0.70710678118654752440f;
    CHECK(PackSmallestThreeQuaternion(0.0f, 0.0f, 0.0f, 1.0f) == 0x00000000u);
    CHECK(PackSmallestThreeQuaternion(kInvSqrt2, 0.0f, 0.0f, kInvSqrt2) == 0xC00001FFu);
    CHECK(PackSmallestThreeQuaternion(0.0f, 1.0f, 0.0f, 0.0f) == 0x80000000u);
    CHECK(PackSmallestThreeQuaternion(1.0f, -2.0f, 3.0f, 4.0f) == 0x084BE18Cu);

    struct QuatCase
    {
        float x, y, z, w;
        float maxDeg;
    };
    const QuatCase cases[] = {
        {0.0f, 0.0f, 0.0f, 1.0f, 0.001f},
        {1.0f, 0.0f, 0.0f, 0.0f, 0.001f},
        {0.0f, 1.0f, 0.0f, 0.0f, 0.001f},
        {0.0f, 0.0f, 1.0f, 0.0f, 0.001f},
        {kInvSqrt2, 0.0f, 0.0f, kInvSqrt2, 0.001f},
        {0.0f, -kInvSqrt2, 0.0f, kInvSqrt2, 0.001f},
        {0.0f, 0.0f, kInvSqrt2, -kInvSqrt2, 0.001f},
        {1.0f, -2.0f, 3.0f, 4.0f, 0.15f},
        {-4.0f, 1.0f, -2.0f, 3.0f, 0.15f},
        {2.0f, -5.0f, 1.0f, -2.0f, 0.15f},
        {1.0f, 2.0f, -6.0f, 3.0f, 0.15f},
        {0.25f, 0.45f, -0.35f, 0.78f, 0.15f},
    };

    for (const QuatCase& c : cases)
    {
        const uint32_t packedPos = PackSmallestThreeQuaternion(c.x, c.y, c.z, c.w);
        const uint32_t packedNeg = PackSmallestThreeQuaternion(-c.x, -c.y, -c.z, -c.w);
        CHECK(packedPos == packedNeg);

        float ux = 0.0f, uy = 0.0f, uz = 0.0f, uw = 0.0f;
        UnpackSmallestThreeQuaternion(packedPos, ux, uy, uz, uw);
        const float norm = std::sqrt(ux * ux + uy * uy + uz * uz + uw * uw);
        CHECK(std::fabs(norm - 1.0f) < 1e-5f);
        CHECK(angularErrorDegrees(c.x, c.y, c.z, c.w, ux, uy, uz, uw) < c.maxDeg);
    }

    // Degenerate and non-finite inputs pack cleanly to identity.
    const float nan = std::numeric_limits<float>::quiet_NaN();
    const float inf = std::numeric_limits<float>::infinity();
    CHECK(PackSmallestThreeQuaternion(0.0f, 0.0f, 0.0f, 0.0f) == 0u);
    CHECK(PackSmallestThreeQuaternion(nan, 0.0f, 0.0f, 1.0f) == 0u);
    CHECK(PackSmallestThreeQuaternion(inf, 0.0f, 0.0f, 1.0f) == 0u);
    float ix = 1.0f, iy = 1.0f, iz = 1.0f, iw = 0.0f;
    UnpackSmallestThreeQuaternion(0u, ix, iy, iz, iw);
    CHECK(ix == 0.0f);
    CHECK(iy == 0.0f);
    CHECK(iz == 0.0f);
    CHECK(iw == 1.0f);
}

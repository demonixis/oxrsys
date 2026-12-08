// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "InputManager.h"
#include "TrackingReceiver.h"
#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cmath>
#include <glm/gtc/quaternion.hpp>
#include <limits>
#include <thread>
#include <vector>

using Catch::Matchers::WithinAbs;

namespace
{

void SetLeftHandJoint(oxr::protocol::TrackingPacket& packet, uint32_t joint,
                      float x, float y, float z, float radius = 0.01f)
{
    packet.leftHandJoints[joint][0] = x;
    packet.leftHandJoints[joint][1] = y;
    packet.leftHandJoints[joint][2] = z;
    packet.leftHandJoints[joint][3] = radius;
}

void PopulateLeftPinchingHand(oxr::protocol::TrackingPacket& packet,
                              float palmX, float palmY, float palmZ)
{
    SetLeftHandJoint(packet, XR_HAND_JOINT_PALM_EXT, palmX, palmY, palmZ, 0.025f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_WRIST_EXT, palmX, palmY - 0.08f, palmZ + 0.02f, 0.020f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_INDEX_METACARPAL_EXT,
                     palmX - 0.03f, palmY + 0.01f, palmZ - 0.02f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_LITTLE_METACARPAL_EXT,
                     palmX + 0.03f, palmY + 0.01f, palmZ - 0.02f);

    SetLeftHandJoint(packet, XR_HAND_JOINT_THUMB_TIP_EXT,
                     palmX - 0.008f, palmY + 0.01f, palmZ - 0.04f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_INDEX_TIP_EXT,
                     palmX + 0.007f, palmY + 0.01f, palmZ - 0.04f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_MIDDLE_TIP_EXT,
                     palmX, palmY + 0.01f, palmZ - 0.034f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_RING_TIP_EXT,
                     palmX + 0.010f, palmY + 0.01f, palmZ - 0.034f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_LITTLE_TIP_EXT,
                     palmX + 0.020f, palmY + 0.01f, palmZ - 0.034f);
    SetLeftHandJoint(packet, XR_HAND_JOINT_INDEX_PROXIMAL_EXT,
                     palmX - 0.015f, palmY + 0.01f, palmZ - 0.025f);
}

} // namespace

TEST_CASE("InputManager — initial state", "[input]")
{
    InputManager im;

    SECTION("Head starts at default position")
    {
        XrPosef pose = im.GetHeadPose();
        CHECK_THAT(pose.position.x, WithinAbs(0.0, 0.001));
        CHECK_THAT(pose.position.y, WithinAbs(1.6, 0.001));
        CHECK_THAT(pose.position.z, WithinAbs(0.0, 0.001));
        // Identity orientation (no rotation)
        CHECK_THAT(pose.orientation.w, WithinAbs(1.0, 0.001));
    }

    SECTION("Controllers at default positions")
    {
        XrPosef left = im.GetControllerPose(InputManager::Hand::Left);
        CHECK_THAT(left.position.x, WithinAbs(-0.2, 0.001));
        CHECK_THAT(left.position.y, WithinAbs(1.3, 0.001));
        CHECK_THAT(left.position.z, WithinAbs(-0.4, 0.001));

        XrPosef right = im.GetControllerPose(InputManager::Hand::Right);
        CHECK_THAT(right.position.x, WithinAbs(0.2, 0.001));
        CHECK_THAT(right.position.y, WithinAbs(1.3, 0.001));
        CHECK_THAT(right.position.z, WithinAbs(-0.4, 0.001));
    }

    SECTION("Mode defaults to Controller")
    {
        CHECK(im.GetInputMode() == InputManager::InputMode::Controller);
    }

    SECTION("Buttons default to released")
    {
        CHECK(im.GetGrabValue(InputManager::Hand::Left) == 0.0f);
        CHECK(im.GetGrabValue(InputManager::Hand::Right) == 0.0f);
        CHECK(im.GetMenuClick() == false);
    }

    SECTION("Not streaming by default")
    {
        CHECK(im.IsStreaming() == false);
    }
}

TEST_CASE("InputManager — no profile before a client connects", "[input]")
{
    // Apps that bind the first profile they see would keep a khr/simple_controller reported here, after the client
    // connects with its own controller profile.
    InputManager im;
    for (InputManager::Hand hand : {InputManager::Hand::Left, InputManager::Hand::Right})
    {
        CHECK_FALSE(im.IsInputDeviceActive(hand));
        CHECK(im.GetCurrentInteractionProfile(hand).empty());
        CHECK(im.GetActiveInteractionProfiles(hand).empty());
    }
}

TEST_CASE("InputManager — hand joint generation", "[input]")
{
    InputManager im;

    XrHandJointLocationEXT joints[XR_HAND_JOINT_COUNT_EXT] = {};
    im.GetHandJointLocations(InputManager::Hand::Left, joints, XR_HAND_JOINT_COUNT_EXT);

    SECTION("All 26 joints have valid flags")
    {
        for (uint32_t i = 0; i < XR_HAND_JOINT_COUNT_EXT; i++)
        {
            CHECK((joints[i].locationFlags & XR_SPACE_LOCATION_POSITION_VALID_BIT) != 0);
            CHECK((joints[i].locationFlags & XR_SPACE_LOCATION_ORIENTATION_VALID_BIT) != 0);
        }
    }

    SECTION("All joints have positive radius")
    {
        for (uint32_t i = 0; i < XR_HAND_JOINT_COUNT_EXT; i++)
        {
            CHECK(joints[i].radius > 0.0f);
        }
    }

    SECTION("Palm is at controller position")
    {
        XrPosef ctrl = im.GetControllerPose(InputManager::Hand::Left);
        CHECK_THAT(joints[0].pose.position.x, WithinAbs(ctrl.position.x, 0.001));
        CHECK_THAT(joints[0].pose.position.y, WithinAbs(ctrl.position.y, 0.001));
        CHECK_THAT(joints[0].pose.position.z, WithinAbs(ctrl.position.z, 0.001));
    }
}

TEST_CASE("InputManager exposes only explicitly valid finite head velocities", "[input][velocity]")
{
    InputManager im;
    CHECK(im.GetHeadVelocity().velocityFlags == 0);
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    CHECK(im.GetHeadVelocity().velocityFlags == 0);

    oxr::protocol::TrackingPacket packet = {};
    packet.headOrientation[3] = 1.0f;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_HEAD_LINEAR_VELOCITY_VALID |
                           oxr::protocol::TRACKING_FLAG_HEAD_ANGULAR_VELOCITY_VALID;
    XrSpaceVelocityFlags expectedFlags = XR_SPACE_VELOCITY_LINEAR_VALID_BIT | XR_SPACE_VELOCITY_ANGULAR_VALID_BIT;

    SECTION("Explicitly measured stationary motion is valid")
    {
        packet.headLinearVelocity[0] = 0.0f;
        packet.headAngularVelocity[1] = 0.0f;
    }
    SECTION("Measured nonzero motion is preserved")
    {
        packet.headLinearVelocity[0] = 1.25f;
        packet.headAngularVelocity[1] = -2.5f;
    }
    SECTION("Legacy nonzero values without validity flags remain unavailable")
    {
        packet.trackingFlags = 0;
        packet.headLinearVelocity[0] = 2.0f;
        packet.headAngularVelocity[1] = 3.0f;
        expectedFlags = 0;
    }
    SECTION("Non-finite linear motion leaves valid angular motion intact")
    {
        packet.headLinearVelocity[0] = std::numeric_limits<float>::quiet_NaN();
        packet.headAngularVelocity[1] = 3.0f;
        expectedFlags = XR_SPACE_VELOCITY_ANGULAR_VALID_BIT;
    }
    SECTION("Non-finite angular motion leaves valid linear motion intact")
    {
        packet.headLinearVelocity[0] = 2.0f;
        packet.headAngularVelocity[1] = std::numeric_limits<float>::infinity();
        expectedFlags = XR_SPACE_VELOCITY_LINEAR_VALID_BIT;
    }

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    const XrSpaceVelocity velocity = im.GetHeadVelocity();
    CHECK(velocity.velocityFlags == expectedFlags);
    if ((expectedFlags & XR_SPACE_VELOCITY_LINEAR_VALID_BIT) != 0)
    {
        CHECK(velocity.linearVelocity.x == packet.headLinearVelocity[0]);
    }
    if ((expectedFlags & XR_SPACE_VELOCITY_ANGULAR_VALID_BIT) != 0)
    {
        CHECK(velocity.angularVelocity.y == packet.headAngularVelocity[1]);
    }
}

TEST_CASE("InputManager keeps grip and aim velocity sources distinct", "[input][velocity]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    oxr::protocol::TrackingPacket packet = {};
    packet.headOrientation[3] = 1.0f;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.leftControllerAimRot[3] = 1.0f;
    packet.rightControllerAimRot[3] = 1.0f;
    packet.leftControllerAimPos[0] = -0.25f;
    packet.rightControllerAimPos[0] = 0.25f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
        oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ANGULAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_ANGULAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_AIM_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_AIM_ANGULAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_AIM_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_AIM_ANGULAR_VELOCITY_VALID;
    packet.leftControllerLinearVelocity[0] = 1.0f;
    packet.leftControllerAngularVelocity[1] = 2.0f;
    packet.rightControllerLinearVelocity[0] = 3.0f;
    packet.rightControllerAngularVelocity[1] = 4.0f;
    packet.leftControllerAimLinearVelocity[0] = 5.0f;
    packet.leftControllerAimAngularVelocity[1] = 6.0f;
    packet.rightControllerAimLinearVelocity[0] = 7.0f;
    packet.rightControllerAimAngularVelocity[1] = 8.0f;

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);
    const std::string profile = "/interaction_profiles/oculus/touch_controller";
    const XrSpaceVelocity leftGrip = im.GetPoseVelocityForProfile(InputManager::Hand::Left, "grip/pose", profile);
    const XrSpaceVelocity rightGrip = im.GetPoseVelocityForProfile(InputManager::Hand::Right, "grip/pose", profile);
    const XrSpaceVelocity leftAim = im.GetPoseVelocityForProfile(InputManager::Hand::Left, "aim/pose", profile);
    const XrSpaceVelocity rightAim = im.GetPoseVelocityForProfile(InputManager::Hand::Right, "aim/pose", profile);
    const XrSpaceVelocityFlags validFlags = XR_SPACE_VELOCITY_LINEAR_VALID_BIT | XR_SPACE_VELOCITY_ANGULAR_VALID_BIT;
    CHECK(leftGrip.velocityFlags == validFlags);
    CHECK(rightGrip.velocityFlags == validFlags);
    CHECK(leftAim.velocityFlags == validFlags);
    CHECK(rightAim.velocityFlags == validFlags);
    CHECK(leftGrip.linearVelocity.x == 1.0f);
    CHECK(leftGrip.angularVelocity.y == 2.0f);
    CHECK(rightGrip.linearVelocity.x == 3.0f);
    CHECK(rightGrip.angularVelocity.y == 4.0f);
    CHECK(leftAim.linearVelocity.x == 5.0f);
    CHECK(leftAim.angularVelocity.y == 6.0f);
    CHECK(rightAim.linearVelocity.x == 7.0f);
    CHECK(rightAim.angularVelocity.y == 8.0f);
}

TEST_CASE("InputManager does not attach controller motion to another pose source", "[input][velocity]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    oxr::protocol::TrackingPacket packet = {};
    packet.headOrientation[3] = 1.0f;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ANGULAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_LINEAR_VELOCITY_VALID;
    packet.leftControllerLinearVelocity[0] = 2.0f;
    packet.rightControllerLinearVelocity[0] = 3.0f;
    std::string profile = "/interaction_profiles/oculus/touch_controller";
    bool expectedAvailable = false;

    SECTION("Inactive controller data is unavailable")
    {
        packet.trackingFlags &= ~oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE;
    }
    SECTION("Automation poses have no measured velocity")
    {
        XrPosef pose = {};
        pose.orientation.w = 1.0f;
        im.SetAutomationPose(InputManager::Hand::Left, "grip/pose", pose);
    }
    SECTION("Hand interaction never borrows controller velocity")
    {
        profile = "/interaction_profiles/ext/hand_interaction_ext";
    }
    SECTION("Unqualified hand poses never borrow controller velocity")
    {
        packet.trackingFlags |= oxr::protocol::TRACKING_FLAG_LEFT_HAND_ACTIVE;
        profile.clear();
    }
    SECTION("Measured zero angular velocity remains valid")
    {
        expectedAvailable = true;
    }

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);
    const XrSpaceVelocity velocity = im.GetPoseVelocityForProfile(InputManager::Hand::Left, "grip/pose", profile);
    CHECK(velocity.velocityFlags == (expectedAvailable
        ? XR_SPACE_VELOCITY_LINEAR_VALID_BIT | XR_SPACE_VELOCITY_ANGULAR_VALID_BIT : 0));
    CHECK(im.GetPoseVelocityForProfile(InputManager::Hand::Right, "grip/pose", profile).velocityFlags == 0);
    CHECK(im.GetPoseVelocityForProfile(InputManager::Hand::Left, "pinch_ext/pose", profile).velocityFlags == 0);
}

TEST_CASE("InputManager aim velocity follows the legacy grip-pose fallback", "[input][velocity]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    oxr::protocol::TrackingPacket packet = {};
    packet.headOrientation[3] = 1.0f;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_AIM_LINEAR_VELOCITY_VALID;
    packet.leftControllerLinearVelocity[0] = 1.0f;
    packet.leftControllerAimLinearVelocity[0] = 2.0f;
    for (float orientationW : {0.0f, 1.0f})
    {
        packet.leftControllerAimRot[3] = orientationW;
        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
        im.Update(0.0f);
        const XrSpaceVelocity velocity = im.GetPoseVelocityForProfile(
            InputManager::Hand::Left, "aim/pose", "/interaction_profiles/oculus/touch_controller");
        CHECK(velocity.velocityFlags == XR_SPACE_VELOCITY_LINEAR_VALID_BIT);
        CHECK(velocity.linearVelocity.x == 1.0f);
    }
}

TEST_CASE("InputManager accepts only valid measured stage bounds", "[input][bounds]")
{
    InputManager im;
    XrExtent2Df bounds = {9.0f, 9.0f};
    CHECK_FALSE(im.GetStageBounds(bounds));
    CHECK(bounds.width == 0.0f);
    CHECK(bounds.height == 0.0f);
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    oxr::protocol::TrackingPacket packet = {};
    packet.headOrientation[3] = 1.0f;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_STAGE_BOUNDS_VALID;
    packet.stageBoundsWidth = 2.25f;
    packet.stageBoundsHeight = 3.5f;
    bool expectedAvailable = true;

    SECTION("Measured rectangular bounds are preserved")
    {
        packet.stageBoundsWidth = 2.25f;
    }
    SECTION("A missing validity flag clears retained bounds")
    {
        packet.trackingFlags = 0;
        expectedAvailable = false;
    }
    SECTION("Zero dimensions are invalid")
    {
        packet.stageBoundsHeight = 0.0f;
        expectedAvailable = false;
    }
    SECTION("Negative dimensions are invalid")
    {
        packet.stageBoundsWidth = -2.0f;
        expectedAvailable = false;
    }
    SECTION("Non-finite dimensions are invalid")
    {
        packet.stageBoundsWidth = std::numeric_limits<float>::infinity();
        expectedAvailable = false;
    }

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    CHECK(im.GetStageBounds(bounds) == expectedAvailable);
    CHECK(bounds.width == (expectedAvailable ? packet.stageBoundsWidth : 0.0f));
    CHECK(bounds.height == (expectedAvailable ? packet.stageBoundsHeight : 0.0f));
}

TEST_CASE("InputManager expires measured velocities and stage bounds", "[input][velocity][bounds]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    oxr::protocol::TrackingPacket packet = {};
    packet.headOrientation[3] = 1.0f;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_HEAD_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
        oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID |
        oxr::protocol::TRACKING_FLAG_STAGE_BOUNDS_VALID;
    packet.headLinearVelocity[0] = 1.0f;
    packet.leftControllerLinearVelocity[0] = 2.0f;
    packet.stageBoundsWidth = 2.0f;
    packet.stageBoundsHeight = 3.0f;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);
    XrExtent2Df bounds = {};
    REQUIRE(im.GetHeadVelocity().velocityFlags == XR_SPACE_VELOCITY_LINEAR_VALID_BIT);
    REQUIRE(im.GetStageBounds(bounds));

    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    CHECK(im.GetHeadVelocity().velocityFlags == 0);
    CHECK(im.GetPoseVelocityForProfile(InputManager::Hand::Left, "grip/pose", "").velocityFlags == 0);
    CHECK_FALSE(im.GetStageBounds(bounds));
    CHECK(bounds.width == 0.0f);
    CHECK(bounds.height == 0.0f);
}

TEST_CASE("InputManager — eye views", "[input]")
{
    InputManager im;

    XrView views[2] = {};
    im.GetEyeViews(views, 2);

    SECTION("Two views with valid types")
    {
        CHECK(views[0].type == XR_TYPE_VIEW);
        CHECK(views[1].type == XR_TYPE_VIEW);
    }

    SECTION("Left eye is to the left of right eye")
    {
        CHECK(views[0].pose.position.x < views[1].pose.position.x);
    }

    SECTION("FOV is set")
    {
        CHECK(views[0].fov.angleLeft < 0.0f);
        CHECK(views[0].fov.angleRight > 0.0f);
        CHECK(views[0].fov.angleUp > 0.0f);
        CHECK(views[0].fov.angleDown < 0.0f);
    }
}

TEST_CASE("InputManager — streaming eye data", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);

    oxr::protocol::TrackingPacket packet = {};
    packet.ipd = 0.070f;
    packet.eyeFov[0] = -1.10f;
    packet.eyeFov[1] = 0.90f;
    packet.eyeFov[2] = 1.00f;
    packet.eyeFov[3] = -0.95f;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));

    im.Update(0.0f);

    XrView views[2] = {};
    im.GetEyeViews(views, 2);

    SECTION("Streaming IPD overrides the default eye separation")
    {
        CHECK_THAT(views[1].pose.position.x - views[0].pose.position.x, WithinAbs(0.070f, 0.001f));
    }

    SECTION("Streaming FOV is used for the left eye and mirrored for the right eye")
    {
        CHECK_THAT(views[0].fov.angleLeft, WithinAbs(-1.10f, 0.001f));
        CHECK_THAT(views[0].fov.angleRight, WithinAbs(0.90f, 0.001f));
        CHECK_THAT(views[0].fov.angleUp, WithinAbs(1.00f, 0.001f));
        CHECK_THAT(views[0].fov.angleDown, WithinAbs(-0.95f, 0.001f));

        CHECK_THAT(views[1].fov.angleLeft, WithinAbs(-0.90f, 0.001f));
        CHECK_THAT(views[1].fov.angleRight, WithinAbs(1.10f, 0.001f));
        CHECK_THAT(views[1].fov.angleUp, WithinAbs(1.00f, 0.001f));
        CHECK_THAT(views[1].fov.angleDown, WithinAbs(-0.95f, 0.001f));
    }
}

TEST_CASE("InputManager — streaming head pose", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);

    oxr::protocol::TrackingPacket packet = {};
    packet.headPosition[0] = 1.0f;
    packet.headPosition[1] = 2.0f;
    packet.headPosition[2] = 3.0f;
    glm::quat yaw45 = glm::angleAxis(0.785f, glm::vec3(0.0f, 1.0f, 0.0f));
    packet.headOrientation[0] = yaw45.x;
    packet.headOrientation[1] = yaw45.y;
    packet.headOrientation[2] = yaw45.z;
    packet.headOrientation[3] = yaw45.w;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));

    im.Update(0.0f);

    XrPosef pose = im.GetHeadPose();
    CHECK_THAT(pose.position.x, WithinAbs(1.0, 0.001));
    CHECK_THAT(pose.position.y, WithinAbs(2.0, 0.001));
    CHECK_THAT(pose.position.z, WithinAbs(3.0, 0.001));
    CHECK(std::abs(pose.orientation.y) > 0.01f);
}

TEST_CASE("InputManager — streaming controller activity gates pose updates", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("Meta Quest 2");

    oxr::protocol::TrackingPacket active = {};
    active.timestampNs = 1'000'000'000;
    active.headOrientation[3] = 1.0f;
    active.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
                           oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    active.leftControllerPos[0] = -0.35f;
    active.leftControllerPos[1] = 1.20f;
    active.leftControllerPos[2] = -0.55f;
    active.leftControllerRot[3] = 1.0f;
    active.rightControllerPos[0] = 0.35f;
    active.rightControllerPos[1] = 1.25f;
    active.rightControllerPos[2] = -0.50f;
    active.rightControllerRot[3] = 1.0f;

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&active), sizeof(active));
    im.Update(0.0f);

    CHECK(im.IsControllerTrackingActive(InputManager::Hand::Left));
    CHECK(im.IsInputDeviceActive(InputManager::Hand::Left));
    CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Left) ==
          "/interaction_profiles/meta/touch_controller_quest_2");
    XrPosef left = im.GetControllerPose(InputManager::Hand::Left);
    CHECK_THAT(left.position.x, WithinAbs(-0.35f, 0.001f));
    CHECK_THAT(left.position.y, WithinAbs(1.20f, 0.001f));
    CHECK_THAT(left.position.z, WithinAbs(-0.55f, 0.001f));

    oxr::protocol::TrackingPacket inactive = {};
    inactive.timestampNs = 1'011'111'111;
    inactive.headOrientation[3] = 1.0f;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&inactive), sizeof(inactive));
    im.Update(0.0f);

    CHECK_FALSE(im.IsControllerTrackingActive(InputManager::Hand::Left));
    CHECK_FALSE(im.IsInputDeviceActive(InputManager::Hand::Left));
    CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Left).empty());
    left = im.GetControllerPose(InputManager::Hand::Left);
    CHECK_THAT(left.position.x, WithinAbs(-0.35f, 0.001f));
    CHECK_THAT(left.position.y, WithinAbs(1.20f, 0.001f));
    CHECK_THAT(left.position.z, WithinAbs(-0.55f, 0.001f));
}

TEST_CASE("InputManager — streaming client names map to controller profiles and aliases", "[input]")
{
    struct Case
    {
        const char* clientName;
        const char* expectedProfile;
    };

    const Case cases[] = {
        {"Oculus Quest", "/interaction_profiles/oculus/touch_controller"},
        {"Meta Quest 1", "/interaction_profiles/meta/touch_controller_quest_1_rift_s"},
        {"Meta Quest 2", "/interaction_profiles/meta/touch_controller_quest_2"},
        {"Meta Quest 3", "/interaction_profiles/meta/touch_plus_controller"},
        {"Quest 3", "/interaction_profiles/meta/touch_plus_controller"},
        {"Unknown headset", "/interaction_profiles/oculus/touch_controller"},
        {"PICO Neo3", "/interaction_profiles/bytedance/pico_neo3_controller"},
        {"PICO 4", "/interaction_profiles/bytedance/pico4_controller"},
    };

    for (const Case& testCase : cases)
    {
        INFO(testCase.clientName);
        InputManager im;
        TrackingReceiver receiver;
        im.SetTrackingReceiver(&receiver);
        im.SetStreamingClientName(testCase.clientName);

        oxr::protocol::TrackingPacket packet = {};
        packet.timestampNs = 1'000'000'000;
        packet.headOrientation[3] = 1.0f;
        packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE;
        packet.leftControllerRot[3] = 1.0f;
        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
        im.Update(0.0f);

        CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Left) == testCase.expectedProfile);
        std::vector<std::string> profiles = im.GetActiveInteractionProfiles(InputManager::Hand::Left);
        CHECK(std::find(profiles.begin(), profiles.end(), testCase.expectedProfile) != profiles.end());
        CHECK(std::find(profiles.begin(), profiles.end(),
                        "/interaction_profiles/khr/simple_controller") != profiles.end());
        if (std::string(testCase.expectedProfile).find("/interaction_profiles/meta/") == 0)
        {
            CHECK(std::find(profiles.begin(), profiles.end(),
                            "/interaction_profiles/oculus/touch_controller") != profiles.end());
        }
    }
}

TEST_CASE("InputManager — Quest 3 controllers offer the Touch Plus extension profile before Touch", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("Meta Quest 3");

    oxr::protocol::TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE;
    packet.leftControllerRot[3] = 1.0f;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);

    const std::vector<std::string> expected = {
        "/interaction_profiles/meta/touch_plus_controller",
        "/interaction_profiles/meta/touch_controller_plus",
        "/interaction_profiles/oculus/touch_controller",
        "/interaction_profiles/khr/simple_controller",
    };
    CHECK(im.GetActiveInteractionProfiles(InputManager::Hand::Left) == expected);
}

TEST_CASE("Vision Pro thumbstick clicks are independent of stick deflection and the other hand", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("OXRSys visionOS");

    oxr::protocol::TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
                           oxr::protocol::TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;

    const auto update = [&] {
        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
        im.Update(0.0f);
        packet.timestampNs += 11'111'111;
    };
    const auto clicked = [&](InputManager::Hand hand) {
        return im.GetBooleanComponentForProfile(
            hand, "thumbstick/click", "/interaction_profiles/oculus/touch_controller");
    };
    using enum InputManager::Hand;

    packet.buttonState = oxr::protocol::BUTTON_LEFT_THUMBSTICK;
    update();
    CHECK(clicked(Left));
    CHECK_FALSE(clicked(Right));

    packet.buttonState = oxr::protocol::BUTTON_RIGHT_THUMBSTICK;
    update();
    CHECK_FALSE(clicked(Left));
    CHECK(clicked(Right));

    packet.buttonState = 0;
    packet.leftThumbstick[0] = 0.75f;
    packet.rightThumbstick[1] = -0.75f;
    update();
    CHECK_FALSE(clicked(Left));
    CHECK_FALSE(clicked(Right));
}

TEST_CASE("InputManager — streaming hands and controllers stay profile separated", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("Meta Quest 3");

    oxr::protocol::TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE |
                           oxr::protocol::TRACKING_FLAG_LEFT_HAND_ACTIVE;
    packet.leftControllerPos[0] = -0.40f;
    packet.leftControllerPos[1] = 1.10f;
    packet.leftControllerPos[2] = -0.60f;
    packet.leftControllerRot[3] = 1.0f;
    packet.leftTrigger = 0.20f;
    packet.leftGrip = 0.10f;
    packet.leftThumbstick[0] = 0.25f;
    packet.leftThumbstick[1] = -0.50f;
    PopulateLeftPinchingHand(packet, 0.10f, 1.30f, -0.20f);

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);

    constexpr const char* TouchPlusProfile = "/interaction_profiles/meta/touch_plus_controller";
    constexpr const char* HandProfile = "/interaction_profiles/ext/hand_interaction_ext";

    CHECK(im.IsControllerTrackingActive(InputManager::Hand::Left));
    CHECK(im.IsHandTrackingActive(InputManager::Hand::Left));
    CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Left) == TouchPlusProfile);

    std::vector<std::string> activeProfiles = im.GetActiveInteractionProfiles(InputManager::Hand::Left);
    CHECK(std::find(activeProfiles.begin(), activeProfiles.end(), TouchPlusProfile) !=
          activeProfiles.end());
    CHECK(std::find(activeProfiles.begin(), activeProfiles.end(), HandProfile) !=
          activeProfiles.end());
    CHECK(std::find(activeProfiles.begin(), activeProfiles.end(),
                    "/interaction_profiles/khr/simple_controller") != activeProfiles.end());

    CHECK_THAT(im.GetFloatComponentForProfile(InputManager::Hand::Left,
                                              "trigger/value", TouchPlusProfile),
               WithinAbs(0.20f, 0.001f));
    CHECK_THAT(im.GetFloatComponentForProfile(InputManager::Hand::Left,
                                              "squeeze/value", TouchPlusProfile),
               WithinAbs(0.10f, 0.001f));
    XrVector2f stick = im.GetVector2fComponentForProfile(InputManager::Hand::Left,
                                                         "thumbstick", TouchPlusProfile);
    CHECK_THAT(stick.x, WithinAbs(0.25f, 0.001f));
    CHECK_THAT(stick.y, WithinAbs(-0.50f, 0.001f));

    XrPosef controllerPose = im.GetPoseComponentForProfile(InputManager::Hand::Left,
                                                           "grip/pose", TouchPlusProfile);
    CHECK_THAT(controllerPose.position.x, WithinAbs(-0.40f, 0.001f));
    CHECK_THAT(controllerPose.position.y, WithinAbs(1.10f, 0.001f));
    CHECK_THAT(controllerPose.position.z, WithinAbs(-0.60f, 0.001f));

    CHECK(im.GetFloatComponentForProfile(InputManager::Hand::Left,
                                         "pinch_ext/value", HandProfile) > 0.95f);
    CHECK(im.GetFloatComponentForProfile(InputManager::Hand::Left,
                                         "grasp_ext/value", HandProfile) > 0.75f);
    XrPosef handPose = im.GetPoseComponentForProfile(InputManager::Hand::Left,
                                                     "grip/pose", HandProfile);
    CHECK_THAT(handPose.position.x, WithinAbs(0.10f, 0.001f));
    CHECK_THAT(handPose.position.y, WithinAbs(1.30f, 0.001f));
    CHECK_THAT(handPose.position.z, WithinAbs(-0.20f, 0.001f));

    oxr::protocol::TrackingPacket handOnly = {};
    handOnly.timestampNs = 1'011'111'111;
    handOnly.headOrientation[3] = 1.0f;
    handOnly.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_HAND_ACTIVE;
    PopulateLeftPinchingHand(handOnly, 0.20f, 1.35f, -0.25f);
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&handOnly), sizeof(handOnly));
    im.Update(0.0f);

    CHECK_FALSE(im.IsControllerTrackingActive(InputManager::Hand::Left));
    CHECK(im.IsHandTrackingActive(InputManager::Hand::Left));
    CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Left) == HandProfile);

    XrPosef lastControllerPose = im.GetControllerPose(InputManager::Hand::Left);
    CHECK_THAT(lastControllerPose.position.x, WithinAbs(-0.40f, 0.001f));
    CHECK_THAT(lastControllerPose.position.y, WithinAbs(1.10f, 0.001f));
    CHECK_THAT(lastControllerPose.position.z, WithinAbs(-0.60f, 0.001f));

    handPose = im.GetPoseComponentForProfile(InputManager::Hand::Left,
                                             "grip/pose", HandProfile);
    CHECK_THAT(handPose.position.x, WithinAbs(0.20f, 0.001f));
    CHECK_THAT(handPose.position.y, WithinAbs(1.35f, 0.001f));
    CHECK_THAT(handPose.position.z, WithinAbs(-0.25f, 0.001f));
}

TEST_CASE("InputManager — select follows trigger and squeeze follows grab", "[input]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("Oculus Quest");

    oxr::protocol::TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE;
    packet.leftControllerRot[3] = 1.0f;
    packet.leftTrigger = 0.75f;
    packet.leftGrip = 0.20f;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);

    CHECK_THAT(im.GetFloatComponent(InputManager::Hand::Left, "select/value"),
               WithinAbs(0.75f, 0.001f));
    CHECK_THAT(im.GetFloatComponent(InputManager::Hand::Left, "trigger/value"),
               WithinAbs(0.75f, 0.001f));
    CHECK_THAT(im.GetFloatComponent(InputManager::Hand::Left, "squeeze/value"),
               WithinAbs(0.20f, 0.001f));
    CHECK(im.GetButtonClick(InputManager::Hand::Left, "select/click"));
    CHECK_FALSE(im.GetButtonClick(InputManager::Hand::Left, "squeeze/click"));
}

TEST_CASE("InputManager — a Steam Frame client's controllers report the Frame profile and its inputs", "[input]")
{
    using namespace oxr::protocol;
    constexpr const char* kFrame = "/interaction_profiles/valve/frame_controller_valve";
    constexpr const char* kTouch = "/interaction_profiles/oculus/touch_controller";
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("FrameClient");

    TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE | TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.controllerProfile = CONTROLLER_PROFILE_VALVE_FRAME;
    // Right X pressed, left d-pad up pressed, right A touched; the client also sets the Touch bits
    // SteamVR's remap gives them: X -> Touch B, d-pad up -> Touch Y.
    packet.buttonState = BUTTON_FRAME_X | BUTTON_B | BUTTON_FRAME_DPAD_UP | BUTTON_Y | BUTTON_LEFT_BUMPER;
    packet.touchState = BUTTON_FRAME_A | BUTTON_A;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);

    for (InputManager::Hand hand : {InputManager::Hand::Left, InputManager::Hand::Right})
    {
        CHECK(im.GetCurrentInteractionProfile(hand) == kFrame);
        const std::vector<std::string> profiles = im.GetActiveInteractionProfiles(hand);
        REQUIRE(profiles.size() == 3);
        CHECK(profiles[0] == kFrame);
        CHECK(profiles[1] == kTouch);
        CHECK(profiles[2] == "/interaction_profiles/khr/simple_controller");
    }

    const auto L = InputManager::Hand::Left;
    const auto R = InputManager::Hand::Right;
    // Frame bindings see each input on its own.
    CHECK(im.GetBooleanComponentForProfile(R, "x/click", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(R, "b/click", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(R, "y/click", kFrame));
    CHECK(im.GetBooleanComponentForProfile(L, "dpad_up/click", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(L, "dpad_left/click", kFrame));
    CHECK(im.GetBooleanComponentForProfile(L, "bumper/click", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(R, "bumper/click", kFrame));
    CHECK(im.GetBooleanComponentForProfile(R, "a/touch", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(R, "a/click", kFrame));
    // An input on the other hand's controller does not exist there.
    CHECK_FALSE(im.GetBooleanComponentForProfile(L, "x/click", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(R, "dpad_up/click", kFrame));
    // Touch bindings see what SteamVR's emulation would give them.
    CHECK(im.GetBooleanComponentForProfile(R, "b/click", kTouch));
    CHECK(im.GetBooleanComponentForProfile(L, "y/click", kTouch));
    CHECK_FALSE(im.GetBooleanComponentForProfile(L, "x/click", kTouch));
}

TEST_CASE("InputManager — OXRSYS_FRAME_XBOX puts each Frame letter on the same Xbox letter under Touch", "[input]")
{
    // UEVR turns Touch into an Xbox pad: right a = A, left x = B, right b = X, left y = Y, squeeze = LB/RB,
    // menu = Start. With the layout on, pressing the Frame's B must reach the app as Touch left x (Xbox B), and so on.
    using namespace oxr::protocol;
    constexpr const char* kTouch = "/interaction_profiles/oculus/touch_controller";
    InputManager im;
    im.SetFrameXboxLayout(true);
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("FrameClient");
    const auto L = InputManager::Hand::Left;
    const auto R = InputManager::Hand::Right;

    uint64_t t = 1'000'000'000;
    auto send = [&](uint32_t buttons) {
        TrackingPacket packet = {};
        packet.timestampNs = (t += 11'000'000);
        packet.headOrientation[3] = 1.0f;
        packet.trackingFlags = TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE | TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
        packet.leftControllerRot[3] = 1.0f;
        packet.rightControllerRot[3] = 1.0f;
        packet.controllerProfile = CONTROLLER_PROFILE_VALVE_FRAME;
        packet.buttonState = buttons;
        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
        im.Update(0.0f);
    };
    auto pressed = [&](InputManager::Hand hand, const char* path) {
        return im.GetBooleanComponentForProfile(hand, path, kTouch);
    };

    // Frame B, with the Touch bit SteamVR's remap sets for it (B -> Touch B): the app must see left x only.
    send(BUTTON_FRAME_B | BUTTON_B);
    CHECK(pressed(L, "x/click"));
    CHECK_FALSE(pressed(R, "b/click"));
    CHECK_FALSE(pressed(R, "a/click"));
    CHECK_FALSE(pressed(L, "y/click"));

    // Frame X (SteamVR also sends Touch B): right b.
    send(BUTTON_FRAME_X | BUTTON_B);
    CHECK(pressed(R, "b/click"));
    CHECK_FALSE(pressed(L, "x/click"));

    // Frame Y (SteamVR sends Touch B): left y. Frame A: right a.
    send(BUTTON_FRAME_Y | BUTTON_B);
    CHECK(pressed(L, "y/click"));
    CHECK_FALSE(pressed(R, "b/click"));
    send(BUTTON_FRAME_A | BUTTON_A);
    CHECK(pressed(R, "a/click"));

    // The left bumper squeezes the left grip, the right menu is the menu, and the d-pad reads as itself.
    send(BUTTON_LEFT_BUMPER | BUTTON_FRAME_RIGHT_MENU | BUTTON_FRAME_DPAD_LEFT | BUTTON_X);
    CHECK(im.GetFloatComponent(L, "squeeze/value") == 1.0f);
    CHECK(im.GetFloatComponent(R, "squeeze/value") == 0.0f);
    CHECK(pressed(L, "menu/click"));
    CHECK(pressed(L, "dpad_left/click"));
    CHECK_FALSE(pressed(L, "dpad_up/click"));
    CHECK_FALSE(pressed(R, "dpad_left/click"));
    CHECK_FALSE(pressed(R, "a/click"));   // SteamVR's Touch X for the d-pad is gone, and nothing else is pressed
    CHECK_FALSE(pressed(L, "x/click"));

    // Off: SteamVR's meaning comes through untouched (Frame B -> Touch B).
    im.SetFrameXboxLayout(false);
    send(BUTTON_FRAME_B | BUTTON_B);
    CHECK(pressed(R, "b/click"));
    CHECK_FALSE(pressed(L, "x/click"));
}

TEST_CASE("InputManager — OXRSYS_FRAME_XBOX leaves native Frame inputs alone", "[input]")
{
    // The Xbox layout feeds Touch bindings only. A binding on the Frame's own profile reads the controller as sent.
    using namespace oxr::protocol;
    constexpr const char* kFrame = "/interaction_profiles/valve/frame_controller_valve";
    constexpr const char* kTouch = "/interaction_profiles/oculus/touch_controller";
    InputManager im;
    im.SetFrameXboxLayout(true);
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("FrameClient");
    const auto L = InputManager::Hand::Left;
    const auto R = InputManager::Hand::Right;

    TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE | TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    packet.leftControllerRot[3] = 1.0f;
    packet.rightControllerRot[3] = 1.0f;
    packet.controllerProfile = CONTROLLER_PROFILE_VALVE_FRAME;
    packet.buttonState = BUTTON_LEFT_BUMPER | BUTTON_FRAME_RIGHT_MENU;
    packet.leftGrip = 0.25f;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);

    // Native: the bumper is the bumper, the squeeze keeps its own value, and the right menu is not the left view.
    CHECK(im.GetBooleanComponentForProfile(L, "bumper/click", kFrame));
    CHECK(im.GetFloatComponentForProfile(L, "squeeze/value", kFrame) == 0.25f);
    CHECK_FALSE(im.GetBooleanComponentForProfile(L, "squeeze/value", kFrame));
    CHECK(im.GetFloatComponentForProfile(R, "squeeze/value", kFrame) == 0.0f);
    CHECK(im.GetBooleanComponentForProfile(R, "menu/click", kFrame));
    CHECK_FALSE(im.GetBooleanComponentForProfile(L, "view/click", kFrame));

    // Touch, laid out as Xbox: the bumper squeezes the grip and the right menu is the menu.
    CHECK(im.GetFloatComponentForProfile(L, "squeeze/value", kTouch) == 1.0f);
    CHECK(im.GetBooleanComponentForProfile(L, "squeeze/value", kTouch));
    CHECK(im.GetFloatComponentForProfile(R, "squeeze/value", kTouch) == 0.0f);
    CHECK(im.GetBooleanComponentForProfile(L, "menu/click", kTouch));
}

TEST_CASE("TrackingReceiver — a packet that stops before touchState carries no controller profile", "[input]")
{
    using namespace oxr::protocol;
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);
    im.SetStreamingClientName("FrameClient");

    // A packet that carries controllerProfile but stops before the end of touchState is from a client with
    // another layout. Whatever sits there must not select a profile.
    TrackingPacket packet = {};
    packet.timestampNs = 1'000'000'000;
    packet.headOrientation[3] = 1.0f;
    packet.trackingFlags = TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    packet.rightControllerRot[3] = 1.0f;
    packet.controllerProfile = CONTROLLER_PROFILE_VALVE_FRAME;
    packet.touchState = 0xffffffffu;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), offsetof(TrackingPacket, touchState));
    im.Update(0.0f);
    CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Right) == "/interaction_profiles/oculus/touch_controller");

    packet.timestampNs += 11'000'000;   // a newer packet: the receiver drops one that is not
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
    im.Update(0.0f);
    CHECK(im.GetCurrentInteractionProfile(InputManager::Hand::Right) ==
          "/interaction_profiles/valve/frame_controller_valve");
}

TEST_CASE("TrackingReceiver — predicted pose extrapolates recent motion", "[input]")
{
    TrackingReceiver receiver;

    oxr::protocol::TrackingPacket first = {};
    first.timestampNs = 1'000'000'000;
    first.headPosition[0] = 0.000f;
    first.headOrientation[3] = 1.0f;

    oxr::protocol::TrackingPacket second = {};
    second.timestampNs = 1'011'111'111;
    second.headPosition[0] = 0.020f;
    glm::quat yaw10 = glm::angleAxis(0.1745f, glm::vec3(0.0f, 1.0f, 0.0f));
    second.headOrientation[0] = yaw10.x;
    second.headOrientation[1] = yaw10.y;
    second.headOrientation[2] = yaw10.z;
    second.headOrientation[3] = yaw10.w;

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&first), sizeof(first));
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&second), sizeof(second));
    receiver.SetPredictionHorizonMs(11.0f);

    oxr::protocol::TrackingPacket predicted = {};
    REQUIRE(receiver.GetPredictedPose(predicted));

    SECTION("Head position advances beyond the latest packet")
    {
        CHECK(predicted.headPosition[0] > second.headPosition[0]);
    }

    SECTION("Head orientation advances beyond the latest packet")
    {
        CHECK(std::abs(predicted.headOrientation[1]) > std::abs(second.headOrientation[1]));
    }
}

TEST_CASE("TrackingReceiver — controller prediction requires active history", "[input]")
{
    TrackingReceiver receiver;

    oxr::protocol::TrackingPacket inactive = {};
    inactive.timestampNs = 1'000'000'000;
    inactive.headOrientation[3] = 1.0f;

    oxr::protocol::TrackingPacket active = {};
    active.timestampNs = 1'011'111'111;
    active.headOrientation[3] = 1.0f;
    active.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE;
    active.leftControllerPos[0] = -0.30f;
    active.leftControllerPos[1] = 1.10f;
    active.leftControllerPos[2] = -0.50f;
    active.leftControllerRot[3] = 1.0f;

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&inactive), sizeof(inactive));
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&active), sizeof(active));
    receiver.SetPredictionHorizonMs(20.0f);

    oxr::protocol::TrackingPacket predicted = {};
    REQUIRE(receiver.GetPredictedPose(predicted));

    CHECK((predicted.trackingFlags & oxr::protocol::TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE) != 0);
    CHECK_THAT(predicted.leftControllerPos[0], WithinAbs(active.leftControllerPos[0], 0.001f));
    CHECK_THAT(predicted.leftControllerPos[1], WithinAbs(active.leftControllerPos[1], 0.001f));
    CHECK_THAT(predicted.leftControllerPos[2], WithinAbs(active.leftControllerPos[2], 0.001f));
}

TEST_CASE("TrackingReceiver — angular velocity uses the full prediction horizon", "[input]")
{
    TrackingReceiver receiver;

    oxr::protocol::TrackingPacket first = {};
    first.timestampNs = 2'000'000'000;
    first.headOrientation[3] = 1.0f;

    oxr::protocol::TrackingPacket second = {};
    second.timestampNs = 2'011'111'111;
    second.headOrientation[3] = 1.0f;
    second.headAngularVelocity[1] = 1.0f;

    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&first), sizeof(first));
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&second), sizeof(second));
    receiver.SetPredictionHorizonMs(20.0f);

    oxr::protocol::TrackingPacket predicted = {};
    REQUIRE(receiver.GetPredictedPose(predicted));

    CHECK_THAT(predicted.headOrientation[1], WithinAbs(std::sin(0.010f), 0.001f));
    CHECK_THAT(predicted.headOrientation[3], WithinAbs(std::cos(0.010f), 0.001f));
}

TEST_CASE("TrackingReceiver — a new client's clock is not ordered behind the last client's", "[input]")
{
    TrackingReceiver receiver;

    // The previous client stamped its samples with a clock far ahead of the next one
    // (a simulator on Mac uptime in days, then a headset on seconds of its own uptime).
    oxr::protocol::TrackingPacket previousClient = {};
    previousClient.timestampNs = 500000000000000;
    receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&previousClient), sizeof(previousClient));

    oxr::protocol::TrackingPacket nextClient = {};
    nextClient.timestampNs = 2000000000;

    SECTION("Without a reset the reorder guard drops the next client's samples")
    {
        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&nextClient), sizeof(nextClient));
        CHECK(receiver.GetReorderedDropCount() == 1);
    }

    SECTION("After a reset the next client's samples are stored")
    {
        receiver.ResetHistory();
        oxr::protocol::TrackingPacket latest = {};
        CHECK_FALSE(receiver.GetLatestPose(latest));

        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&nextClient), sizeof(nextClient));
        CHECK(receiver.GetReorderedDropCount() == 0);
        REQUIRE(receiver.GetLatestPose(latest));
        CHECK(latest.timestampNs == nextClient.timestampNs);
    }
}

TEST_CASE("InputManager — tracked hand orientation follows OpenXR XR_EXT_hand_tracking axes", "[input][hand]")
{
    InputManager im;
    TrackingReceiver receiver;
    im.SetTrackingReceiver(&receiver);

    auto setJoint = [](float (&joints)[oxr::protocol::HAND_JOINT_COUNT][4], uint32_t idx,
                       float x, float y, float z, float r = 0.01f) {
        joints[idx][0] = x;
        joints[idx][1] = y;
        joints[idx][2] = z;
        joints[idx][3] = r;
    };

    SECTION("Flat palm-down left and right hands produce identity orientation (-Z distal, +Y dorsal)")
    {
        oxr::protocol::TrackingPacket packet = {};
        packet.timestampNs = 1'000'000'000;
        packet.headOrientation[3] = 1.0f;
        packet.trackingFlags = oxr::protocol::TRACKING_FLAG_LEFT_HAND_ACTIVE |
                               oxr::protocol::TRACKING_FLAG_RIGHT_HAND_ACTIVE;

        // Left hand flat palm down, fingers along -Z: index on +X, little on -X.
        setJoint(packet.leftHandJoints, XR_HAND_JOINT_PALM_EXT, -0.2f, 1.2f, -0.4f, 0.025f);
        setJoint(packet.leftHandJoints, XR_HAND_JOINT_WRIST_EXT, -0.2f, 1.2f, -0.32f, 0.02f);
        setJoint(packet.leftHandJoints, XR_HAND_JOINT_INDEX_PROXIMAL_EXT, -0.17f, 1.2f, -0.45f, 0.01f);
        setJoint(packet.leftHandJoints, XR_HAND_JOINT_LITTLE_PROXIMAL_EXT, -0.23f, 1.2f, -0.45f, 0.01f);

        // Right hand flat palm down, fingers along -Z: index on -X, little on +X.
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_PALM_EXT, 0.2f, 1.2f, -0.4f, 0.025f);
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_WRIST_EXT, 0.2f, 1.2f, -0.32f, 0.02f);
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_INDEX_PROXIMAL_EXT, 0.17f, 1.2f, -0.45f, 0.01f);
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_LITTLE_PROXIMAL_EXT, 0.23f, 1.2f, -0.45f, 0.01f);

        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
        im.Update(0.0f);

        for (InputManager::Hand hand : {InputManager::Hand::Left, InputManager::Hand::Right})
        {
            XrHandJointLocationEXT joints[XR_HAND_JOINT_COUNT_EXT] = {};
            im.GetHandJointLocations(hand, joints, XR_HAND_JOINT_COUNT_EXT);
            const auto& q = joints[XR_HAND_JOINT_PALM_EXT].pose.orientation;
            const glm::quat rot(q.w, q.x, q.y, q.z);
            const glm::vec3 distal = rot * glm::vec3(0.0f, 0.0f, -1.0f);
            const glm::vec3 dorsal = rot * glm::vec3(0.0f, 1.0f, 0.0f);
            const glm::vec3 right = rot * glm::vec3(1.0f, 0.0f, 0.0f);
            CHECK_THAT(distal.x, WithinAbs(0.0f, 1e-4f));
            CHECK_THAT(distal.y, WithinAbs(0.0f, 1e-4f));
            CHECK_THAT(distal.z, WithinAbs(-1.0f, 1e-4f));
            CHECK_THAT(dorsal.x, WithinAbs(0.0f, 1e-4f));
            CHECK_THAT(dorsal.y, WithinAbs(1.0f, 1e-4f));
            CHECK_THAT(dorsal.z, WithinAbs(0.0f, 1e-4f));
            CHECK_THAT(right.x, WithinAbs(1.0f, 1e-4f));
            CHECK_THAT(right.y, WithinAbs(0.0f, 1e-4f));
            CHECK_THAT(right.z, WithinAbs(0.0f, 1e-4f));
        }
    }

    SECTION("Vertical right hand pointing forward has -Z along fingers and -Y out palm (-X)")
    {
        oxr::protocol::TrackingPacket packet = {};
        packet.timestampNs = 2'000'000'000;
        packet.headOrientation[3] = 1.0f;
        packet.trackingFlags = oxr::protocol::TRACKING_FLAG_RIGHT_HAND_ACTIVE;

        // Right hand held like a handshake (palm facing left/-X, back of hand facing right/+X,
        // thumb/index up/+Y, little finger down/-Y, fingers pointing forward/-Z).
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_PALM_EXT, 0.2f, 1.2f, -0.4f, 0.025f);
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_WRIST_EXT, 0.2f, 1.2f, -0.32f, 0.02f);
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_INDEX_PROXIMAL_EXT, 0.2f, 1.23f, -0.45f, 0.01f);
        setJoint(packet.rightHandJoints, XR_HAND_JOINT_LITTLE_PROXIMAL_EXT, 0.2f, 1.17f, -0.45f, 0.01f);

        receiver.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
        im.Update(0.0f);

        XrHandJointLocationEXT joints[XR_HAND_JOINT_COUNT_EXT] = {};
        im.GetHandJointLocations(InputManager::Hand::Right, joints, XR_HAND_JOINT_COUNT_EXT);
        const auto& q = joints[XR_HAND_JOINT_PALM_EXT].pose.orientation;
        const glm::quat rot(q.w, q.x, q.y, q.z);
        const glm::vec3 distal = rot * glm::vec3(0.0f, 0.0f, -1.0f);
        const glm::vec3 dorsal = rot * glm::vec3(0.0f, 1.0f, 0.0f);
        const glm::vec3 palmar = rot * glm::vec3(0.0f, -1.0f, 0.0f);
        CHECK_THAT(distal.x, WithinAbs(0.0f, 1e-4f));
        CHECK_THAT(distal.y, WithinAbs(0.0f, 1e-4f));
        CHECK_THAT(distal.z, WithinAbs(-1.0f, 1e-4f));
        CHECK_THAT(dorsal.x, WithinAbs(1.0f, 1e-4f));
        CHECK_THAT(dorsal.y, WithinAbs(0.0f, 1e-4f));
        CHECK_THAT(dorsal.z, WithinAbs(0.0f, 1e-4f));
        CHECK_THAT(palmar.x, WithinAbs(-1.0f, 1e-4f));
        CHECK_THAT(palmar.y, WithinAbs(0.0f, 1e-4f));
        CHECK_THAT(palmar.z, WithinAbs(0.0f, 1e-4f));
    }
}

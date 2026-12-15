// SPDX-License-Identifier: MPL-2.0

#include "LinkTracking.h"

#include <HandOrientationPacking.h>
#include <session.hpp>

#include <algorithm>
#include <cmath>
#include <limits>
#include <numbers>

namespace oxrsys::link
{
namespace
{
using namespace oxr::protocol;

// Pose2 and Hands share the Quest clock. Hands refresh at about 25-30 Hz
// and the latest record can outlive tracking while Pose2 keeps arriving.
constexpr uint64_t MaxSampleSkewNs = 100'000'000;

bool NearSample(uint64_t a, uint64_t b)
{
    return a && b && std::max(a, b) - std::min(a, b) <= MaxSampleSkewNs;
}

bool FiniteVector(const float* v)
{
    return std::isfinite(v[0]) && std::isfinite(v[1]) && std::isfinite(v[2]);
}

bool ValidPose(const float* position, const float* rotation)
{
    const float normSquared = rotation[0] * rotation[0] + rotation[1] * rotation[1] +
                              rotation[2] * rotation[2] + rotation[3] * rotation[3];
    return FiniteVector(position) && normSquared > 0.9f && normSquared < 1.1f;
}

void CopyPosition(const float* source, float* target)
{
    target[0] = source[0];
    target[1] = source[1] + LinkEyeHeightM;
    target[2] = source[2];
}

void CopyVelocity(const float* source, float* target, uint32_t flag, TrackingPacket& packet)
{
    if (FiniteVector(source))
    {
        std::copy_n(source, 3, target);
        packet.trackingFlags |= flag;
    }
}

void CopyController(int hand, const qb::ControllerPose& pose, const qb::DeviceInput& input,
                    TrackingPacket& packet)
{
    const auto& state = input.controllers[hand];
    constexpr uint64_t tracked = qb::pose_status::kOrientationTracked | qb::pose_status::kPositionTracked;
    if (!pose.present || !pose.has_pose || (pose.status & tracked) != tracked ||
        !state.present || !(input.controller_mask & (1u << hand)) ||
        !NearSample(pose.sample_time_ns, packet.timestampNs) || !ValidPose(pose.position, pose.orientation))
    {
        return;
    }

    const bool left = hand == 0;
    packet.trackingFlags |= left ? TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE : TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE;
    CopyPosition(pose.position, left ? packet.leftControllerPos : packet.rightControllerPos);
    std::copy_n(pose.orientation, 4, left ? packet.leftControllerRot : packet.rightControllerRot);
    CopyVelocity(pose.linear_velocity, left ? packet.leftControllerLinearVelocity : packet.rightControllerLinearVelocity,
                 left ? TRACKING_FLAG_LEFT_CONTROLLER_LINEAR_VELOCITY_VALID
                      : TRACKING_FLAG_RIGHT_CONTROLLER_LINEAR_VELOCITY_VALID, packet);
    CopyVelocity(pose.angular_velocity, left ? packet.leftControllerAngularVelocity : packet.rightControllerAngularVelocity,
                 left ? TRACKING_FLAG_LEFT_CONTROLLER_ANGULAR_VELOCITY_VALID
                      : TRACKING_FLAG_RIGHT_CONTROLLER_ANGULAR_VELOCITY_VALID, packet);

    // The recorded Touch devices report 1 at rest for both analog controls.
    auto travel = [](float raw) {
        return std::isfinite(raw) ? std::clamp(1.0f - raw, 0.0f, 1.0f) : 0.0f;
    };
    (left ? packet.leftTrigger : packet.rightTrigger) = travel(state.trigger);
    (left ? packet.leftGrip : packet.rightGrip) = travel(state.grip);
    auto& stick = left ? packet.leftThumbstick : packet.rightThumbstick;
    for (int i = 0; i < 2; ++i)
    {
        stick[i] = std::isfinite(state.stick[i]) ? std::clamp(state.stick[i], -1.0f, 1.0f) : 0.0f;
    }

    auto button = [&](uint32_t press, uint32_t touch, uint32_t bit) {
        if (state.buttons & press) packet.buttonState |= bit;
        if (state.touches & touch) packet.touchState |= bit;
    };
    button(left ? qb::raw_button::kX : qb::raw_button::kA, qb::raw_touch::kPrimary, left ? BUTTON_X : BUTTON_A);
    button(left ? qb::raw_button::kY : qb::raw_button::kB, qb::raw_touch::kSecondary, left ? BUTTON_Y : BUTTON_B);
    button(left ? qb::raw_button::kLeftStick : qb::raw_button::kRightStick, qb::raw_touch::kStick,
           left ? BUTTON_LEFT_THUMBSTICK : BUTTON_RIGHT_THUMBSTICK);
    button(0, qb::raw_touch::kTrigger, left ? BUTTON_LEFT_TRIGGER : BUTTON_RIGHT_TRIGGER);
    if (left && (state.buttons & qb::raw_button::kMenu))
    {
        packet.buttonState |= BUTTON_MENU;
    }
}

void CopyHand(int hand, const qb::Session& session, TrackingPacket& packet)
{
    static_assert(qb::kHandJoints == HAND_JOINT_COUNT);
    if (!session.hands() || !session.skeleton(hand))
    {
        return;
    }
    const auto& record = session.hands()->hands[hand];
    if (record.status != 1 || !(record.confidence > 0.0f) || !(record.scale > 0.0f) ||
        !std::isfinite(record.time_s) || record.time_s <= 0 ||
        std::abs(record.time_s * 1e9 - packet.timestampNs) > MaxSampleSkewNs)
    {
        return;
    }

    const auto joints = qb::hand_joints(hand, record, *session.skeleton(hand));
    auto& positions = hand == 0 ? packet.leftHandJoints : packet.rightHandJoints;
    auto& orientations = hand == 0 ? packet.leftHandJointOrientations : packet.rightHandJointOrientations;
    auto& mask = hand == 0 ? packet.leftHandJointValidMask : packet.rightHandJointValidMask;
    for (size_t i = 0; i < joints.size(); ++i)
    {
        const auto& joint = joints[i];
        if (!ValidPose(joint.pos, joint.rot) || !std::isfinite(joint.radius) || joint.radius <= 0)
        {
            continue;
        }
        CopyPosition(joint.pos, positions[i]);
        positions[i][3] = joint.radius;
        orientations[i] = PackSmallestThreeQuaternion(joint.rot[0], joint.rot[1], joint.rot[2], joint.rot[3]);
        mask |= 1u << i;
    }
    if (mask != 0)
    {
        packet.trackingFlags |= TRACKING_FLAG_HAND_JOINT_ORIENTATIONS_VALID;
        packet.trackingFlags |= hand == 0 ? TRACKING_FLAG_LEFT_HAND_ACTIVE : TRACKING_FLAG_RIGHT_HAND_ACTIVE;
    }
}
} // namespace

bool BuildTrackingPacket(const qb::Session& session, oxr::protocol::TrackingPacket& packet,
                         bool isInputFresh, const qb::DeviceInput* legacyInput)
{
    packet = {};
    if (session.state() != qb::State::Streaming || !session.head_pose())
    {
        return false;
    }
    const auto& head = *session.head_pose();
    if (!NearSample(head.sample_time_ns, head.send_time_ns) ||
        head.sample_time_ns > std::numeric_limits<int64_t>::max() || !ValidPose(head.position, head.orientation))
    {
        return false;
    }

    packet.timestampNs = static_cast<int64_t>(head.sample_time_ns);
    CopyPosition(head.position, packet.headPosition);
    std::copy_n(head.orientation, 4, packet.headOrientation);
    CopyVelocity(head.linear_velocity, packet.headLinearVelocity, TRACKING_FLAG_HEAD_LINEAR_VELOCITY_VALID, packet);
    CopyVelocity(head.angular_velocity, packet.headAngularVelocity, TRACKING_FLAG_HEAD_ANGULAR_VELOCITY_VALID, packet);

    auto validIpd = [](float value) { return value >= 0.03f && value <= 0.09f; };
    if (const auto& device = session.device_info())
    {
        if (validIpd(device->ipd_m)) packet.ipd = device->ipd_m;
        const auto& fov = device->fov_deg[0];
        if (std::all_of(fov, fov + 4, [](float angle) { return angle > 0 && angle < 90; }))
        {
            constexpr float radians = std::numbers::pi_v<float> / 180.0f;
            packet.eyeFov[0] = -fov[2] * radians;
            packet.eyeFov[1] = fov[3] * radians;
            packet.eyeFov[2] = fov[0] * radians;
            packet.eyeFov[3] = -fov[1] * radians;
        }
    }
    packet.leftControllerRot[3] = packet.rightControllerRot[3] = 1.0f;
    const auto* input = legacyInput;
    if (!input && isInputFresh && session.device_input())
        input = &*session.device_input();
    if (input)
    {
        if (validIpd(input->ipd)) packet.ipd = input->ipd;
        CopyController(0, session.controller_poses()[0], *input, packet);
        CopyController(1, session.controller_poses()[1], *input, packet);
    }
    CopyHand(0, session, packet);
    CopyHand(1, session, packet);
    return true;
}
} // namespace oxrsys::link

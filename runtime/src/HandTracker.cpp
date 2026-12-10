// SPDX-License-Identifier: MPL-2.0

#include "HandTracker.h"
#include "Session.h"
#include "Space.h"
#include "Runtime.h"
#include "InputManager.h"
#include <cmath>
#include <glm/glm.hpp>
#include <glm/gtc/quaternion.hpp>

namespace
{

XrHandJointVelocitiesEXT* FindJointVelocities(XrHandJointLocationsEXT* locations)
{
    auto* next = reinterpret_cast<XrBaseOutStructure*>(locations->next);
    while (next != nullptr)
    {
        if (next->type == XR_TYPE_HAND_JOINT_VELOCITIES_EXT)
        {
            return reinterpret_cast<XrHandJointVelocitiesEXT*>(next);
        }
        next = next->next;
    }

    return nullptr;
}

void ClearJointLocations(XrHandJointLocationsEXT* locations)
{
    if (locations == nullptr || locations->jointLocations == nullptr)
    {
        return;
    }

    for (uint32_t i = 0; i < locations->jointCount; ++i)
    {
        locations->jointLocations[i].locationFlags = 0;
        locations->jointLocations[i].pose.orientation = {0.0f, 0.0f, 0.0f, 1.0f};
        locations->jointLocations[i].pose.position = {0.0f, 0.0f, 0.0f};
        locations->jointLocations[i].radius = 0.0f;
    }
}

void ClearJointVelocities(XrHandJointVelocitiesEXT* velocities)
{
    if (velocities == nullptr || velocities->jointVelocities == nullptr)
    {
        return;
    }

    for (uint32_t i = 0; i < velocities->jointCount; ++i)
    {
        velocities->jointVelocities[i].velocityFlags = 0;
        velocities->jointVelocities[i].linearVelocity = {0.0f, 0.0f, 0.0f};
        velocities->jointVelocities[i].angularVelocity = {0.0f, 0.0f, 0.0f};
    }
}

} // namespace

HandTracker::HandTracker(Session* session, XrHandEXT hand)
    : session_(session), hand_(hand)
{
    Runtime::Get().RegisterHandle(handle_, this);
}

HandTracker::~HandTracker()
{
    Runtime::Get().RemoveHandle(handle_);
}

XrResult HandTracker::LocateHandJoints(XrSpace baseSpace, XrTime /*time*/,
                                        XrHandJointLocationsEXT* locations)
{
    if (locations == nullptr)
    {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    auto* base = Runtime::Get().FromHandle<Space>(reinterpret_cast<uint64_t>(baseSpace));
    if (base == nullptr || base->GetSession() != session_)
    {
        return XR_ERROR_HANDLE_INVALID;
    }

    XrHandJointVelocitiesEXT* velocities = FindJointVelocities(locations);
    if (locations->jointCount != XR_HAND_JOINT_COUNT_EXT || locations->jointLocations == nullptr)
    {
        return XR_ERROR_VALIDATION_FAILURE;
    }
    if (velocities != nullptr &&
        (velocities->jointCount != XR_HAND_JOINT_COUNT_EXT || velocities->jointVelocities == nullptr))
    {
        return XR_ERROR_VALIDATION_FAILURE;
    }

    const InputManager& inputManager = session_->GetInputManager();

    InputManager::Hand hand = (hand_ == XR_HAND_LEFT_EXT)
                                  ? InputManager::Hand::Left
                                  : InputManager::Hand::Right;

    if (!inputManager.IsHandTrackingActive(hand))
    {
        locations->isActive = XR_FALSE;
        ClearJointLocations(locations);
        ClearJointVelocities(velocities);
        return XR_SUCCESS;
    }

    XrPosef basePose = {};
    if (!base->TryGetWorldPose(basePose))
    {
        locations->isActive = XR_TRUE;
        ClearJointLocations(locations);
        ClearJointVelocities(velocities);
        return XR_SUCCESS;
    }

    locations->isActive = XR_TRUE;
    inputManager.GetHandJointLocations(hand, locations->jointLocations, locations->jointCount);

    const glm::quat baseRotRaw(
        basePose.orientation.w, basePose.orientation.x, basePose.orientation.y, basePose.orientation.z);
    const float baseRotLenSq = glm::dot(baseRotRaw, baseRotRaw);
    const glm::quat baseRot = (std::isfinite(baseRotLenSq) && baseRotLenSq > 1e-12f)
                                  ? glm::normalize(baseRotRaw)
                                  : glm::quat(1.0f, 0.0f, 0.0f, 0.0f);
    const glm::quat baseRotInv = glm::inverse(baseRot);
    const glm::vec3 basePos(basePose.position.x, basePose.position.y, basePose.position.z);

    for (uint32_t i = 0; i < locations->jointCount; ++i)
    {
        auto& joint = locations->jointLocations[i];
        if ((joint.locationFlags & XR_SPACE_LOCATION_POSITION_VALID_BIT) != 0)
        {
            const glm::vec3 worldPos(joint.pose.position.x, joint.pose.position.y, joint.pose.position.z);
            const glm::vec3 relPos = baseRotInv * (worldPos - basePos);
            joint.pose.position = {relPos.x, relPos.y, relPos.z};
        }
        if ((joint.locationFlags & XR_SPACE_LOCATION_ORIENTATION_VALID_BIT) != 0)
        {
            const glm::quat worldRot(joint.pose.orientation.w, joint.pose.orientation.x,
                                     joint.pose.orientation.y, joint.pose.orientation.z);
            const glm::quat relRot = glm::normalize(baseRotInv * worldRot);
            joint.pose.orientation = {relRot.x, relRot.y, relRot.z, relRot.w};
        }
    }

    ClearJointVelocities(velocities);

    return XR_SUCCESS;
}

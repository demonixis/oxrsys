// SPDX-License-Identifier: MPL-2.0

#include "Space.h"
#include "SpaceVelocity.h"
#include "Session.h"
#include "Runtime.h"
#include "InputManager.h"
#include "ActionSet.h"
#include <glm/glm.hpp>
#include <glm/gtc/quaternion.hpp>

Space::Space(Session* session, Type type, XrReferenceSpaceType refType, const XrPosef& poseInSpace)
    : session_(session), type_(type), referenceSpaceType_(refType), poseInSpace_(poseInSpace)
{
    Runtime::Get().RegisterHandle(handle_, this);
}

Space::Space(Session* session, XrAction action, XrPath subactionPath, const XrPosef& poseInSpace)
    : session_(session), type_(Type::Action), poseInSpace_(poseInSpace), action_(action), subactionPath_(subactionPath)
{
    Runtime::Get().RegisterHandle(handle_, this);
}

Space::~Space()
{
    Runtime::Get().RemoveHandle(handle_);
}

static glm::quat ToGlm(const XrQuaternionf& q)
{
    return glm::quat(q.w, q.x, q.y, q.z);
}

static glm::vec3 ToGlm(const XrVector3f& v)
{
    return glm::vec3(v.x, v.y, v.z);
}

static XrQuaternionf ToXr(const glm::quat& q)
{
    return {q.x, q.y, q.z, q.w};
}

static XrVector3f ToXr(const glm::vec3& v)
{
    return {v.x, v.y, v.z};
}

static XrSpaceVelocity* FindSpaceVelocity(void* next)
{
    auto* current = reinterpret_cast<XrBaseOutStructure*>(next);
    while (current != nullptr)
    {
        if (current->type == XR_TYPE_SPACE_VELOCITY)
        {
            return reinterpret_cast<XrSpaceVelocity*>(current);
        }
        current = current->next;
    }
    return nullptr;
}

static InputManager::Hand HandFromPath(XrPath subactionPath)
{
    std::string pathStr = Runtime::Get().GetPathString(subactionPath);
    if (pathStr.find("right") != std::string::npos)
    {
        return InputManager::Hand::Right;
    }
    return InputManager::Hand::Left;
}

static InputManager::Hand HandFromBindingPath(const std::string& bindingPath)
{
    if (bindingPath.find("/user/hand/right") != std::string::npos)
    {
        return InputManager::Hand::Right;
    }
    return InputManager::Hand::Left;
}

static std::string ComponentFromBindingPath(const std::string& bindingPath)
{
    size_t inputPos = bindingPath.find("/input/");
    if (inputPos == std::string::npos)
    {
        return "";
    }
    return bindingPath.substr(inputPos + 7);
}

struct LocatedWorldPose
{
    XrPosef pose{};
    bool active = true;
    XrSpaceVelocity velocity = {XR_TYPE_SPACE_VELOCITY};
};

// Compute world pose of a space.
static LocatedWorldPose GetWorldPose(const Space* space, const InputManager& inputManager)
{
    LocatedWorldPose result{};
    result.pose.orientation = {0, 0, 0, 1};
    result.pose.position = {0, 0, 0};

    if (space->GetType() == Space::Type::Reference)
    {
        switch (space->GetReferenceSpaceType())
        {
            case XR_REFERENCE_SPACE_TYPE_VIEW:
                result.pose = inputManager.GetHeadPose();
                if (space->GetSession()->HasTrackingConnection())
                {
                    result.velocity = inputManager.GetHeadVelocity();
                }
                break;
            case XR_REFERENCE_SPACE_TYPE_LOCAL:
            case XR_REFERENCE_SPACE_TYPE_LOCAL_FLOOR:
            case XR_REFERENCE_SPACE_TYPE_STAGE:
                // Distinct origins per OpenXR semantics: STAGE at the physical
                // floor (client head pose is floor-relative), LOCAL anchored to the
                // HMD pose at session start (yaw-only, ~eye height), LOCAL_FLOOR =
                // LOCAL x/z + yaw at floor height.
                result.pose = inputManager.GetReferenceSpacePose(space->GetReferenceSpaceType());
                result.velocity.velocityFlags =
                    XR_SPACE_VELOCITY_LINEAR_VALID_BIT | XR_SPACE_VELOCITY_ANGULAR_VALID_BIT;
                break;
            default:
                break;
        }
    }
    else if (space->GetType() == Space::Type::Action)
    {
        auto* action = Runtime::Get().FromHandle<ActionState>(
            reinterpret_cast<uint64_t>(space->GetAction()));
        std::string poseBindingPath;
        std::string poseProfilePath;
        bool poseActive = false;

        if (action != nullptr)
        {
            const auto& data = action->GetSubactionData(space->GetSubactionPath());
            poseActive = data.poseActive;
            poseBindingPath = Runtime::Get().GetPathString(data.poseSourcePath);
            poseProfilePath = data.poseSourceProfile;

            if (poseBindingPath.empty() || !poseActive)
            {
                const auto& fallbackData = action->GetSubactionData(XR_NULL_PATH);
                poseActive = fallbackData.poseActive;
                poseBindingPath = Runtime::Get().GetPathString(fallbackData.poseSourcePath);
                poseProfilePath = fallbackData.poseSourceProfile;
            }
        }

        result.active = poseActive;
        if (poseActive && !poseBindingPath.empty())
        {
            InputManager::Hand hand = HandFromBindingPath(poseBindingPath);
            result.pose = inputManager.GetPoseComponentForProfile(
                hand, ComponentFromBindingPath(poseBindingPath), poseProfilePath);
            if (space->GetSession()->HasTrackingConnection())
            {
                result.velocity = inputManager.GetPoseVelocityForProfile(
                    hand, ComponentFromBindingPath(poseBindingPath), poseProfilePath);
            }
        }
        else
        {
            InputManager::Hand hand = HandFromPath(space->GetSubactionPath());
            result.pose = inputManager.GetControllerPose(hand);
        }
    }

    // Apply the space's offset pose
    const XrPosef& offset = space->GetPoseInSpace();
    glm::quat worldRot = ToGlm(result.pose.orientation);
    glm::vec3 worldPos = ToGlm(result.pose.position);
    glm::quat offsetRot = ToGlm(offset.orientation);
    glm::vec3 offsetPos = ToGlm(offset.position);

    glm::quat finalRot = worldRot * offsetRot;
    glm::vec3 finalPos = worldPos + worldRot * offsetPos;

    result.velocity = oxrsys::space_velocity::AtOffset(result.velocity, worldRot * offsetPos);
    result.pose.orientation = ToXr(finalRot);
    result.pose.position = ToXr(finalPos);
    return result;
}

static void LocateRelativePose(const LocatedWorldPose& thisPose, const LocatedWorldPose& basePose,
                               XrSpaceLocation* location)
{
    // Compute relative pose: this relative to base
    glm::quat baseRotInv = glm::inverse(ToGlm(basePose.pose.orientation));
    glm::vec3 basePos = ToGlm(basePose.pose.position);
    glm::vec3 thisPos = ToGlm(thisPose.pose.position);
    glm::quat thisRot = ToGlm(thisPose.pose.orientation);

    glm::quat relRot = baseRotInv * thisRot;
    glm::vec3 relPos = baseRotInv * (thisPos - basePos);

    location->type = XR_TYPE_SPACE_LOCATION;
    location->locationFlags = (thisPose.active && basePose.active)
        ? XR_SPACE_LOCATION_ORIENTATION_VALID_BIT | XR_SPACE_LOCATION_POSITION_VALID_BIT |
              XR_SPACE_LOCATION_ORIENTATION_TRACKED_BIT | XR_SPACE_LOCATION_POSITION_TRACKED_BIT
        : 0;
    location->pose.orientation = ToXr(relRot);
    location->pose.position = ToXr(relPos);

    if (XrSpaceVelocity* velocity = FindSpaceVelocity(location->next))
    {
        XrSpaceVelocity relativeVelocity = {XR_TYPE_SPACE_VELOCITY};
        if (thisPose.active && basePose.active)
        {
            relativeVelocity = oxrsys::space_velocity::Relative(
                thisPose.velocity, basePose.velocity, ToGlm(basePose.pose.orientation), thisPos - basePos);
        }
        velocity->velocityFlags = relativeVelocity.velocityFlags;
        velocity->linearVelocity = relativeVelocity.linearVelocity;
        velocity->angularVelocity = relativeVelocity.angularVelocity;
    }
}

XrResult Space::LocateSpace(Space* baseSpace, XrTime time, XrSpaceLocation* location)
{
    if (location == nullptr || baseSpace == nullptr)
    {
        return XR_ERROR_VALIDATION_FAILURE;
    }
    if (time <= 0)
    {
        return XR_ERROR_TIME_INVALID;
    }
    if (baseSpace->GetSession() != session_)
    {
        return XR_ERROR_HANDLE_INVALID;
    }

    const InputManager& inputManager = session_->GetInputManager();

    LocatedWorldPose thisPose = GetWorldPose(this, inputManager);
    LocatedWorldPose basePose = baseSpace == this ? thisPose : GetWorldPose(baseSpace, inputManager);
    if (type_ == Type::Reference && baseSpace->GetType() == Type::Reference &&
        referenceSpaceType_ == baseSpace->GetReferenceSpaceType())
    {
        // Two spaces of one reference space type move together (VIEW spaces with the head), so their
        // relative velocity is known and zero even while that motion is not measured, as without a
        // tracking connection.
        XrSpaceVelocity atRest = {XR_TYPE_SPACE_VELOCITY};
        atRest.velocityFlags = XR_SPACE_VELOCITY_LINEAR_VALID_BIT | XR_SPACE_VELOCITY_ANGULAR_VALID_BIT;
        thisPose.velocity = atRest;
        basePose.velocity = atRest;
    }
    LocateRelativePose(thisPose, basePose, location);

    return XR_SUCCESS;
}

XrSpaceLocation Space::LocateWorldPose(const XrPosef& pose) const
{
    LocatedWorldPose thisPose = {pose};
    LocatedWorldPose basePose = GetWorldPose(this, session_->GetInputManager());
    XrSpaceLocation location = {XR_TYPE_SPACE_LOCATION};
    LocateRelativePose(thisPose, basePose, &location);
    return location;
}

bool Space::TryGetWorldPose(XrPosef& pose) const
{
    const LocatedWorldPose located = GetWorldPose(this, session_->GetInputManager());
    pose = located.pose;
    return located.active;
}

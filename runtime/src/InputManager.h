// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <openxr/openxr.h>
#include <glm/glm.hpp>
#include <glm/gtc/quaternion.hpp>
#include <array>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include <Protocol.h>

class TrackingReceiver;

class InputManager
{
public:
    enum class InputMode
    {
        Controller,
        HandTracking,
    };

    enum class Hand : int
    {
        Left = 0,
        Right = 1,
    };

    struct StreamingHandState
    {
        bool active = false;
        bool hasJointOrientations = false;
        uint32_t validJointMask = 0;
        std::array<glm::vec4, oxr::protocol::HAND_JOINT_COUNT> joints = {};
        std::array<glm::quat, oxr::protocol::HAND_JOINT_COUNT> orientations = [] {
            std::array<glm::quat, oxr::protocol::HAND_JOINT_COUNT> values{};
            values.fill(glm::quat(1.0f, 0.0f, 0.0f, 0.0f));
            return values;
        }();
    };

    InputManager();

    // Set the tracking receiver to read poses from (streaming client)
    void SetTrackingReceiver(TrackingReceiver* receiver);
    bool IsStreaming() const
    {
        std::lock_guard<std::recursive_mutex> lock(stateMutex_);
        return trackingReceiver_ != nullptr;
    }

    // Per-frame update
    void Update(float deltaTime);

    // Head pose
    XrPosef GetHeadPose() const;
    XrSpaceVelocity GetHeadVelocity() const;
    void GetEyeViews(XrView* views, uint32_t viewCount) const;
    bool GetStageBounds(XrExtent2Df& bounds) const;

    // World-origin pose for a reference space type (STAGE/LOCAL/LOCAL_FLOOR).
    // The incoming client head pose is STAGE (physical-floor) relative, so STAGE is
    // the identity origin. LOCAL is anchored to the HMD pose captured at session
    // start (yaw-only, gravity-aligned); LOCAL_FLOOR shares LOCAL's x/z + yaw but
    // sits at floor height. See Space::GetWorldPose.
    XrPosef GetReferenceSpacePose(XrReferenceSpaceType referenceSpaceType) const;

    // Re-anchor the LOCAL reference to the current head pose (recenter).
    void RecenterLocalReference();
    uint64_t GetLocalReferenceGeneration() const
    {
        std::lock_guard<std::recursive_mutex> lock(stateMutex_);
        return localReferenceGeneration_;
    }

    // Controller poses (world space)
    XrPosef GetControllerPose(Hand hand) const;
    XrPosef GetControllerAimPose(Hand hand) const;

    // Hand tracking joints (26 joints, world space relative to baseSpace)
    void GetHandJointLocations(Hand hand, XrHandJointLocationEXT* joints, uint32_t jointCount) const;

    // Button states
    float GetGrabValue(Hand hand) const;
    bool GetMenuClick() const;
    float GetTriggerValue(Hand hand) const;
    XrVector2f GetThumbstickValue(Hand hand) const;
    bool GetButtonClick(Hand hand, const std::string& componentPath) const;
    bool IsInputDeviceActive(Hand hand) const;
    bool IsControllerTrackingActive(Hand hand) const;
    bool IsHandTrackingActive(Hand hand) const;
    std::string GetCurrentInteractionProfile(Hand hand) const;
    std::vector<std::string> GetCurrentInteractionProfileCandidates(Hand hand) const;
    std::vector<std::string> GetActiveInteractionProfiles(Hand hand) const;
    bool GetBooleanComponent(Hand hand, const std::string& componentPath) const;
    float GetFloatComponent(Hand hand, const std::string& componentPath) const;
    XrVector2f GetVector2fComponent(Hand hand, const std::string& componentPath) const;
    XrPosef GetPoseComponent(Hand hand, const std::string& componentPath) const;
    bool GetFrameControllerComponent(Hand hand, const std::string& componentPath) const;
    bool GetBooleanComponentForProfile(Hand hand, const std::string& componentPath,
                                       const std::string& profilePath) const;
    float GetFloatComponentForProfile(Hand hand, const std::string& componentPath,
                                      const std::string& profilePath) const;
    XrVector2f GetVector2fComponentForProfile(Hand hand, const std::string& componentPath,
                                              const std::string& profilePath) const;
    XrPosef GetPoseComponentForProfile(Hand hand, const std::string& componentPath,
                                       const std::string& profilePath) const;
    XrSpaceVelocity GetPoseVelocityForProfile(Hand hand, const std::string& componentPath,
                                             const std::string& profilePath) const;
    void SetStreamingClientName(const std::string& clientName);
    // OXRSYS_FRAME_XBOX (read at construction); see ApplyFrameXboxLayout.
    void SetFrameXboxLayout(bool on)
    {
        std::lock_guard<std::recursive_mutex> lock(stateMutex_);
        frameXboxLayout_ = on;
    }
    static void ApplyFrameXboxLayout(uint32_t& buttons, float& leftGrip, float& rightGrip);

    // Conformance automation overrides
    void SetAutomationInteractionProfile(Hand hand, const std::string& interactionProfile, bool isActive);
    void SetAutomationBoolean(Hand hand, const std::string& componentPath, bool state);
    void SetAutomationFloat(Hand hand, const std::string& componentPath, float state);
    void SetAutomationVector2f(Hand hand, const std::string& componentPath, XrVector2f state);
    void SetAutomationPose(Hand hand, const std::string& componentPath, const XrPosef& pose);

    // Mode
    InputMode GetInputMode() const
    {
        std::lock_guard<std::recursive_mutex> lock(stateMutex_);
        return mode_;
    }

private:
    mutable std::recursive_mutex stateMutex_;
    bool frameXboxLayout_ = false;
    struct AutomationHandState
    {
        bool hasExplicitActivity = false;
        bool isActive = false;
        std::string interactionProfile;
        std::unordered_map<std::string, bool> boolStates;
        std::unordered_map<std::string, float> floatStates;
        std::unordered_map<std::string, XrVector2f> vector2fStates;
        std::unordered_map<std::string, XrPosef> poseStates;
    };

    glm::quat GetHeadRotation() const;
    void UpdateFromStreaming();
    const AutomationHandState& GetAutomationState(Hand hand) const;
    AutomationHandState& GetAutomationState(Hand hand);
    void GenerateHandJoints(Hand hand, const glm::vec3& palmPos, const glm::quat& palmRot,
                             XrHandJointLocationEXT* joints, uint32_t jointCount) const;
    XrPosef GetTrackedHandPose(Hand hand, const std::string& componentPath) const;
    float GetTrackedPinchValue(Hand hand) const;
    float GetTrackedGraspValue(Hand hand) const;

    TrackingReceiver* trackingReceiver_ = nullptr;

    // Head state (quaternion from streaming client)
    // LOCAL reference space anchor, captured from the first streamed head pose
    // (and on recenter). Position is the HMD position at capture; orientation is
    // the yaw-only (gravity-aligned) component of the head orientation at capture.
    bool localReferenceCaptured_ = false;
    uint64_t localReferenceGeneration_ = 0;
    glm::vec3 localReferencePosition_ = {0.0f, 0.0f, 0.0f};
    glm::quat localReferenceYaw_ = glm::quat(1.0f, 0.0f, 0.0f, 0.0f);

    glm::quat headQuat_ = glm::quat(1.0f, 0.0f, 0.0f, 0.0f); // w,x,y,z
    glm::quat leftControllerRot_ = glm::quat(1.0f, 0.0f, 0.0f, 0.0f);
    glm::quat rightControllerRot_ = glm::quat(1.0f, 0.0f, 0.0f, 0.0f);
    // Aim (pointer) pose — distinct from grip; zero quaternion means "not supplied" (fall back).
    glm::quat leftControllerAimRot_ = glm::quat(0.0f, 0.0f, 0.0f, 0.0f);
    glm::quat rightControllerAimRot_ = glm::quat(0.0f, 0.0f, 0.0f, 0.0f);
    glm::vec3 headPosition_ = {0.0f, 1.6f, 0.0f};

    // Streaming controller state
    float leftTrigger_ = 0.0f;
    float rightTrigger_ = 0.0f;
    float leftGripValue_ = 0.0f;
    float rightGripValue_ = 0.0f;
    XrVector2f leftThumbstick_ = {0.0f, 0.0f};
    XrVector2f rightThumbstick_ = {0.0f, 0.0f};
    uint32_t buttonState_ = 0;
    uint32_t loggedInputSignature_ = 0;
    // From the client's packet (Protocol.h ControllerProfile): which controller its own runtime bound, and
    // the touch bits that go with it. Zero from a client that does not say.
    uint32_t controllerProfile_ = 0;
    uint32_t touchState_ = 0;
    // The buttons and grips as the client sent them, before OXRSYS_FRAME_XBOX: the Frame profile's own bindings
    // read these, so the Xbox layout reaches Touch bindings only.
    uint32_t frameButtonState_ = 0;
    std::array<float, 2> frameGripValue_ = {0.0f, 0.0f};
    std::array<bool, 2> streamingControllerActive_ = {false, false};
    std::string streamingClientName_;
    std::string streamingControllerProfile_;

    // Controller positions (world space offsets)
    glm::vec3 leftControllerPos_ = {-0.2f, 1.3f, -0.4f};
    glm::vec3 rightControllerPos_ = {0.2f, 1.3f, -0.4f};
    glm::vec3 leftControllerAimPos_ = {-0.2f, 1.3f, -0.4f};
    glm::vec3 rightControllerAimPos_ = {0.2f, 1.3f, -0.4f};

    // Button states
    bool leftGrab_ = false;
    bool rightGrab_ = false;
    bool menuClick_ = false;

    InputMode mode_ = InputMode::Controller;
    AutomationHandState automationHands_[2];
    StreamingHandState streamingHands_[2];

    // Streaming eye data (received from headset)
    float streamingIpd_ = 0.0f;         // 0 = use default
    float streamingFov_[4] = {};         // left, right, up, down (radians), 0 = use default

    static constexpr float DefaultIpd = 0.063f;
    static constexpr float DefaultFovAngle = 1.7453f; // ~100 degrees
};

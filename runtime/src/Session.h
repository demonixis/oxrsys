// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <openxr/openxr.h>
#include "GraphicsTypes.h"
#include "PacingThreadPolicy.h"
#include "RuntimePlatform.h"
#include <memory>
#include <vector>
#include <chrono>
#include <cmath>
#include <atomic>
#include <cstdint>
#include <ctime>
#include <mutex>
#include <optional>
#include <shared_mutex>
#include <string>

class Instance;
class Swapchain;
class Space;
class InputManager;
class StreamingBackend;

class Session
{
public:
    // Metal session
    Session(Instance* instance, void* metalDevice, void* metalCommandQueue = nullptr);

    // Vulkan session (metalDevice for Renderer, Vulkan handles for swapchains)
    Session(Instance* instance, const GraphicsContext& graphicsContext);
    ~Session();

    uint64_t GetHandle() const
    {
        return handle_;
    }

    Instance* GetInstance() const
    {
        return instance_;
    }

    void* GetMetalDevice() const
    {
        return graphicsContext_.metalDevice;
    }

    // Session lifecycle
    XrResult BeginSession(const XrSessionBeginInfo* beginInfo);
    XrResult EndSession();
    XrResult RequestExitSession();

    // Frame loop
    XrResult WaitFrame(const XrFrameWaitInfo* frameWaitInfo, XrFrameState* frameState);
    XrResult BeginFrame(const XrFrameBeginInfo* frameBeginInfo);
    XrResult EndFrame(const XrFrameEndInfo* frameEndInfo);

    // Views
    XrResult LocateViews(const XrViewLocateInfo* viewLocateInfo, XrViewState* viewState,
                          uint32_t viewCapacityInput, uint32_t* viewCountOutput, XrView* views);

    // Swapchain management
    XrResult CreateSwapchain(const XrSwapchainCreateInfo* createInfo, XrSwapchain* swapchain);
    XrResult DestroySwapchain(Swapchain* swapchain);

    // Space management
    XrResult CreateReferenceSpace(const XrReferenceSpaceCreateInfo* createInfo, XrSpace* space);
    XrResult CreateActionSpace(XrAction action, XrPath subactionPath, const XrPosef& poseInSpace, XrSpace* space);
    XrResult DestroySpace(Space* space);
    XrResult GetStageBounds(XrExtent2Df* bounds);
    bool HasTrackingConnection() const;
    // hand: 0 = left, 1 = right. Amplitude 0 stops the hand's vibration.
    void SendHaptics(uint8_t hand, float amplitude, float durationMs, float frequency);

    // Input manager access
    InputManager& GetInputManager()
    {
        return *inputManager_;
    }
    const InputManager& GetInputManager() const
    {
        return *inputManager_;
    }

    XrSessionState GetState() const
    {
        return state_;
    }

    bool IsRunning() const
    {
        return running_;
    }

    bool IsExiting() const
    {
        return exitRequested_;
    }

    XrTime GetCurrentTime() const;
    // XR_KHR_convert_timespec_time helpers. CLOCK_MONOTONIC is captured at the
    // same instant startTime_ is set (monoStartNs_), so XrTime == mono_ns -
    // monoStartNs_ and the mapping is a pure offset consistent with GetCurrentTime().
    // Both return XR_ERROR_TIME_INVALID for times that are not a positive XrTime.
    XrResult TimespecToXrTime(const struct timespec& ts, XrTime& time) const;
    XrResult XrTimeToTimespec(XrTime time, struct timespec& ts) const;
    void BeginDebugUtilsLabelRegion(const XrDebugUtilsLabelEXT& labelInfo);
    void EndDebugUtilsLabelRegion();
    void InsertDebugUtilsLabel(const XrDebugUtilsLabelEXT& labelInfo);
    void GetDebugUtilsLabels(std::vector<XrDebugUtilsLabelEXT>& labels, std::vector<std::string>& labelNames) const;
    XrResult Shutdown();

    // Derives the world-space cyclopean head pose from submitted projection views
    // (expressed in the projection layer's space) and that space's world pose.
    // Returns false if inputs are missing or non-finite.
    static bool DeriveRenderHeadPose(const XrPosef& spaceWorldPose,
                                     const XrCompositionLayerProjectionView* views,
                                     uint32_t viewCount,
                                     XrPosef& outHeadPose)
    {
        if (views == nullptr || viewCount == 0)
        {
            return false;
        }

        auto isFiniteVec3 = [](const XrVector3f& v) {
            return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z);
        };
        auto normalizeQuat = [](const XrQuaternionf& q, XrQuaternionf& out) {
            if (!std::isfinite(q.x) || !std::isfinite(q.y) ||
                !std::isfinite(q.z) || !std::isfinite(q.w))
            {
                return false;
            }
            const float lenSq = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
            if (!(lenSq > 0.0f) || !std::isfinite(lenSq))
            {
                return false;
            }
            const float invLen = 1.0f / std::sqrt(lenSq);
            out = {q.x * invLen, q.y * invLen, q.z * invLen, q.w * invLen};
            return true;
        };

        XrQuaternionf spaceRot = {};
        if (!isFiniteVec3(spaceWorldPose.position) ||
            !normalizeQuat(spaceWorldPose.orientation, spaceRot))
        {
            return false;
        }

        XrQuaternionf q0 = {};
        if (!isFiniteVec3(views[0].pose.position) ||
            !normalizeQuat(views[0].pose.orientation, q0))
        {
            return false;
        }

        XrVector3f localPos = views[0].pose.position;
        XrQuaternionf localRot = q0;

        if (viewCount >= 2)
        {
            XrQuaternionf q1 = {};
            if (!isFiniteVec3(views[1].pose.position) ||
                !normalizeQuat(views[1].pose.orientation, q1))
            {
                return false;
            }

            localPos = {
                0.5f * (views[0].pose.position.x + views[1].pose.position.x),
                0.5f * (views[0].pose.position.y + views[1].pose.position.y),
                0.5f * (views[0].pose.position.z + views[1].pose.position.z),
            };

            // For two unit quaternions with dot(q0, q1) >= 0, slerp(q0, q1, 0.5) is
            // identically normalize(q0 + q1), avoiding any small-angle singularity.
            const float dot = q0.x * q1.x + q0.y * q1.y + q0.z * q1.z + q0.w * q1.w;
            if (dot < 0.0f)
            {
                q1 = {-q1.x, -q1.y, -q1.z, -q1.w};
            }
            const XrQuaternionf sum = {
                q0.x + q1.x,
                q0.y + q1.y,
                q0.z + q1.z,
                q0.w + q1.w,
            };
            if (!normalizeQuat(sum, localRot))
            {
                return false;
            }
        }

        // Transform the cyclopean pose from the projection layer's space into world space:
        // worldRot = spaceRot * localRot, worldPos = spacePos + spaceRot * localPos.
        const XrQuaternionf rawWorldRot = {
            spaceRot.w * localRot.x + spaceRot.x * localRot.w +
                spaceRot.y * localRot.z - spaceRot.z * localRot.y,
            spaceRot.w * localRot.y - spaceRot.x * localRot.z +
                spaceRot.y * localRot.w + spaceRot.z * localRot.x,
            spaceRot.w * localRot.z + spaceRot.x * localRot.y -
                spaceRot.y * localRot.x + spaceRot.z * localRot.w,
            spaceRot.w * localRot.w - spaceRot.x * localRot.x -
                spaceRot.y * localRot.y - spaceRot.z * localRot.z,
        };
        XrQuaternionf worldRot = {};
        if (!normalizeQuat(rawWorldRot, worldRot))
        {
            return false;
        }

        const float tx = 2.0f * (spaceRot.y * localPos.z - spaceRot.z * localPos.y);
        const float ty = 2.0f * (spaceRot.z * localPos.x - spaceRot.x * localPos.z);
        const float tz = 2.0f * (spaceRot.x * localPos.y - spaceRot.y * localPos.x);
        const XrVector3f worldPos = {
            spaceWorldPose.position.x + localPos.x + spaceRot.w * tx +
                (spaceRot.y * tz - spaceRot.z * ty),
            spaceWorldPose.position.y + localPos.y + spaceRot.w * ty +
                (spaceRot.z * tx - spaceRot.x * tz),
            spaceWorldPose.position.z + localPos.z + spaceRot.w * tz +
                (spaceRot.x * ty - spaceRot.y * tx),
        };
        if (!isFiniteVec3(worldPos))
        {
            return false;
        }

        outHeadPose.orientation = worldRot;
        outHeadPose.position = worldPos;
        return true;
    }

private:
    struct DebugUtilsLabelState
    {
        std::string labelName;
    };

    void TransitionState(XrSessionState newState);
    void EmitLocalReferenceSpaceChangeIfNeeded(XrTime changeTime);
    void AdvanceSessionStateAfterFrameSubmission();
    void DelayFrameTransitionForTest() const;
    bool IsFrameLoopRunningState() const;
    bool OwnsSwapchain(const Swapchain* swapchain) const;
    XrResult ValidateSwapchainSubImage(const XrSwapchainSubImage& subImage) const;
    XrResult ValidateProjectionLayer(const XrCompositionLayerProjection& layer,
                                     FrameSource& frameSource,
                                     std::optional<XrPosef>* renderHeadPose = nullptr) const;
    XrResult ValidateQuadLayer(const XrCompositionLayerQuad& layer) const;
    XrResult ValidateCylinderLayer(const XrCompositionLayerCylinderKHR& layer) const;
    // Turns the quad and cylinder layers submitted after the projection layer
    // into overlays drawn into each eye before encode. Never fails the frame:
    // an overlay that cannot be placed this frame is skipped.
    void AppendOverlayLayers(const XrFrameEndInfo& frameEndInfo, uint32_t projectionLayerIndex,
                             FrameSource& frameSource) const;

    uint64_t handle_ = 0;
    Instance* instance_;
    GraphicsContext graphicsContext_ = {};

    XrSessionState state_ = XR_SESSION_STATE_IDLE;
    bool running_ = false;
    bool exitRequested_ = false;
    bool frameBegun_ = false;
    uint32_t waitedFrameCount_ = 0;
    mutable std::mutex frameStateMutex_;
    // Serializes session-state transitions driven by the frame loop with those driven by
    // xrRequestExitSession. Lock order: stateTransitionMutex_ before frameStateMutex_.
    std::mutex stateTransitionMutex_;
    int endFrameAdvanceDelayUs_ = 0; // test seam, see Session constructor
    int sendHapticsDelayUs_ = 0; // test seam, see Session constructor
    mutable std::mutex debugUtilsMutex_;
    std::mutex stageBoundsMutex_;
    XrExtent2Df stageBounds_ = {};
    bool stageBoundsAvailable_ = false;
    std::mutex localReferenceEventMutex_;
    uint64_t lastLocalReferenceGeneration_ = 0;

    std::unique_ptr<InputManager> inputManager_;
    std::unique_ptr<StreamingBackend> streamingServer_;
    // Frame, space and haptics calls hold this shared for their short, non-blocking use of
    // streamingServer_. EndSession and Shutdown hold it exclusively only to take the server out,
    // then stop and destroy it on their own thread, so no frame call ever waits on Stop().
    mutable std::shared_mutex streamingServerMutex_;
    std::shared_ptr<std::atomic_bool> streamingSnapshotDemand_ =
        std::make_shared<std::atomic_bool>(false);

    // Fallback head pose from the most recent xrLocateViews, used only if EndFrame
    // cannot derive a world head pose from the submitted projection layer.
    mutable std::mutex renderPoseMutex_;
    XrPosef lastRenderHeadPose_ = {{0, 0, 0, 1}, {0, 0, 0}};
    bool lastRenderHasPose_ = false;
    std::vector<std::unique_ptr<Swapchain>> swapchains_;
    mutable std::mutex swapchainsMutex_;
    std::mutex shutdownMutex_;
    std::atomic_bool teardownStarted_{false};
    std::vector<std::unique_ptr<Space>> spaces_;

    std::chrono::steady_clock::time_point startTime_;
    // CLOCK_MONOTONIC nanoseconds sampled at the same instant as startTime_.
    int64_t monoStartNs_ = 0;
    std::chrono::steady_clock::time_point lastFrameTime_;

    // Self-correcting absolute-deadline frame-pacing grid (see WaitFrame). Anchors
    // each frame to a fixed cadence at the negotiated display period so sleep
    // overshoot does not accumulate into phase drift / a slow beat against the panel.
    std::chrono::steady_clock::time_point nextFrameDeadline_{};
    std::chrono::nanoseconds pacingPeriod_{0};

    // pacing_thread = "realtime": the app thread WaitFrame promoted, and its policy from before.
    oxrsys::pacing_thread::Promoted pacingThread_;
    oxrsys::runtime_platform::SavedThreadPolicy pacingThreadSaved_;
    std::mutex pacingThreadMutex_;
    void UpdatePacingThread(std::chrono::nanoseconds framePeriod);
    void RestorePacingThreadLocked();

    std::vector<DebugUtilsLabelState> debugUtilsLabelRegions_;
    std::optional<DebugUtilsLabelState> debugUtilsInsertedLabel_;

    // Streaming state
    bool streamingStarted_ = false;
    void StartStreamingIfNeeded();
    // Caller holds streamingServerMutex_ shared.
    void CheckStreamingConnection();
};

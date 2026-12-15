// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "GraphicsTypes.h"
#include <Protocol.h>
#include <chrono>
#include <string>

class TrackingReceiver;

// One backend owns the headset for the lifetime of a running XR session.
class StreamingBackend
{
public:
    virtual ~StreamingBackend() = default;
    virtual void SetGraphicsContext(const GraphicsContext& graphicsContext) = 0;
    virtual bool Start(uint32_t renderWidth, uint32_t renderHeight, uint32_t refreshRateHz) = 0;
    virtual bool Stop(std::chrono::nanoseconds timeout = std::chrono::milliseconds(500)) = 0;
    virtual bool IsClientConnected() const = 0;
    virtual uint32_t GetTargetRefreshRateHz() const = 0;
    virtual std::string GetClientName() const = 0;
    virtual TrackingReceiver* GetTrackingReceiver() = 0;
    virtual bool SendHaptics(const oxr::protocol::HapticsCommand& command) = 0;
    virtual void SendFrame(FrameSource frameSource, const float* renderHeadOrientation = nullptr,
                           const float* renderHeadPosition = nullptr) = 0;
};

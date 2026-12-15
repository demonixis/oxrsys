// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "StreamingBackend.h"
#include "StreamingFrameQueue.h"
#include "TrackingReceiver.h"
#include "VideoEncoder.h"

#include <array>
#include <condition_variable>
#include <optional>

namespace qb
{
class Session;
}

namespace oxrsys::link
{

class UsbTransport;
class LinkUsbSession;
class LinkHomeBridge;
struct HomeTracking;

class LinkServer final : public StreamingBackend
{
public:
    enum class Role { Direct, Home, Game };
    explicit LinkServer(Role role = Role::Direct, std::string homePath = {});
    ~LinkServer() override;
    bool IsGameActive() const { return gameActive_.load(); }
    void SetGraphicsContext(const GraphicsContext& graphicsContext) override { graphicsContext_ = graphicsContext; }
    bool Start(uint32_t renderWidth, uint32_t renderHeight, uint32_t refreshRateHz) override;
    bool Stop(std::chrono::nanoseconds timeout = std::chrono::milliseconds(500)) override;
    bool IsClientConnected() const override { return connected_.load(); }
    uint32_t GetTargetRefreshRateHz() const override { return refreshHz_.load(); }
    std::string GetClientName() const override;
    TrackingReceiver* GetTrackingReceiver() override { return &tracking_; }
    bool SendHaptics(const oxr::protocol::HapticsCommand& command) override;
    void SendFrame(FrameSource frameSource, const float* renderHeadOrientation = nullptr,
                   const float* renderHeadPosition = nullptr) override;

private:
    struct PendingPicture;
    void UsbLoop();
    void ClientLoop();
    void SetGameActive(bool active);
    bool DeliverGuest(qb::Session& session, const HomeTracking& stream);
    bool Serve(UsbTransport& usb, LinkUsbSession& control);
    bool Connect(const qb::Session& session, bool legacyPose, HomeTracking& stream);
    void StartEncoder(const HomeTracking& stream);
    void Disconnect();
    void EncodeLoop(uint16_t codec, size_t limit, bool legacy, uint32_t width, uint32_t height);
    bool Deliver(qb::Session* session, uint16_t codec);

    const Role role_;
    const std::string homePath_;
    std::unique_ptr<LinkHomeBridge> bridge_;
    std::atomic<bool> gameActive_{false};
    int64_t lastGuestFrame_ = 0;
    GraphicsContext graphicsContext_;
    uint32_t renderWidth_ = 0;
    uint32_t renderHeight_ = 0;
    std::atomic<uint32_t> refreshHz_{72};
    std::atomic<bool> running_{false};
    std::atomic<bool> connected_{false};
    std::atomic<bool> encoderFailed_{false};
    std::thread usbThread_;
    std::thread encodeThread_;
    TrackingReceiver tracking_; // Packet injection only. Never opens a socket.
    StreamingFrameQueue frames_;
    VideoEncoder encoder_;

    mutable std::mutex mutex_;
    std::condition_variable encoderReady_;
    std::string clientName_;
    std::array<std::optional<oxr::protocol::HapticsCommand>, 2> haptics_;
    std::shared_ptr<PendingPicture> pending_;
    int64_t lastSwitch_ = 0;
    bool needKeyframe_ = true;
    bool reduceSize_ = false;
};

} // namespace oxrsys::link

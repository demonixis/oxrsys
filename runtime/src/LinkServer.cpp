// SPDX-License-Identifier: MPL-2.0

#include "LinkServer.h"
#include "LinkHomeBridge.h"
#include "LinkProtocol.h"
#include "LinkTracking.h"
#include "LinkUsbTransport.h"
#include "LinkUsbSession.h"
#include "Config.h"
#include "RuntimePlatform.h"
#include "RuntimeStatus.h"

#include <spdlog/spdlog.h>
#include <algorithm>
#include <cmath>
#include <utility>

namespace oxrsys::link
{
namespace
{
using namespace std::chrono_literals;

int64_t NowNs()
{
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

bool Flush(qb::Session& session, UsbTransport& usb, std::span<const uint8_t> ping = {})
{
    for (auto& messages : session.take_outgoing())
    {
        for (auto& message : messages)
        {
            if (!ping.empty())
                MatchClockReply(ping, message);
            if (!ConfigureSingleSlice(message))
            {
                RuntimeStatus::SetLastError("Unsupported Quest Link video configuration");
                return false;
            }
        }
        const auto transfer = qb::pack_transfer(messages);
        if (transfer.size() > 128 * 1024 || !usb.Write(transfer.data(), transfer.size(), 30))
        {
            spdlog::warn("Quest Link: failed to write {} bytes during {}", transfer.size(),
                         qb::state_name(session.state()));
            return false;
        }
    }
    return true;
}

void ApplyHaptics(qb::Session& session, const HomeHaptics& commands)
{
    for (const auto& command : commands)
    {
        if (command)
        {
            const auto duration = std::clamp(command->durationMs, 0.0f, 60'000.0f);
            session.haptic(command->hand, command->amplitude, uint64_t(duration * 1e6));
        }
    }
}

bool Submit(qb::Session& session, const Picture& picture)
{
    const qb::SliceData slice{picture.parameters, picture.video};
    return session.submit_frame(std::span(&slice, 1), picture.options) == qb::Session::Submit::Ok;
}
} // namespace

// Only the encoder callbacks write the picture. The USB thread consumes it
// after completion. No callback owns the server, waits on USB or writes status.
struct LinkServer::PendingPicture
{
    Picture picture;
    std::atomic<bool> ready{false};
    bool dropped = false;
};

LinkServer::LinkServer(Role role, std::string homePath) : role_(role), homePath_(std::move(homePath)) {}

LinkServer::~LinkServer()
{
    if (!Stop())
        std::terminate();
}

bool LinkServer::Start(uint32_t renderWidth, uint32_t renderHeight, uint32_t)
{
    if (!renderWidth || !renderHeight || running_.exchange(true))
        return false;
    renderWidth_ = renderWidth;
    renderHeight_ = renderHeight;
    if (role_ != Role::Direct)
        bridge_ = std::make_unique<LinkHomeBridge>();
    if (role_ == Role::Home)
    {
        if (!bridge_->Listen(homePath_))
        {
            running_.store(false);
            spdlog::error("Quest Link: could not open the private Home socket");
            return false;
        }
    }
    else if (role_ == Role::Game)
    {
        // Home owns the cable. A game must never compete for the interface,
        // even while the helper is starting or the headset is unplugged.
        usbThread_ = std::thread(&LinkServer::ClientLoop, this);
        return true;
    }
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetWaitingForClient(true);
    RuntimeStatus::SetLinkPhase("waiting_usb");
    RuntimeStatus::SetPeerToPeerLink("off");
    RuntimeStatus::SetLastError("");
    RuntimeStatus::SetLastRefusedClient("");
    RuntimeStatus::SetLastDisconnectReason("");
    spdlog::info("Quest Link: waiting for wired XRSP, OXRSys network listeners disabled");
    usbThread_ = std::thread(&LinkServer::UsbLoop, this);
    return true;
}

bool LinkServer::Stop(std::chrono::nanoseconds timeout)
{
    running_.store(false);
    if (usbThread_.joinable())
    {
        usbThread_.join();
        bridge_.reset();
        if (role_ != Role::Game)
        {
            RuntimeStatus::SetIdle();
            RuntimeStatus::SetWaitingForClient(false);
        }
    }
    return encoder_.Shutdown(timeout);
}

std::string LinkServer::GetClientName() const
{
    std::lock_guard lock(mutex_);
    return clientName_;
}

bool LinkServer::SendHaptics(const oxr::protocol::HapticsCommand& command)
{
    if (command.hand >= haptics_.size() || !std::isfinite(command.amplitude) ||
        !std::isfinite(command.durationMs) || !std::isfinite(command.frequency))
        return false;
    std::lock_guard lock(mutex_);
    if (!connected_.load())
        return false;
    haptics_[command.hand] = command;
    return true;
}

void LinkServer::SendFrame(FrameSource frameSource, const float* renderHeadOrientation,
                           const float* renderHeadPosition)
{
    if (!connected_.load() || gameActive_.load() || !frameSource.IsStereoValid())
        return;
    StreamingFrame frame;
    frame.timestampNs = NowNs();
    frame.source = std::move(frameSource);
    if (renderHeadOrientation && renderHeadPosition)
    {
        std::copy_n(renderHeadOrientation, 4, frame.headOrientation);
        std::copy_n(renderHeadPosition, 3, frame.headPosition);
        frame.hasPose = true;
    }
    // Order admission against Disconnect so a late submit cannot repopulate
    // an already cleared queue. No USB I/O or encoder work holds this lock.
    std::lock_guard lock(mutex_);
    if (connected_.load() && !gameActive_.load())
        frames_.PushLatest(std::move(frame));
}

void LinkServer::UsbLoop()
{
    oxrsys::runtime_platform::SetCurrentThreadTimeSensitive();
    UsbTransport usb;
    LinkUsbSession control;
    while (running_.load())
    {
        if (usb.Open())
        {
            try
            {
                if (!Serve(usb, control) && running_.load())
                    RuntimeStatus::SetLastDisconnectReason("Quest Link USB session ended");
            }
            catch (const std::exception& error)
            {
                // A protocol library exception must not escape into the XR application.
                spdlog::warn("Quest Link: protocol error: {}", error.what());
                RuntimeStatus::SetLastError("Could not process the Quest Link USB session");
            }
            control.Close();
            usb.Close();
            Disconnect();
            if (running_.load())
                RuntimeStatus::SetLinkPhase("waiting_usb");
        }
        for (int i = 0; i < 10 && running_.load(); ++i)
            std::this_thread::sleep_for(25ms);
    }
}

bool LinkServer::Serve(UsbTransport& usb, LinkUsbSession& control)
{
    const auto config = Config::Get().GetValues();
    qb::SessionConfig options;
    options.refresh_hz = 72;
    options.prefer_hevc = config.videoCodec != "h264";
    qb::Session session(options, NowNs);
    session.start();
    qb::Reassembler receiver;
    qb::Bytes message;
    // The device finishes each transfer on a full 1 KiB packet. Larger
    // synchronous reads can wait forever for a short packet.
    std::array<uint8_t, qb::kTransferBlock> bytes;
    uint64_t headCount = 0;
    uint64_t inputCount = 0;
    int64_t lastInput = 0;
    int64_t lastTracking = 0;
    int64_t lastSample = 0;
    bool legacyPose = false;
    qb::DeviceInput legacyInput;
    HomeTracking stream;
    uint64_t writes = 0;
    bool sentVideo = false;
    using ControlState = LinkUsbSession::State;
    auto phase = session.state();
    spdlog::info("Quest Link: opened XRSP USB interface, waiting for headset");
    RuntimeStatus::SetLinkPhase("handshake");

    while (running_.load())
    {
        const int n = usb.Read(bytes.data(), bytes.size(), 2);
        if (n < 0)
        {
            spdlog::warn("Quest Link: USB read failed during {}", qb::state_name(session.state()));
            return false;
        }
        receiver.feed(std::span(bytes).first(n));
        while (receiver.next(message))
        {
            if (message[1] == LegacyPoseTopic)
            {
                if ((session.state() != qb::State::Setup && session.state() != qb::State::Streaming) ||
                    !AdaptLegacyPose(message, &legacyInput))
                    continue;
                if (!legacyPose)
                {
                    legacyPose = true;
                    spdlog::info("Quest Link: using legacy XRSP Pose tracking");
                }
            }
            else if (message[1] == qb::topic::kHeadPose)
                legacyPose = false;
            // No headset audio capture. The Link microphone topic can arrive
            // even when an application has not requested audio.
            if (message[1] != qb::topic::kAudio)
                session.on_message(message);
            if (message[1] == qb::topic::kControl && message.size() > qb::kHeaderSize &&
                message[qb::kHeaderSize] == qb::control::kClockPing && !Flush(session, usb, message))
                return false;
        }
        session.tick();
        if (session.state() == qb::State::Failed)
        {
            spdlog::warn("Quest Link: {}", session.error());
            RuntimeStatus::SetLastError("Quest Link handshake failed");
            return false;
        }
        if (encoderFailed_.load() || !Flush(session, usb))
            return false;

        if (phase != session.state())
        {
            phase = session.state();
            spdlog::info("Quest Link: XRSP {}", qb::state_name(phase));
            if (connected_.load() && phase != qb::State::Streaming)
                Disconnect();
            if (phase == qb::State::WaitLinkRequest)
            {
                RuntimeStatus::SetLastDisconnectReason("");
                RuntimeStatus::SetLastError("");
                RuntimeStatus::SetLinkPhase("ready");
                // The original Quest launches directly on XRSP. Newer Link
                // versions can require DISCO for discovery before launching.
                if (!session.device_info() || !IsOriginalQuest(session.device_info()->product))
                {
                    const auto size = LinkEncodeSize(renderWidth_, renderHeight_, config.resolutionScale);
                    control.Open(usb, LinkUsbSession::Goal::Basic, size.width, size.height);
                }
            }
            else
            {
                control.Close();
                RuntimeStatus::SetLinkPhase(phase == qb::State::WaitHello || phase == qb::State::Phase1
                                                ? "handshake" : "starting");
            }
        }

        // A v210 headset lists the host only after its DISCO control
        // session starts. Media readiness still requires real tracking.
        const auto previous = control.GetState();
        if (previous != ControlState::Closed)
        {
            const bool launching = control.LaunchRequested();
            const auto current = control.Poll(2);
            if (current == ControlState::Failed)
            {
                if (control.LaunchRequested())
                {
                    spdlog::warn("Quest Link: video did not start, closing the USB control session");
                    RuntimeStatus::SetLastError("Quest Link did not start video. Exit Link in the headset.");
                }
                control.Close();
                RuntimeStatus::SetLinkPhase(previous == ControlState::Waiting ? "ready" : "disco");
            }
            else if (!launching && control.LaunchRequested())
                RuntimeStatus::SetLinkPhase("disco_launching");
            else if (current != previous && current == ControlState::Negotiating)
                RuntimeStatus::SetLinkPhase("disco_pairing");
            else if (current != previous && current == ControlState::Confirmed && !launching)
            {
                spdlog::info("Quest Link: wired DISCO control session confirmed, video inactive");
                RuntimeStatus::SetLinkPhase("disco_connected");
            }
        }
        if (session.state() != qb::State::Streaming)
        {
            if (session.state() != qb::State::Setup)
                legacyPose = false;
            sentVideo = false;
            writes = 0;
            lastInput = 0;
            lastTracking = 0;
            lastSample = 0;
            continue;
        }
        if (!lastTracking)
            lastTracking = NowNs();
        // A live control channel can keep pinging even when tracking has stopped.
        // Do not leave an application using the last controller state forever.
        if (NowNs() - lastTracking > 2'000'000'000)
        {
            spdlog::warn("Quest Link: tracking timeout ({} parsed poses, {} written frames)", session.head_pose_count(), writes);
            RuntimeStatus::SetLastError("Quest Link stopped sending fresh tracking data");
            return false;
        }
        if (!session.quest_clock_offset_ns())
            continue;
        if (!connected_.load() && !Connect(session, legacyPose, stream))
            return false;
        if (bridge_)
            bridge_->Poll();

        // Both valid Pose2 and DeviceInput samples increment controller_count.
        const auto inputs = session.controller_count() - session.head_pose_count();
        if (inputs != inputCount)
        {
            inputCount = inputs;
            lastInput = NowNs();
        }
        if (headCount != session.head_pose_count())
        {
            headCount = session.head_pose_count();
            oxr::protocol::TrackingPacket packet;
            const bool fresh = lastInput && NowNs() - lastInput < 100'000'000;
            if (BuildTrackingPacket(session, packet, fresh, legacyPose ? &legacyInput : nullptr) &&
                packet.timestampNs > lastSample)
            {
                lastSample = packet.timestampNs;
                lastTracking = NowNs();
                tracking_.InjectPacket(reinterpret_cast<const uint8_t*>(&packet), sizeof(packet));
                if (bridge_ && bridge_->HasPeer())
                {
                    stream.packet = packet;
                    bridge_->SendTracking(stream);
                }
            }
        }

        const bool submitted = (bridge_ && DeliverGuest(session, stream)) ||
                               (!gameActive_.load() && Deliver(&session, session.codec()));
        if (!Flush(session, usb))
            return false;
        if (submitted && ++writes % 720 == 0)
            spdlog::debug("Quest Link: {} frames sent, {} head poses", writes, session.head_pose_count());
        if (submitted && !sentVideo)
        {
            sentVideo = true;
            spdlog::info("Quest Link: first video frame written to USB");
            RuntimeStatus::SetLinkPhase("streaming");
        }
    }
    if (session.state() == qb::State::Streaming)
    {
        // Closing the USB interface alone leaves the original Quest showing
        // the last frame. End this stream while its control sequence is live.
        qb::Bytes body(40);
        body[0] = qb::control::kBye;
        body[1] = 0x8c;
        qb::wr16(body.data() + 2, 2);
        qb::wr32(body.data() + 4, 1);
        qb::wr32(body.data() + 12, 3); // One segment, three words.
        qb::wr16(body.data() + 20, 2); // Bye root with two zero data words.
        const auto bye = qb::encode_message(qb::kFlagsNormal, qb::topic::kControl, session.control_seq(), body);
        const auto transfer = qb::pack_transfer(std::span(&bye, 1));
        if (!usb.Write(transfer.data(), transfer.size(), 30))
            spdlog::debug("Quest Link: headset did not receive the end of stream");
        else
        {
            // The Quest can still have outstanding sensor transfers as its
            // activity pauses. Let those writes finish before closing USB.
            const auto deadline = std::chrono::steady_clock::now() + 400ms;
            auto quiet = std::chrono::steady_clock::now() + 120ms;
            while (std::chrono::steady_clock::now() < std::min(deadline, quiet))
            {
                const int n = usb.Read(bytes.data(), bytes.size(), 2);
                if (n < 0)
                    break;
                if (n > 0)
                    quiet = std::chrono::steady_clock::now() + 120ms;
            }
        }
    }
    return true;
}

bool LinkServer::Connect(const qb::Session& session, bool legacyPose, HomeTracking& stream)
{
    const auto& device = session.device_info();
    if (!device || session.refresh_hz() != 72 ||
        (!device->codecs.empty() && std::find(device->codecs.begin(), device->codecs.end(),
                                               session.codec()) == device->codecs.end()))
    {
        RuntimeStatus::SetLastError("Unsupported Quest Link display mode or codec");
        return false;
    }
    stream = {};
    stream.codec = session.codec();
    stream.limit = session.cap().slice;
    stream.legacy = legacyPose || IsOriginalQuest(device->product);
    const auto size = LinkEncodeSize(renderWidth_, renderHeight_, Config::Get().GetValues().resolutionScale,
                                     stream.legacy);
    stream.width = size.width;
    stream.height = size.height;
    const std::string product = device->product.empty() ? "Meta Quest" : device->product.substr(0, 64);
    std::copy(product.begin(), product.end(), stream.product);
    StartEncoder(stream);
    RuntimeStatus::SetLastError("");
    RuntimeStatus::SetLastDisconnectReason("");
    RuntimeStatus::SetLinkPhase("waiting_frame");
    RuntimeStatus::SetStreaming("link_usb", GetClientName());
    return true;
}

void LinkServer::StartEncoder(const HomeTracking& stream)
{
    {
        std::lock_guard lock(mutex_);
        clientName_ = stream.product;
        needKeyframe_ = true;
        reduceSize_ = false;
    }
    frames_.Start();
    connected_.store(true);
    encodeThread_ = std::thread(&LinkServer::EncodeLoop, this, stream.codec, stream.limit, stream.legacy,
                                stream.width, stream.height);
}

void LinkServer::Disconnect()
{
    if (bridge_)
        bridge_->DropPeer();
    {
        std::lock_guard lock(mutex_);
        connected_.store(false);
        gameActive_.store(false);
    }
    encoderReady_.notify_one();
    frames_.Stop();
    if (encodeThread_.joinable())
        encodeThread_.join();
    // On unplug, also release the encoder and any helper resources. During
    // xrEndSession the owner supplies the drain timeout in Stop instead.
    if (running_.load() && !encoder_.Shutdown())
        spdlog::warn("Quest Link: encoder still draining after disconnect");
    encoderFailed_.store(false);
    frames_.Clear();
    tracking_.Reset();
    {
        std::lock_guard lock(mutex_);
        clientName_.clear();
        haptics_ = {};
        pending_.reset();
    }
    if (role_ != Role::Game)
    {
        RuntimeStatus::SetIdle();
        RuntimeStatus::SetWaitingForClient(running_.load());
    }
}

void LinkServer::ClientLoop()
{
    oxrsys::runtime_platform::SetCurrentThreadTimeSensitive();
    while (running_.load())
    {
        if (!bridge_->Join(homePath_))
        {
            for (int i = 0; i < 10 && running_.load(); ++i)
                std::this_thread::sleep_for(10ms);
            continue;
        }
        HomeTracking stream;
        int64_t lastTracking = 0;
        while (running_.load() && bridge_->HasPeer() && !encoderFailed_.load())
        {
            bridge_->Poll();
            // Catch up to the latest sample after a scheduling delay, with
            // a bounded amount of work before servicing pending video.
            bool fresh = false;
            for (int i = 0; i < 16 && bridge_->ReceiveTracking(stream); ++i)
                fresh = true;
            if (fresh && bridge_->HasPeer())
            {
                if (!connected_.load())
                {
                    spdlog::info("Quest Link: joined Home at {}x{}", stream.width, stream.height);
                    StartEncoder(stream);
                }
                lastTracking = NowNs();
                tracking_.InjectPacket(reinterpret_cast<const uint8_t*>(&stream.packet), sizeof(stream.packet));
            }
            if (lastTracking && NowNs() - lastTracking > 2'000'000'000)
                break;
            if (connected_.load() && !bridge_->HasPendingSend())
                Deliver(nullptr, stream.codec);
            std::this_thread::sleep_for(1ms);
        }
        Disconnect();
        if (running_.load())
            std::this_thread::sleep_for(50ms);
    }
}

void LinkServer::SetGameActive(bool active)
{
    if (gameActive_.load() == active)
        return;
    {
        std::lock_guard lock(mutex_);
        gameActive_.store(active);
        lastSwitch_ = NowNs();
        frames_.Clear();
        pending_.reset();
        needKeyframe_ = true;
        reduceSize_ = false;
    }
    encoderReady_.notify_one();
    spdlog::info("Quest Link: switched to {}", active ? "game" : "Home");
}

bool LinkServer::DeliverGuest(qb::Session& session, const HomeTracking& stream)
{
    Picture picture;
    HomeHaptics commands;
    if (bridge_->ReceiveFrame(picture, commands))
    {
        // Keep showing Home until a decodable game frame is available.
        // Only this USB owner advances the XRSP clock and frame sequence.
        if (picture.options.picture_height == stream.height &&
            (gameActive_.load() || picture.options.intra) && Submit(session, picture))
        {
            ApplyHaptics(session, commands);
            lastGuestFrame_ = NowNs();
            SetGameActive(true);
            return true;
        }
        bridge_->DropPeer();
    }
    if (gameActive_.load() && NowNs() - lastGuestFrame_ > 2'000'000'000)
        bridge_->DropPeer();
    if (!bridge_->HasPeer())
        SetGameActive(false);
    return false;
}

bool LinkServer::Deliver(qb::Session* session, uint16_t codec)
{
    HomeHaptics commands;
    std::shared_ptr<PendingPicture> next;
    bool requireIntra;
    {
        std::lock_guard lock(mutex_);
        requireIntra = needKeyframe_;
        if (pending_ && pending_->ready.load())
            next = pending_;
        if (session || next)
            commands = std::exchange(haptics_, {});
    }
    if (session)
        ApplyHaptics(*session, commands);
    if (!next)
        return false;

    const auto& picture = next->picture;
    const bool ready = !next->dropped && (!requireIntra || picture.options.intra) && picture.Complete(codec);
    const bool submitted = ready && (session ? Submit(*session, picture) : bridge_->SendFrame(picture, commands));
    {
        std::lock_guard lock(mutex_);
        if (!session && !submitted)
        {
            for (size_t hand = 0; hand < commands.size(); ++hand)
                if (!haptics_[hand])
                    haptics_[hand] = commands[hand];
        }
        needKeyframe_ = !submitted;
        reduceSize_ = picture.tooLarge && picture.options.intra;
        pending_.reset();
    }
    encoderReady_.notify_one();
    return submitted;
}

void LinkServer::EncodeLoop(uint16_t codec, size_t limit, bool legacy, uint32_t width, uint32_t height)
{
    oxrsys::runtime_platform::SetCurrentThreadTimeSensitive();
    const auto config = Config::Get().GetValues();
    const auto format = codec == qb::codec::kHevc ? oxr::protocol::VideoCodec::H265
                                                  : oxr::protocol::VideoCodec::H264;
    auto size = LinkEncodeSize(renderWidth_, renderHeight_, config.resolutionScale, legacy);
    if (role_ != Role::Direct)
    {
        // The helper has already established the decoder's geometry. Game
        // render presets may differ from the one used to start the room.
        size = {width, height, std::min(float(width) / (renderWidth_ * 2), float(height) / renderHeight_)};
    }
    const auto maxBitrate = std::min(config.bitrateMbps, legacy ? 12u : 32u);
    auto bitrate = maxBitrate;
    bool videoStarted = false;
    bool initialize = true;
    while (connected_.load())
    {
        bool force;
        bool reduce;
        {
            // Only take the latest source once USB can accept another picture.
            // Replacing an encoded P picture would break the reference chain.
            std::unique_lock lock(mutex_);
            encoderReady_.wait(lock, [this] { return !pending_ || !connected_.load(); });
            if (!connected_.load())
                break;
            force = needKeyframe_;
            reduce = std::exchange(reduceSize_, false);
        }
        // A non-forced frame is possible only after a successful submission.
        videoStarted |= !force;
        if (reduce && (bridge_ || (legacy && videoStarted)))
        {
            // The original Quest retains the first picture's geometry. An
            // in-stream size change corrupts the edges in both eyes.
            if (bitrate <= 1)
            {
                RuntimeStatus::SetLastError("Quest Link keyframe exceeds the USB limit at minimum bitrate");
                encoderFailed_.store(true);
                return;
            }
            bitrate = bitrate * 3 / 4;
            spdlog::warn("Quest Link: keeping {}x{} and retrying the keyframe at {} Mbps", size.width, size.height, bitrate);
            initialize = true;
        }
        else if (reduce)
        {
            size = LinkEncodeSize(renderWidth_, renderHeight_, size.scale * 0.75f, legacy);
            spdlog::warn("Quest Link: keyframe too large, retrying at {}x{}", size.width, size.height);
            initialize = true;
        }
        StreamingFrame frame;
        if (!frames_.WaitPop(connected_, frame) || !connected_.load())
            break;
        // A whole game may have run while the room encoder was waiting
        // for its next source. Recheck the IDR request after waking up.
        if (role_ == Role::Home)
        {
            std::lock_guard lock(mutex_);
            if (gameActive_.load() || frame.timestampNs < lastSwitch_)
                continue;
            force = needKeyframe_;
        }
        if (initialize)
        {
            if (size.width < 256 || size.height < 128 ||
                !encoder_.Initialize(size.width, size.height, refreshHz_.load(), bitrate,
                                     graphicsContext_, format))
            {
                RuntimeStatus::SetLastError("Quest Link encoder could not start within the USB frame limit");
                encoderFailed_.store(true);
                return;
            }
            RuntimeStatus::StreamingStats stats;
            stats.refreshRateHz = refreshHz_.load();
            stats.videoCodec = codec == qb::codec::kHevc ? "h265" : "h264";
            stats.encoderPreset = config.encoderPreset;
            stats.currentBitrateMbps = bitrate;
            stats.maxBitrateMbps = maxBitrate;
            stats.configuredBitrateMbps = config.bitrateMbps;
            stats.encodedWidth = size.width;
            stats.encodedHeight = size.height;
            stats.renderWidth = renderWidth_ * 2;
            stats.renderHeight = renderHeight_;
            stats.resolutionScale = size.scale;
            if (role_ != Role::Game)
                RuntimeStatus::SetStreamingStats(stats);
            initialize = false;
        }

        auto next = std::make_shared<PendingPicture>();
        next->picture.options.picture_height = size.height;
        next->picture.options.vsync_lead_ns = 16'000'000;
        if (frame.hasPose)
            next->picture.SetRenderPose(frame.headOrientation, frame.headPosition,
                                        frame.source.left.fov, frame.source.right.fov);
        if (force)
            encoder_.ForceKeyframe();
        const bool submitted = encoder_.EncodeStereo(std::move(frame.source), frame.timestampNs,
            [next, codec, limit](const uint8_t* data, size_t length, bool, int64_t) {
                next->picture.Append({data, length}, codec, limit);
            },
            [next](const VideoEncoder::FrameMetrics& metrics) {
                next->dropped = metrics.frameDropped;
                next->ready.store(true);
            });
        std::lock_guard lock(mutex_);
        if (submitted && !gameActive_.load() && frame.timestampNs >= lastSwitch_)
            pending_ = std::move(next);
        else
            needKeyframe_ = true;
    }
}

} // namespace oxrsys::link

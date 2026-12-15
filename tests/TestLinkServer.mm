// SPDX-License-Identifier: MPL-2.0

#include "Config.h"
#include "LinkProtocol.h"
#include "LinkServer.h"
#include "LinkUsbTransport.h"
#include "TrackingReceiver.h"

#include <catch2/catch_test_macros.hpp>
#include <json.hpp>
#include <session.hpp>
#include <vt_decode.hpp>

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <span>
#include <thread>
#include <unistd.h>

namespace
{
using namespace std::chrono_literals;

// Original Quest sends the Cap'n Proto table and the 17:3 Pose segment
// separately on topic 3. Move the head a little with each new sample.
qb::Bytes LegacyTracking(uint16_t sequence)
{
    using qb::capnp::Node;
    const uint64_t sample = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    const qb::capnp::Ptr head(Node::make_struct(std::vector<uint64_t>(11), {}));
    head->data[7] = std::bit_cast<uint64_t>(std::array{0.f, 1.f}); // Quaternion z, w
    head->data[8] = std::bit_cast<uint64_t>(std::array{sequence / 4096.f, 0.125f});
    head->data[10] = sample;
    const qb::capnp::Ptr status(Node::make_struct({15}, {}));
    const qb::capnp::Ptr pose(Node::make_struct(std::vector<uint64_t>(17), {nullptr, head, status}));
    pose->data[1] = sample + 14'000'000; // Predicted vsync
    pose->data[16] = sample + 2'000'000; // Send time
    const auto data = qb::capnp::encode(pose);
    const std::array packets{
        qb::encode_message(qb::kFlagsNormal, 3, sequence, std::span(data).first(8)),
        qb::encode_message(qb::kFlagsNormal, 3, sequence + 1, std::span(data).subspan(8))};
    return qb::pack_transfer(packets);
}

// Only the USB interface is replaced in this executable. Replay the headset side
// of both handshakes and the first clock ping, then feed Pose or Touch and Pose2.
struct RecordedQuest
{
    std::mutex mutex;
    std::condition_variable changed;
    bool plugged = false;
    bool waitingForLaunch = false;
    std::string greeting;
    bool open = false;
    bool stallVideo = false;
    bool writing = false;
    bool timedOut = false;
    size_t readOffset = 0;
    uint16_t legacySequence = 0;
    size_t videoWrites = 0;
    bool endedStream = false;
    unsigned trailingTransfers = 0;
    std::deque<qb::Bytes> handshake;
    qb::Bytes tracking;
    qb::Bytes config;
    std::vector<qb::Message> firstFrame;

    void PlugIn(bool waitForLaunch = false, bool legacy = false)
    {
        std::lock_guard lock(mutex);
        waitingForLaunch = waitForLaunch;
        greeting.clear();
        handshake.clear();
        readOffset = 0;
        legacySequence = legacy ? 1 : 0;
        videoWrites = 0;
        endedStream = false;
        trailingTransfers = 0;
        config.clear();
        firstFrame.clear();
        writing = false;
        timedOut = false;
        const auto control = qb::json::parse_file(OXRSYS_LINK_FIXTURES "/handshake/control.json");
        for (const auto& entry : control.items())
        {
            if (entry["dir"].as_string() != "quest_to_pc")
                continue;
            const auto raw = entry["raw"].as_hex();
            handshake.push_back(qb::pack_transfer(std::span(&raw, 1)));
            if (raw.at(qb::kHeaderSize) == qb::control::kClockPing)
                break;
        }

        const auto sensors = qb::json::parse_file(OXRSYS_LINK_FIXTURES "/sensors/controllers.json");
        std::vector<qb::Bytes> packets;
        for (const char* label : {"a", "pose_both_tracked"})
        {
            for (const auto& entry : sensors.items())
            {
                if (entry["label"].as_string() != label)
                    continue;
                const uint8_t topic = entry["topic"].as_u64();
                const auto data = entry["capnp"].as_hex();
                packets.push_back(qb::encode_message(qb::kFlagsNormal, topic, 0, std::span(data).first(8)));
                packets.push_back(qb::encode_message(qb::kFlagsNormal, topic, 1, std::span(data).subspan(8)));
            }
        }
        tracking = qb::pack_transfer(packets);
        plugged = true;
        stallVideo = false;
    }
};

RecordedQuest quest;

std::string LinkPhase()
{
    const auto status = qb::json::parse_file(Config::Get().runtimeStatusPath);
    return status.has("link_phase") ? status["link_phase"].as_string() : "";
}

bool WaitFor(auto condition)
{
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    while (std::chrono::steady_clock::now() < deadline)
    {
        if (condition())
            return true;
        std::this_thread::sleep_for(10ms);
    }
    return false;
}

FrameImageSource EyeTexture(id<MTLDevice> device, uint32_t width, uint32_t height,
                            std::span<const uint32_t> pixels)
{
    REQUIRE(pixels.size() == width * height);
    MTLTextureDescriptor* descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:width height:height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    REQUIRE(texture != nil);
    [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
               mipmapLevel:0 withBytes:pixels.data() bytesPerRow:width * sizeof(uint32_t)];
    FrameImageSource eye;
    eye.image = std::shared_ptr<void>((void*)texture, [](void* value) { [(id)value release]; });
    eye.imageWidth = eye.sourceWidth = width;
    eye.imageHeight = eye.sourceHeight = height;
    eye.fov[0] = -0.85f;
    eye.fov[1] = 0.75f;
    eye.fov[2] = 0.8f;
    eye.fov[3] = -0.7f;
    return eye;
}

FrameImageSource SolidEye(id<MTLDevice> device, uint32_t color)
{
    return EyeTexture(device, 960, 1088, std::vector<uint32_t>(960 * 1088, color));
}

struct ExpectedStrip
{
    bool hevc = true;
    bool redOnLeft = true;
    int green = 0;
    uint32_t width = 0;
    uint32_t height = 0;
};

void CheckStrip(std::span<const uint8_t> header, qb::Bytes& csd, qb::Bytes& video, ExpectedStrip expected)
{
    namespace es = qb::encoded_slice;
    REQUIRE(qb::rd32(&header[es::kCsdLength]) <= csd.size());
    REQUIRE(qb::rd32(&header[es::kVideoLength]) <= video.size());
    csd.resize(qb::rd32(&header[es::kCsdLength]));
    video.resize(qb::rd32(&header[es::kVideoLength]));
    REQUIRE(vtdec::is_hevc(csd) == expected.hevc);
    if (expected.hevc)
    {
        const auto sets = vtdec::split_annexb(csd);
        REQUIRE(sets.size() == 3);
        REQUIRE(vtdec::hevc_type(sets[1]) == 33);
        REQUIRE(sets[1].size() >= 4);
        CHECK((sets[1][3] & 31) == 1); // HEVC Main (8 bit)
    }

    vtdec::StripDecoder decoder;
    CVPixelBufferRef image = decoder.decode(csd, video);
    REQUIRE(image != nullptr);
    const auto width = CVPixelBufferGetWidth(image);
    const auto height = CVPixelBufferGetHeight(image);
    if (expected.width)
        CHECK(width == expected.width);
    if (expected.height)
        CHECK(height == expected.height);
    CHECK(qb::rd32(&header[es::kHeightMb]) == (height + 15) / 16);
    REQUIRE(CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    const auto* row = static_cast<const uint8_t*>(CVPixelBufferGetBaseAddress(image)) +
                      (height / 2) * CVPixelBufferGetBytesPerRow(image);
    for (size_t eye = 0; eye < 2; ++eye)
    {
        const bool red = expected.redOnLeft == (eye == 0);
        const auto* pixel = row + 4 * (width * (2 * eye + 1) / 4);
        CHECK(pixel[red ? 2 : 0] > 180);
        CHECK(pixel[red ? 0 : 2] < 60);
        CHECK(std::abs(int(pixel[1]) - expected.green) < 20);
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(image);
}

void CheckFirstFrame(bool redOnLeft)
{
    std::vector<qb::Message> messages;
    qb::Bytes config;
    {
        std::lock_guard lock(quest.mutex);
        messages = quest.firstFrame;
        config = quest.config;
    }
    REQUIRE(config.size() >= 24);
    const auto fields = qb::capnp::View::root(std::span(config).subspan(16)).data();
    REQUIRE(fields.size() >= 20);
    CHECK(qb::rd16(fields.data() + 6) == qb::codec::kHevc);
    CHECK(qb::rd32(fields.data() + 8) == 1); // One decoder for both eyes
    CHECK(qb::rd32(fields.data() + 16) == 72);

    REQUIRE(messages.size() == 4);
    for (const auto& message : messages)
        CHECK(message.topic == qb::topic::kVideoFirst);
    const auto header = qb::capnp::View::root(messages[1].body).data();
    namespace es = qb::encoded_slice;
    REQUIRE(header.size() >= es::kVideoLength + 4);
    CHECK(qb::rd32(&header[es::kRectifyMeshId]) == 1001);
    CHECK(header[es::kSliceIndex] == 0);
    CHECK((header[es::kSliceFlags] & 3) == 3); // IDR and last slice
    CheckStrip(header, messages[2].body, messages[3].body, {.redOnLeft = redOnLeft});
}
} // namespace

namespace oxrsys::link
{
UsbTransport::~UsbTransport()
{
    Close();
}

bool UsbTransport::Open()
{
    std::lock_guard lock(quest.mutex);
    quest.open = quest.plugged;
    return quest.open;
}

bool UsbTransport::OpenHighwind(const UsbTransport&)
{
    std::lock_guard lock(quest.mutex);
    highwindLocation_ = 1;
    return true;
}

void UsbTransport::Close()
{
    std::lock_guard lock(quest.mutex);
    if (highwindLocation_)
        return;
    quest.open = false;
}

int UsbTransport::Read(uint8_t* data, size_t capacity, int)
{
    std::unique_lock lock(quest.mutex);
    if (highwindLocation_)
    {
        if (quest.greeting.empty())
            return 0;
        *data = quest.greeting.front();
        quest.greeting.erase(0, 1);
        return 1;
    }
    if (quest.handshake.empty())
        quest.changed.wait_for(lock, 2ms, [] { return !quest.plugged; });
    if (!quest.open || !quest.plugged)
        return -1;
    if (quest.endedStream)
    {
        if (!quest.trailingTransfers)
            return 0;
        --quest.trailingTransfers;
    }
    if (quest.waitingForLaunch && !quest.handshake.empty() &&
        quest.handshake.front().at(qb::kHeaderSize) == qb::control::kLinkRequest)
    {
        quest.changed.wait_for(lock, 2ms, [] { return !quest.waitingForLaunch; });
        return 0;
    }
    if (quest.handshake.empty() && quest.legacySequence && !quest.readOffset)
    {
        quest.tracking = LegacyTracking(quest.legacySequence);
        quest.legacySequence += 2;
    }
    // Both HELLO messages cross a 1 KiB USB read boundary.
    const auto& transfer = quest.handshake.empty() ? quest.tracking : quest.handshake.front();
    const size_t size = std::min({capacity, qb::kTransferBlock, transfer.size() - quest.readOffset});
    std::copy_n(transfer.data() + quest.readOffset, size, data);
    quest.readOffset += size;
    if (quest.readOffset == transfer.size())
    {
        quest.readOffset = 0;
        if (!quest.handshake.empty())
            quest.handshake.pop_front();
    }
    return static_cast<int>(size);
}

bool UsbTransport::Write(const uint8_t* data, size_t size, int)
{
    std::unique_lock lock(quest.mutex);
    if (highwindLocation_)
        return false;
    qb::Reassembler stream;
    stream.feed({data, size});
    qb::Bytes raw;
    bool video = false;
    while (stream.next(raw))
    {
        qb::Message message;
        if (!qb::decode_message(raw, message))
            return false;
        if (message.topic == qb::topic::kControl && !message.body.empty() &&
            message.body[0] == qb::control::kConfig)
            quest.config = message.body;
        if (quest.videoWrites && message.topic == qb::topic::kControl && message.body.size() == 40 &&
            message.body[0] == qb::control::kBye && message.body[1] == 0x8c &&
            qb::rd32(message.body.data() + 12) == 3)
        {
            const auto bye = qb::capnp::View::root(std::span(message.body).subspan(16));
            quest.endedStream = bye.data_words() == 2 && bye.ptr_words() == 0 &&
                qb::rd64(bye.data().data()) == 0 && qb::rd64(bye.data().data() + 8) == 0;
            quest.trailingTransfers = 4;
        }
        if (message.topic < qb::topic::kVideoFirst || message.topic > 25)
            continue;
        video = true;
        if (quest.stallVideo)
        {
            quest.writing = true;
            quest.timedOut = !quest.changed.wait_for(lock, 2s, [] { return !quest.plugged; });
            quest.writing = false;
            return false;
        }
        if (quest.firstFrame.size() < 4)
            quest.firstFrame.push_back(std::move(message));
    }
    if (!quest.open || !quest.plugged || stream.resyncs() != 0)
        return false;
    if (video)
        ++quest.videoWrites;
    return true;
}

TEST_CASE("Five Link strips preserve stereo and vertical order through VideoToolbox", "[link][strips][encoder]")
{
    @autoreleasepool
    {
        bool hevc = false;
        SECTION("HEVC") { hevc = true; }
        SECTION("H.264") { hevc = false; }
        const auto codec = hevc ? qb::codec::kHevc : qb::codec::kH264;
        const auto format = hevc ? oxr::protocol::VideoCodec::H265 : oxr::protocol::VideoCodec::H264;
        constexpr uint32_t count = 5, width = 960, rows = 208;
        constexpr int64_t timestamp = 1'000'000'000;
        id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
        REQUIRE(device != nil);
        const auto graphics = GraphicsContext::Metal((__bridge void*)device);

        // Red and blue distinguish the eyes. Each band has a different green level.
        auto eye = [&](uint32_t color) {
            std::vector<uint32_t> pixels(width * rows * count);
            for (uint32_t i = 0; i < count; ++i)
                std::fill_n(pixels.begin() + i * width * rows, width * rows, color | ((24 + 48 * i) << 8));
            return EyeTexture(device, width, rows * count, pixels);
        };
        FrameSource frame;
        frame.left = eye(0xffff0000u);
        frame.right = eye(0xff0000ffu);
        std::array<Picture, count> pictures;
        std::array<VideoEncoder::FrameMetrics, count> results{};
        std::atomic<unsigned> completed{0};
        std::array<VideoEncoder, count> encoders;
        for (auto& encoder : encoders)
            REQUIRE(encoder.Initialize(2 * width, rows, 72, 6, graphics, format));
        for (uint32_t i = 0; i < count; ++i)
        {
            frame.left.sourceY = frame.right.sourceY = i * rows;
            frame.left.sourceHeight = frame.right.sourceHeight = rows;
            encoders[i].ForceKeyframe();
            REQUIRE(encoders[i].EncodeStereo(frame, timestamp,
                [&, i](const uint8_t* data, size_t size, bool, int64_t) {
                    pictures[i].Append({data, size}, codec, qb::kConservativeCap.slice);
                },
                [&, i](const VideoEncoder::FrameMetrics& metrics) {
                    results[i] = metrics;
                    ++completed;
                }));
        }
        // Software-only runners can buffer a single frame until explicitly drained.
        for (auto& encoder : encoders)
            if (!encoder.InProcessSessionUsesHardware() && encoder.EncoderHelperPid() < 0)
                REQUIRE(encoder.FlushPendingFrames(1s));
        REQUIRE(WaitFor([&] { return completed == count; }));

        std::array<qb::SliceData, count> slices;
        for (uint32_t i = 0; i < count; ++i)
        {
            CAPTURE(i);
            REQUIRE_FALSE(results[i].frameDropped);
            CHECK(results[i].timestampNs == timestamp);
            REQUIRE(pictures[i].Complete(codec));
            REQUIRE(pictures[i].options.intra);
            slices[i] = {pictures[i].parameters, pictures[i].video};
        }
        REQUIRE(qb::fits_message_cap(slices, qb::kConservativeCap.message));
        qb::FrameParams params;
        params.index = 7;
        params.target_vsync_quest_ns = timestamp + 16'000'000;
        params.encode_height = count * rows;
        auto messages = qb::build_frame(slices, params);
        REQUIRE(messages.size() == count * 4);
        namespace es = qb::encoded_slice;
        for (uint32_t i = 0; i < count; ++i)
        {
            CAPTURE(i);
            auto band = std::span(messages).subspan(i * 4, 4);
            for (const auto& message : band)
                CHECK(message.topic == qb::topic::kVideoFirst + i);
            const auto header = qb::capnp::View::root(band[1].body).data();
            REQUIRE(header.size() >= 8 * (es::kTargetVsyncWord + 1));
            CHECK(qb::rd64(&header[es::kIndex]) == params.index);
            CHECK(qb::rd64(&header[es::kTargetVsyncWord * 8]) == params.target_vsync_quest_ns);
            CHECK(header[es::kSliceIndex] == i);
            CHECK((header[es::kSliceFlags] & 3) == (i + 1 == count ? 3 : 1));
            CHECK(qb::rd32(&header[es::kYOffset]) == i * rows);
            CHECK(qb::rd32(&header[es::kHeightMb]) == rows / 16);
            CheckStrip(header, band[2].body, band[3].body,
                       {.hevc = hevc, .green = 24 + 48 * int(i), .width = 2 * width, .height = rows});
        }
    }
}

TEST_CASE("USB Link streams Metal stereo and reconnects without replaying queued frames", "[link][usb][encoder]")
{
    @autoreleasepool
    {
        id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
        REQUIRE(device != nil);
        id<MTLCommandQueue> queue = [[device newCommandQueue] autorelease];
        REQUIRE(queue != nil);
        FrameSource frame;
        frame.left = SolidEye(device, 0xffff0000u);
        frame.right = SolidEye(device, 0xff0000ffu);
        LinkServer server;
        server.SetGraphicsContext(GraphicsContext::Metal((__bridge void*)device, (__bridge void*)queue));
        {
            std::lock_guard lock(quest.mutex);
            quest.plugged = false;
        }
        REQUIRE(server.Start(960, 1088, 72));
        CHECK_FALSE(server.IsClientConnected());
        CHECK(LinkPhase() == "waiting_usb");

        oxr::protocol::TrackingPacket pose = {};
        auto submit = [&] { server.SendFrame(frame, pose.headOrientation, pose.headPosition); };
        auto connect = [&](bool disco) {
            quest.PlugIn(true);
            REQUIRE(WaitFor([] { return LinkPhase() == "ready"; }));
            CHECK_FALSE(server.IsClientConnected());
            if (disco)
            {
                {
                    std::lock_guard lock(quest.mutex);
                    quest.greeting = "partial047200010001commlib_client_welcome_message";
                }
                REQUIRE(WaitFor([] { return LinkPhase() == "disco"; }));
                CHECK_FALSE(server.IsClientConnected());
            }
            {
                std::lock_guard lock(quest.mutex);
                quest.waitingForLaunch = false;
                quest.changed.notify_all();
            }
            REQUIRE(WaitFor([] { return LinkPhase() == "starting"; }));
            REQUIRE(WaitFor([&] { return server.IsClientConnected(); }));
            REQUIRE(WaitFor([] { return LinkPhase() == "waiting_frame"; }));
            CHECK(server.GetClientName().find("Quest 3") != std::string::npos);
            REQUIRE(server.GetTrackingReceiver() != nullptr);
            REQUIRE(WaitFor([&] { return server.GetTrackingReceiver()->GetLatestPose(pose); }));
            CHECK(pose.buttonState == oxr::protocol::BUTTON_A);
            REQUIRE(WaitFor([&] {
                submit();
                std::lock_guard lock(quest.mutex);
                return quest.firstFrame.size() == 4;
            }));
            REQUIRE(WaitFor([] { return LinkPhase() == "streaming"; }));
        };
        connect(true);
        CheckFirstFrame(true);
        {
            std::lock_guard lock(quest.mutex);
            quest.stallVideo = true;
        }
        REQUIRE(WaitFor([&] {
            submit();
            std::lock_guard lock(quest.mutex);
            return quest.writing;
        }));
        // A blocked bulk write must not hold the frame submission path. Cut the
        // cable with another picture pending and swap the colors on reconnect.
        submit();
        {
            std::lock_guard lock(quest.mutex);
            CHECK_FALSE(quest.timedOut);
            quest.plugged = false;
            quest.changed.notify_all();
        }
        REQUIRE(WaitFor([&] {
            std::lock_guard lock(quest.mutex);
            return !quest.open && !server.IsClientConnected();
        }));
        REQUIRE(WaitFor([&] { return !server.GetTrackingReceiver()->GetLatestPose(pose); }));
        std::swap(frame.left, frame.right);
        connect(false);
        CheckFirstFrame(false);
        // The replay keeps sending the same tracking timestamp. Even with
        // control traffic the sample must eventually be considered stale.
        REQUIRE(WaitFor([&] { return !server.IsClientConnected(); }));
        REQUIRE(WaitFor([&] { return !server.GetTrackingReceiver()->IsReceiving(); }));
        REQUIRE(server.Stop(5s));
        CHECK_FALSE(server.IsClientConnected());
        CHECK(LinkPhase().empty());
        const auto status = qb::json::parse_file(Config::Get().runtimeStatusPath);
        CHECK(status["last_error"].as_string() == "Quest Link stopped sending fresh tracking data");
    }
}

TEST_CASE("USB Link keeps sending video past the tracking timeout with fresh Quest 1 poses", "[link][usb][encoder]")
{
    @autoreleasepool
    {
        id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
        REQUIRE(device != nil);
        FrameSource frame;
        frame.left = SolidEye(device, 0xffff0000u);
        frame.right = SolidEye(device, 0xff0000ffu);
        LinkServer server;
        server.SetGraphicsContext(GraphicsContext::Metal((__bridge void*)device));
        quest.PlugIn(false, true);
        REQUIRE(server.Start(960, 1088, 72));
        auto* tracking = server.GetTrackingReceiver();
        oxr::protocol::TrackingPacket pose{};
        const auto writes = [] {
            std::lock_guard lock(quest.mutex);
            return quest.videoWrites;
        };
        auto submit = [&] { server.SendFrame(frame, pose.headOrientation, pose.headPosition); };
        REQUIRE(WaitFor([&] { return server.IsClientConnected() && tracking->GetFreshPose(pose); }));
        REQUIRE(WaitFor([&] {
            submit();
            return writes() != 0;
        }));
        REQUIRE(WaitFor([] { return LinkPhase() == "streaming"; }));
        CheckFirstFrame(true);
        REQUIRE(tracking->GetFreshPose(pose));
        const auto first = pose;
        const auto initialWrites = writes();
        const auto until = std::chrono::steady_clock::now() + 2250ms;
        while (std::chrono::steady_clock::now() < until)
        {
            REQUIRE(server.IsClientConnected());
            REQUIRE(tracking->GetFreshPose(pose));
            submit();
            std::this_thread::sleep_for(20ms);
        }
        REQUIRE(writes() > initialWrites);
        const auto afterTimeout = writes();
        REQUIRE(WaitFor([&] {
            submit();
            return writes() > afterTimeout;
        }));
        REQUIRE(tracking->GetFreshPose(pose));
        CHECK(pose.timestampNs > first.timestampNs + 2'000'000'000);
        CHECK(pose.headPosition[0] > first.headPosition[0]);
        CHECK(pose.headOrientation[3] == 1.f);
        CHECK(server.IsClientConnected());
        CHECK(LinkPhase() == "streaming");
        REQUIRE(server.Stop(5s));
        CHECK_FALSE(server.IsClientConnected());
        CHECK_FALSE(tracking->IsReceiving());
        CHECK(LinkPhase().empty());
        std::lock_guard lock(quest.mutex);
        CHECK(quest.endedStream);
        CHECK(quest.trailingTransfers == 0);
    }
}

TEST_CASE("Link Home switches both ways on decodable frames without ending USB", "[link][home][encoder]")
{
    @autoreleasepool
    {
        struct Directory
        {
            char path[32] = "/tmp/oxrsys-link-XXXXXX";
            ~Directory() { rmdir(path); }
        } directory;
        REQUIRE(mkdtemp(directory.path));
        const std::string path = std::string(directory.path) + "/session.sock";
        id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
        REQUIRE(device != nil);
        FrameSource frame;
        frame.left = SolidEye(device, 0xffff0000u);
        frame.right = SolidEye(device, 0xff0000ffu);
        LinkServer home(LinkServer::Role::Home, path);
        LinkServer game(LinkServer::Role::Game, path);
        home.SetGraphicsContext(GraphicsContext::Metal(device));
        game.SetGraphicsContext(GraphicsContext::Metal(device));
        quest.PlugIn(false, true);

        // The game can launch before Home has created its socket. Only the
        // room may open USB and choose the picture geometry for this session.
        REQUIRE(game.Start(1440, 1584, 72));
        REQUIRE(home.Start(960, 1088, 72));
        oxr::protocol::TrackingPacket pose{};
        REQUIRE(WaitFor([&] { return game.GetTrackingReceiver()->GetFreshPose(pose); }));
        REQUIRE(home.IsClientConnected());
        REQUIRE_FALSE(home.IsGameActive());
        const auto send = [&](LinkServer& source, bool redOnLeft) {
            {
                std::lock_guard lock(quest.mutex);
                REQUIRE(quest.open);
                REQUIRE_FALSE(quest.endedStream);
                quest.firstFrame.clear();
            }
            REQUIRE(source.GetTrackingReceiver()->GetFreshPose(pose));
            source.SendFrame(frame, pose.headOrientation, pose.headPosition);
            REQUIRE(WaitFor([] {
                std::lock_guard lock(quest.mutex);
                return quest.firstFrame.size() == 4;
            }));
            CheckFirstFrame(redOnLeft);
        };
        send(home, true);
        std::swap(frame.left, frame.right);
        send(game, false);
        REQUIRE(home.IsGameActive());
        REQUIRE(game.Stop(5s));
        REQUIRE(WaitFor([&] { return !home.IsGameActive(); }));
        REQUIRE(LinkPhase() == "streaming");
        std::swap(frame.left, frame.right);
        send(home, true);
        REQUIRE(home.Stop(5s));
        std::lock_guard lock(quest.mutex);
        CHECK(quest.endedStream);
        CHECK(quest.videoWrites == 3);
    }
}

TEST_CASE("USB Link disconnects on unusable encoder geometry", "[link][usb][encoder]")
{
    @autoreleasepool
    {
        id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
        REQUIRE(device != nil);
        FrameSource frame;
        frame.left = frame.right = SolidEye(device, 0xff00ff00u);
        LinkServer server;
        server.SetGraphicsContext(GraphicsContext::Metal((__bridge void*)device));
        quest.PlugIn();
        REQUIRE(server.Start(32, 32, 72));
        REQUIRE(WaitFor([&] { return server.IsClientConnected(); }));
        server.SendFrame(std::move(frame));
        REQUIRE(WaitFor([&] { return !server.IsClientConnected(); }));
        REQUIRE(server.Stop());
        const auto status = qb::json::parse_file(Config::Get().runtimeStatusPath);
        CHECK(status["last_error"].as_string() == "Quest Link encoder could not start within the USB frame limit");
        std::lock_guard lock(quest.mutex);
        CHECK(quest.firstFrame.empty());
    }
}
} // namespace oxrsys::link

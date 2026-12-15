// SPDX-License-Identifier: MPL-2.0

#include "LinkProtocol.h"
#include "LinkTracking.h"

#include <algorithm>
#include <cmath>

namespace oxrsys::link
{

void MatchClockReply(std::span<const uint8_t> request, qb::Bytes& reply)
{
    const auto clock = [](std::span<const uint8_t> message, uint8_t type) {
        return message.size() == qb::kHeaderSize + 40 && message[0] == qb::kFlagsNormal &&
               message[1] == qb::topic::kControl && qb::rd16(message.data() + 2) == 11 &&
               message[8] == type && message[9] == qb::control::kClockFlags &&
               qb::rd16(message.data() + 10) == 2;
    };
    // QuestBridge counts its own pings and pongs together. Original Quest
    // firmware discards a pong unless its inner ID matches the headset ping.
    if (clock(request, qb::control::kClockPing) && clock(reply, qb::control::kClockPong) &&
        qb::rd64(request.data() + 32) == qb::rd64(reply.data() + 16))
        qb::wr32(reply.data() + 12, qb::rd32(request.data() + 12));
}

bool AdaptLegacyPose(qb::Bytes& message, qb::DeviceInput* input)
{
    // The segment table is a separate XRSP message. Only adapt a direct,
    // single-segment Pose with the legacy root and a complete head pose.
    constexpr size_t word = sizeof(uint64_t);
    constexpr size_t data = qb::kHeaderSize + word;
    if (message.size() < data || message.size() > qb::kTransferBlock || message.size() % word ||
        message[0] != qb::kFlagsNormal || message[1] != LegacyPoseTopic ||
        4u + 4u * qb::rd16(message.data() + 2) != message.size() ||
        qb::rd32(message.data() + qb::kHeaderSize) != 0)
        return false;
    const auto root = qb::capnp::View::root(std::span(message).subspan(qb::kHeaderSize));
    if (root.data_words() != 17 || root.ptr_words() != 3 ||
        root.ptr(1).data_words() != 11 || root.ptr(1).ptr_words() != 0 ||
        root.ptr(2).data_words() != 1 || root.ptr(2).ptr_words() != 0)
        return false;

    // On topic 3 the same list contains both Touch inputs and tracked
    // poses. The first four bytes are hand, battery, type and padding.
    // Pose2 expects a full 32-bit hand index in their place.
    qb::capnp::View entries[2];
    const auto count = root.list(0, entries, 2);
    if (count > 2)
        return false;
    uint16_t mask = 0;
    for (size_t i = 0; i < count; ++i)
    {
        const auto& entry = entries[i];
        if (entry.data_words() != 7 || entry.ptr_words() != 2 || entry.data()[0] > 1 ||
            size_t(entry.data().data() - message.data()) < data + 21 * word)
            return false;
        const uint16_t bit = 1u << entry.data()[0];
        if (mask & bit)
            return false;
        mask |= bit;
    }
    if (input)
    {
        // Only the controller entries share the DeviceInput layout. The
        // root contains timing data, so keep IPD from the negotiated optics.
        *input = {};
        if (count)
        {
            const auto decoded = qb::parse_device_input(std::span(message).subspan(qb::kHeaderSize));
            if (!decoded)
                return false;
            input->controller_mask = mask;
            input->controllers = decoded->controllers;
        }
    }
    for (size_t i = 0; i < count; ++i)
    {
        const auto row = entries[i].data();
        qb::wr32(message.data() + (row.data() - message.data()), row[0]);
    }

    // Legacy vsync is word 1 and send time is word 16. The shared Pose2
    // reader expects words 0 and 17. Sliding the pointer section and all
    // its targets together preserves their relative Cap'n Proto offsets.
    message.insert(message.begin() + data + 16 * word, word, 0);
    message[1] = qb::topic::kHeadPose;
    qb::wr16(message.data() + 2, uint16_t((message.size() - 4) / 4));
    qb::wr16(message.data() + qb::kHeaderSize + 4, 18);
    qb::wr64(message.data() + data, qb::rd64(message.data() + data + word));
    return true;
}

bool ConfigureSingleSlice(qb::Bytes& message)
{
    // Only rewrite our own pinned CONFIG v3 template. Data word 1 holds
    // the decoder count. Sending a single slice after promising five stalls
    // presentation, even though tracking keeps working.
    if (message.size() <= qb::kHeaderSize || message[1] != qb::topic::kControl ||
        message[qb::kHeaderSize] != qb::control::kConfig)
        return true;

    constexpr size_t root = qb::kHeaderSize + 8 + 8; // inner header and segment table
    constexpr size_t data = root + 8;
    if (message.size() < data + 16 || qb::rd64(&message[root]) != 0x0004000f00000000ULL)
        return false;
    const auto version = qb::rd16(&message[data]);
    if (version == 1)
        return true;
    if (version != 3 || qb::rd32(&message[data + 8]) != 5)
        return false;
    qb::wr32(&message[data + 8], 1);
    return true;
}

EncodeSize LinkEncodeSize(uint32_t eyeWidth, uint32_t eyeHeight, float scale, bool legacy)
{
    // Keep application swapchains intact. The original Quest needs a smaller
    // single-slice picture to sustain the panel rate over wired XRSP.
    scale = std::min({scale, (legacy ? 800.f : 960.f) / eyeWidth, (legacy ? 896.f : 1088.f) / eyeHeight});
    const auto align = [scale](uint32_t n) {
        return std::max(16u, (static_cast<uint32_t>(n * scale) + 15u) & ~15u);
    };
    // On the original Quest, 1600x880 repeatedly restarted the decoder.
    // Rounding the height up to a pair of macroblock rows kept it running.
    const uint32_t height = align(eyeHeight);
    return {2 * align(eyeWidth), legacy ? (height + 31u) & ~31u : height, scale};
}

void Picture::SetRenderPose(const float* orientation, const float* position,
                            const float* leftFov, const float* rightFov)
{
    qb::Pose pose = {};
    std::copy_n(orientation, 4, pose.orientation);
    std::copy_n(position, 3, pose.position);
    pose.position[1] -= LinkEyeHeightM;
    options.render_pose = pose;

    std::array<qb::FovPort, 2> ports;
    for (size_t eye = 0; eye < ports.size(); ++eye)
    {
        const float* f = eye ? rightFov : leftFov;
        const qb::FovPort port{-std::tan(f[0]), std::tan(f[1]), std::tan(f[2]), -std::tan(f[3])};
        for (float v : {port.left, port.right, port.up, port.down})
            if (!(v > 0 && v < 10))
                return;
        ports[eye] = port;
    }
    options.fov = ports;
    options.rectify_mesh_id = 1001; // Link's game mesh enables timewarp.
}

void Picture::Append(std::span<const uint8_t> nal, uint16_t codec, size_t limit)
{
    if (tooLarge || invalid_)
        return;
    const bool hevc = codec == qb::codec::kHevc;
    if (nal.size() < (hevc ? 6u : 5u) || nal[0] || nal[1] || nal[2] || nal[3] != 1)
    {
        invalid_ = true;
        return;
    }
    const int type = hevc ? (nal[4] >> 1) & 63 : nal[4] & 31;
    if (hevc ? type <= 31 : (type >= 1 && type <= 5))
    {
        hasPicture_ = true;
        options.intra = hevc ? (type >= 16 && type <= 21) : type == 5;
    }
    const int parameter = type - (hevc ? 32 : 7);
    const bool isParameter = parameter >= 0 && parameter < (hevc ? 3 : 2);
    auto& bytes = isParameter ? parameters : video;
    if (bytes.size() > limit || nal.size() > limit - bytes.size())
    {
        tooLarge = true;
        return;
    }
    if (isParameter)
        parameterMask_ |= 1u << parameter;
    bytes.insert(bytes.end(), nal.begin(), nal.end());
}

bool Picture::Complete(uint16_t codec) const
{
    return !tooLarge && !invalid_ && hasPicture_ &&
           (!options.intra || parameterMask_ == (codec == qb::codec::kHevc ? 7 : 3));
}

} // namespace oxrsys::link

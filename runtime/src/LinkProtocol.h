// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <session.hpp>
#include <string_view>

namespace oxrsys::link
{

// The OXRSys VideoToolbox path encodes both eyes into one Annex-B stream.
bool ConfigureSingleSlice(qb::Bytes& message);

// XRSP on the original Quest sends Pose on topic 3 instead of Pose2 on 34.
inline constexpr uint8_t LegacyPoseTopic = 3;
inline constexpr bool IsOriginalQuest(std::string_view product) { return product == "Oculus Quest"; }
bool AdaptLegacyPose(qb::Bytes& message, qb::DeviceInput* input = nullptr);
void MatchClockReply(std::span<const uint8_t> request, qb::Bytes& reply);

struct EncodeSize
{
    uint32_t width;
    uint32_t height;
    float scale;
};

EncodeSize LinkEncodeSize(uint32_t eyeWidth, uint32_t eyeHeight, float scale, bool legacy = false);

struct Picture
{
    qb::Session::FrameOptions options;
    qb::Bytes parameters;
    qb::Bytes video;
    bool tooLarge = false;

    void SetRenderPose(const float* orientation, const float* position,
                       const float* leftFov, const float* rightFov);
    // VideoEncoder supplies one Annex-B NAL per call, including parameter sets.
    void Append(std::span<const uint8_t> nal, uint16_t codec, size_t limit);
    bool Complete(uint16_t codec) const;

private:
    uint8_t parameterMask_ = 0;
    bool invalid_ = false;
    bool hasPicture_ = false;
};

} // namespace oxrsys::link

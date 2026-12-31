// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <Protocol.h>

#include <cstddef>
#include <cstdint>
#include <vector>

namespace oxr::quest_decoder
{

// Upper bound for buffered non-slice NALs (VPS/SPS/PPS/SEI) ahead of one frame's slice.
constexpr size_t MaxHeldBytes = 256u * 1024u;

enum class SubmitStatus
{
    Held,
    Queued,
    Failed,
};

enum class HoldStatus
{
    Held,
    Slice,
    Failed,
};

// Updates the awaiting-keyframe gate after submitting a NAL unit to the decoder.
// Only a keyframe slice actually queued to MediaCodec clears the gate; held parameter sets or SEI
// leave it unchanged, and any failure arms it until a fresh keyframe slice is queued.
inline bool NextAwaitingKeyframe(bool currentlyAwaiting, bool isKeyframe, SubmitStatus status)
{
    switch (status)
    {
        case SubmitStatus::Queued:
            return isKeyframe ? false : currentlyAwaiting;
        case SubmitStatus::Held:
            return currentlyAwaiting;
        case SubmitStatus::Failed:
        default:
            return true;
    }
}

// Parameter sets, SEI and the like are not slices. Data without a start code counts as a slice, so that it goes to
// the decoder at once. Null or empty inputs are never slices.
inline bool IsSliceNal(const uint8_t* data, size_t size, protocol::VideoCodec codec)
{
    if (data == nullptr || size == 0)
    {
        return false;
    }
    size_t start = 0;
    while (start < size && start < 3 && data[start] == 0)
    {
        ++start;
    }
    if (start < 2 || start + 1 >= size || data[start] != 1)
    {
        return true;
    }
    const uint8_t header = data[start + 1];
    if (codec == protocol::VideoCodec::H264)
    {
        const int type = header & 0x1F;
        return type >= 1 && type <= 5;
    }
    return ((header >> 1) & 0x3F) < 32;
}

// Keeps the NAL units that come before a frame's slice, so that both go into one decoder input buffer.
class HeldNalUnits
{
public:
    // Returns Held when a non-slice was buffered, Slice when the caller should submit Bytes() and the slice
    // together, or Failed on null/empty input, held-buffer overflow, or remaining NALs of a frame that already
    // failed. What is held for a frame whose slice never came is dropped, because every keyframe brings its own
    // parameter sets.
    HoldStatus Hold(const uint8_t* data, size_t size, int64_t presentationTimeUs, protocol::VideoCodec codec)
    {
        if (data == nullptr || size == 0)
        {
            return HoldStatus::Failed;
        }
        if (!hasPresentationTime_ || presentationTimeUs != presentationTimeUs_)
        {
            bytes_.clear();
            presentationTimeUs_ = presentationTimeUs;
            hasPresentationTime_ = true;
            failedCurrentFrame_ = false;
        }
        if (failedCurrentFrame_)
        {
            bytes_.clear();
            return HoldStatus::Failed;
        }
        if (IsSliceNal(data, size, codec))
        {
            return HoldStatus::Slice;
        }
        if (size > MaxHeldBytes || bytes_.size() > MaxHeldBytes - size)
        {
            bytes_.clear();
            failedCurrentFrame_ = true;
            return HoldStatus::Failed;
        }
        bytes_.insert(bytes_.end(), data, data + size);
        return HoldStatus::Held;
    }

    const std::vector<uint8_t>& Bytes() const { return bytes_; }
    void ClearBytes() { bytes_.clear(); }
    void FailCurrentFrame()
    {
        bytes_.clear();
        if (hasPresentationTime_)
        {
            failedCurrentFrame_ = true;
        }
    }
    void Clear()
    {
        bytes_.clear();
        hasPresentationTime_ = false;
        presentationTimeUs_ = 0;
        failedCurrentFrame_ = false;
    }

private:
    std::vector<uint8_t> bytes_;
    int64_t presentationTimeUs_ = 0;
    bool hasPresentationTime_ = false;
    bool failedCurrentFrame_ = false;
};

} // namespace oxr::quest_decoder

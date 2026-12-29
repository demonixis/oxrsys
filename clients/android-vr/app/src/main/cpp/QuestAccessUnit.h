// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <Protocol.h>

#include <cstddef>
#include <cstdint>
#include <vector>

namespace oxr::quest_decoder
{

// Parameter sets, SEI and the like are not slices. Data without a start code counts as a slice, so that it goes to
// the decoder at once.
inline bool IsSliceNal(const uint8_t* data, size_t size, protocol::VideoCodec codec)
{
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
    // Returns false for a slice: the caller submits Bytes() and the slice together. What is held for a frame whose
    // slice never came is dropped, because every keyframe brings its own parameter sets.
    bool Hold(const uint8_t* data, size_t size, int64_t presentationTimeUs, protocol::VideoCodec codec)
    {
        if (presentationTimeUs != presentationTimeUs_)
        {
            bytes_.clear();
            presentationTimeUs_ = presentationTimeUs;
        }
        if (IsSliceNal(data, size, codec))
        {
            return false;
        }
        bytes_.insert(bytes_.end(), data, data + size);
        return true;
    }

    const std::vector<uint8_t>& Bytes() const { return bytes_; }
    void Clear() { bytes_.clear(); }

private:
    std::vector<uint8_t> bytes_;
    int64_t presentationTimeUs_ = 0;
};

} // namespace oxr::quest_decoder

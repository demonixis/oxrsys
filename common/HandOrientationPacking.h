// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace oxr
{
namespace protocol
{

namespace detail
{
constexpr float kSmallestThreeMaxAbs = 0.70710678118654752440f; // 1 / sqrt(2)
constexpr int32_t kSmallestThreeQuantMax = 511;                 // 10-bit signed symmetric [-511, +511]
constexpr float kSmallestThreeQuantScale =
    static_cast<float>(kSmallestThreeQuantMax) / kSmallestThreeMaxAbs;
constexpr float kSmallestThreeDequantScale =
    kSmallestThreeMaxAbs / static_cast<float>(kSmallestThreeQuantMax);

inline uint32_t EncodeSigned10Bit(float value)
{
    const float clamped = std::clamp(value, -kSmallestThreeMaxAbs, kSmallestThreeMaxAbs);
    const int32_t quantized = std::clamp(
        static_cast<int32_t>(std::lround(clamped * kSmallestThreeQuantScale)),
        -kSmallestThreeQuantMax,
        kSmallestThreeQuantMax);
    return static_cast<uint32_t>(quantized) & 0x3FFu;
}

inline float DecodeSigned10Bit(uint32_t bits)
{
    const uint32_t masked = bits & 0x3FFu;
    const int32_t signedValue = (masked >= 512u)
        ? (static_cast<int32_t>(masked) - 1024)
        : static_cast<int32_t>(masked);
    const int32_t clamped = std::clamp(signedValue, -kSmallestThreeQuantMax, kSmallestThreeQuantMax);
    return static_cast<float>(clamped) * kSmallestThreeDequantScale;
}
} // namespace detail

// Smallest-three 32-bit unit quaternion packing.
// Bit layout (identical in C++ and Swift):
// - Bits [31:30]: (3 - largestIndex) where x=0, y=1, z=2, w=3, so identity (0, 0, 0, 1) packs to 0.
// - Bits [29:20], [19:10], [9:0]: three 10-bit two's-complement signed components in [-511, +511]
//   covering [-1/sqrt(2), +1/sqrt(2)] in ascending (x, y, z, w) index order.
inline uint32_t PackSmallestThreeQuaternion(float x, float y, float z, float w)
{
    const float lenSq = x * x + y * y + z * z + w * w;
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z) || !std::isfinite(w) ||
        !(lenSq > 1e-12f))
    {
        return 0u; // Identity (0, 0, 0, 1)
    }

    const float invLen = 1.0f / std::sqrt(lenSq);
    float components[4] = {x * invLen, y * invLen, z * invLen, w * invLen};

    uint32_t largestIndex = 0u;
    float maxAbs = std::fabs(components[0]);
    for (uint32_t i = 1u; i < 4u; ++i)
    {
        const float absVal = std::fabs(components[i]);
        if (absVal > maxAbs)
        {
            maxAbs = absVal;
            largestIndex = i;
        }
    }

    // Canonicalize hemisphere so q and -q pack identically and the dropped component is positive.
    if (components[largestIndex] < 0.0f)
    {
        for (float& c : components)
        {
            c = -c;
        }
    }

    uint32_t encoded[3] = {};
    uint32_t outIdx = 0u;
    for (uint32_t i = 0u; i < 4u; ++i)
    {
        if (i == largestIndex)
        {
            continue;
        }
        encoded[outIdx++] = detail::EncodeSigned10Bit(components[i]);
    }

    const uint32_t encodedIndex = 3u - largestIndex;
    return (encodedIndex << 30u) | (encoded[0] << 20u) | (encoded[1] << 10u) | encoded[2];
}

inline void UnpackSmallestThreeQuaternion(uint32_t packed, float& x, float& y, float& z, float& w)
{
    const uint32_t largestIndex = 3u - ((packed >> 30u) & 0x3u);
    const float decoded[3] = {
        detail::DecodeSigned10Bit(packed >> 20u),
        detail::DecodeSigned10Bit(packed >> 10u),
        detail::DecodeSigned10Bit(packed),
    };

    const float sumSq = decoded[0] * decoded[0] + decoded[1] * decoded[1] + decoded[2] * decoded[2];
    const float largest = (sumSq < 1.0f) ? std::sqrt(1.0f - sumSq) : 0.0f;

    float components[4] = {};
    uint32_t inIdx = 0u;
    for (uint32_t i = 0u; i < 4u; ++i)
    {
        components[i] = (i == largestIndex) ? largest : decoded[inIdx++];
    }

    const float lenSq = components[0] * components[0] + components[1] * components[1] +
                        components[2] * components[2] + components[3] * components[3];
    if (lenSq > 0.0f)
    {
        const float invLen = 1.0f / std::sqrt(lenSq);
        x = components[0] * invLen;
        y = components[1] * invLen;
        z = components[2] * invLen;
        w = components[3] * invLen;
    }
    else
    {
        x = 0.0f;
        y = 0.0f;
        z = 0.0f;
        w = 1.0f;
    }
}

} // namespace protocol
} // namespace oxr

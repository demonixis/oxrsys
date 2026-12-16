// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace oxr::quest_refresh
{

// xrRequestDisplayRefreshRateFB only starts a change: a Quest 3 still reads back the old rate right
// after it and took 100 to 206 ms to switch in our starts. The headset may also ignore the request, so
// the wait is bounded and the rate the display really has is reported either way.
constexpr int64_t SettleTimeoutMs = 500;

inline uint32_t RoundToHz(float refreshRate)
{
    return static_cast<uint32_t>(std::max(1.0f, std::round(refreshRate)));
}

// requestedHz is 0 when no rate change was requested.
inline bool IsSettled(uint32_t requestedHz, uint32_t activeHz, int64_t waitedMs)
{
    return requestedHz == 0 || activeHz == requestedHz || waitedMs >= SettleTimeoutMs;
}

} // namespace oxr::quest_refresh

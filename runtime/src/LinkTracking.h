// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <Protocol.h>

namespace qb
{
class Session;
struct DeviceInput;
}

namespace oxrsys::link
{
// Link poses are relative to eye level. Until the headset supplies the floor,
// use the runtime's nominal eye height in both directions. LOCAL is recentered
// by InputManager, which also handles the user's manual floor calibration.
inline constexpr float LinkEyeHeightM = 1.6f;

bool BuildTrackingPacket(const qb::Session& session, oxr::protocol::TrackingPacket& packet,
                         bool isInputFresh, const qb::DeviceInput* legacyInput = nullptr);
} // namespace oxrsys::link

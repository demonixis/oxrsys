// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "QuestHudStream.h"
#include <openxr/openxr.h>
#include <optional>
#include <vector>

namespace oxr
{
class QuestHudLayer
{
public:
    void Reset();
    bool Submit(XrSession session, XrSpace viewSpace, XrTime time,
                const XrCompositionLayerBaseHeader* (&layers)[3], uint32_t& count);
    void OnEndFrame(XrResult result);

private:
    bool Create(XrSession session);
    bool Upload();
    bool Unsupported();

    QuestHudStream stream_;
    QuestHudStream::Frame frame_;
    QuestHudStream::Stamp submitted_;
    bool needsAck_ = false;
    XrCompositionLayerQuad quad_{XR_TYPE_COMPOSITION_LAYER_QUAD};
    std::vector<uint32_t> textures_;
    std::optional<uint32_t> acquired_;
    bool unsupported_ = false;
};
} // namespace oxr

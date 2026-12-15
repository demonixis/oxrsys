// SPDX-License-Identifier: MPL-2.0

#pragma once

#import <Metal/Metal.h>

#include "QuestShellInteraction.h"
#include <openxr/openxr.h>

class LinkHomeScene
{
public:
    LinkHomeScene() = default;
    ~LinkHomeScene();
    LinkHomeScene(const LinkHomeScene&) = delete;
    LinkHomeScene& operator=(const LinkHomeScene&) = delete;

    bool Initialize(id<MTLDevice> device, MTLPixelFormat format);
    void Reset();
    void Update(const XrView* views, const XrPosef* controllers, const bool* active, const float* triggers);
    bool ShouldExit() const { return exit_; }
    void Draw(id<MTLRenderCommandEncoder> encoder, const XrView& view);

private:
    void Recenter(const XrView* views);
    struct Pointer
    {
        oxr::quest_shell::ControllerClickState click{true};
        oxr::quest_shell::Ray ray{};
        oxr::quest_shell::ButtonHit hit{};
        bool active = false;
    };

    id<MTLRenderPipelineState> pipeline_ = nil;
    id<MTLTexture> labels_ = nil;
    oxr::quest_shell::PanelLayout panel_{};
    Pointer pointers_[2]{};
    bool centered_ = false;
    bool exit_ = false;
};

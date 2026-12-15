// SPDX-License-Identifier: MPL-2.0

#include "LinkHomeScene.h"

#include <catch2/catch_test_macros.hpp>

#include <cmath>
#include <cstdint>

namespace
{
struct ShellInput
{
    XrView views[2]{};
    XrPosef controllers[2]{};
    bool active[2]{};
    float triggers[2]{};

    ShellInput()
    {
        for (int hand = 0; hand < 2; ++hand)
        {
            const float side = hand ? 1.f : -1.f;
            views[hand].type = XR_TYPE_VIEW;
            views[hand].pose = {{0, 0, 0, 1}, {side * 0.032f, 1.6f, 0}};
            views[hand].fov = {std::atan(-1.f + side * 0.1f), std::atan(1.f + side * 0.1f),
                               std::atan(1.f), std::atan(-1.f)};
            // Aim straight ahead at the respective RESET and Exit Link centres.
            controllers[hand] = {{0, 0, 0, 1}, {side * 0.19f, 1.445f, -0.3f}};
        }
    }

    void Update(LinkHomeScene& scene, float left, float right)
    {
        triggers[0] = left;
        triggers[1] = right;
        scene.Update(views, controllers, active, triggers);
    }
};

TEST_CASE("Link Home requires a fresh trigger press after controller loss and game return", "[link][home]")
{
    LinkHomeScene scene;
    ShellInput input;
    input.Update(scene, 0, 1);
    CHECK_FALSE(scene.ShouldExit());
    input.active[1] = true;
    input.Update(scene, 0, 1);
    CHECK_FALSE(scene.ShouldExit());
    input.Update(scene, 0, 0);
    input.active[1] = false;
    input.Update(scene, 0, 1);
    CHECK_FALSE(scene.ShouldExit());
    input.active[1] = true;
    input.Update(scene, 0, 1);
    input.Update(scene, 0, 0.4f);
    input.Update(scene, 0, 1);
    CHECK_FALSE(scene.ShouldExit());
    input.Update(scene, 0, 0.35f);
    input.Update(scene, 0, 0.54f);
    CHECK_FALSE(scene.ShouldExit());
    input.Update(scene, 0, 0.55f);
    input.Update(scene, 0, 0);
    REQUIRE(scene.ShouldExit());

    scene.Reset();
    REQUIRE_FALSE(scene.ShouldExit());
    for (auto& view : input.views)
        view.pose.position.x += 1;
    input.controllers[1].position.x += 1;
    input.Update(scene, 0, 1);
    CHECK_FALSE(scene.ShouldExit());
    input.Update(scene, 0, 0);
    input.Update(scene, 0, 1);
    CHECK(scene.ShouldExit());
}

TEST_CASE("Link Home RESET moves the world-anchored panel to the current head position", "[link][home]")
{
    LinkHomeScene scene;
    ShellInput input;
    input.active[0] = true;
    input.Update(scene, 0, 0);
    for (auto& view : input.views)
        view.pose.position.x += 1;
    SECTION("Moving the head alone leaves the original buttons in place")
    {
        input.controllers[0].position.x = 0.19f;
        input.Update(scene, 1, 0);
    }
    SECTION("RESET moves the buttons and holding the trigger cannot activate another one")
    {
        input.Update(scene, 1, 0);
        CHECK_FALSE(scene.ShouldExit());
        input.controllers[0].position.x = 0.19f;
        input.Update(scene, 0, 0);
        input.Update(scene, 1, 0);
        CHECK_FALSE(scene.ShouldExit());
        input.controllers[0].position.x += 1;
        input.Update(scene, 1, 0);
        CHECK_FALSE(scene.ShouldExit());
        input.Update(scene, 0, 0);
        input.Update(scene, 1, 0);
    }
    CHECK(scene.ShouldExit());
}

TEST_CASE("Link Home renders stereo text, floor grid and an active controller target", "[link][home][metal]")
{
    @autoreleasepool
    {
        id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
        REQUIRE(device != nil);
        id<MTLCommandQueue> queue = [[device newCommandQueue] autorelease];
        REQUIRE(queue != nil);
        constexpr auto format = MTLPixelFormatBGRA8Unorm_sRGB;
        constexpr NSUInteger size = 512;
        auto* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                      width:size height:size mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
        id<MTLTexture> output = [[device newTextureWithDescriptor:desc] autorelease];
        id<MTLBuffer> pixels = [[device newBufferWithLength:size * size * 4
                                                    options:MTLResourceStorageModeShared] autorelease];
        REQUIRE(output != nil);
        REQUIRE(pixels != nil);
        LinkHomeScene scene;
        REQUIRE(scene.Initialize(device, format));
        ShellInput input;
        input.Update(scene, 0, 0);
        auto draw = [&](int eye) {
            auto* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = output;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            auto commands = [queue commandBuffer];
            auto encoder = [commands renderCommandEncoderWithDescriptor:pass];
            REQUIRE(encoder != nil);
            scene.Draw(encoder, input.views[eye]);
            [encoder endEncoding];
            auto blit = [commands blitCommandEncoder];
            REQUIRE(blit != nil);
            [blit copyFromTexture:output sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(size, size, 1) toBuffer:pixels destinationOffset:0
           destinationBytesPerRow:size * 4 destinationBytesPerImage:size * size * 4];
            [blit endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
            const auto* bgra = static_cast<const uint8_t*>(pixels.contents);
            int glyphs = 0, grid = 0, blue = 0;
            double sumX = 0;
            for (NSUInteger y = 0; y < size; ++y)
            {
                for (NSUInteger x = 0; x < size; ++x)
                {
                    const auto* p = bgra + 4 * (y * size + x);
                    if (p[1] > 190 && y > 200 && y < 275)
                    {
                        sumX += x;
                        ++glyphs;
                    }
                    if (y > 380 && p[1] > 75)
                        ++grid;
                    if (y > 280 && y < 310 && x > 300 && x < 380 && p[0] > 225 && p[0] > p[2] + 75)
                        ++blue;
                }
            }
            REQUIRE(glyphs > 100);
            CHECK(grid > 100);
            CHECK((blue > 0) == input.active[1]);
            return sumX / glyphs;
        };
        const double left = draw(0);
        const double right = draw(1);
        // A 64 mm stereo baseline and 0.2 tangent offset at a one-metre panel.
        CHECK(std::abs(left - right - 0.264 * size * 0.5) < 3);
        input.active[1] = true;
        input.Update(scene, 0, 0);
        draw(0);
    }
}
} // namespace

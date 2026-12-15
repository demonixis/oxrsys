// SPDX-License-Identifier: MPL-2.0

#include "Config.h"
#include "LinkHomeScene.h"
#include "LinkServer.h"
#include "RuntimeStatus.h"

#include <simd/simd.h>
#include <unistd.h>
#include <algorithm>
#include <array>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <thread>

namespace
{
using namespace std::chrono_literals;
using namespace oxr::protocol;
using oxrsys::link::LinkServer;

volatile std::sig_atomic_t stopping = 0;
constexpr MTLPixelFormat format = MTLPixelFormatBGRA8Unorm_sRGB;

XrPosef Pose(const float* position, const float* rotation)
{
    return {{rotation[0], rotation[1], rotation[2], rotation[3]}, {position[0], position[1], position[2]}};
}

void UpdateScene(LinkHomeScene& scene, const TrackingPacket& packet, XrView* views)
{
    const auto head = Pose(packet.headPosition, packet.headOrientation);
    const auto& q = head.orientation;
    const auto rotation = simd_normalize(simd_quaternion(q.x, q.y, q.z, q.w));
    const auto right = simd_act(rotation, simd_make_float3(1, 0, 0));
    const float ipd = packet.ipd > 0 ? packet.ipd : 0.0635f;
    const float* f = packet.eyeFov;
    const XrFovf left = f[0] < 0 ? XrFovf{f[0], f[1], f[2], f[3]} : XrFovf{-0.87f, 0.87f, 0.87f, -0.87f};
    for (int i = 0; i < 2; ++i)
    {
        const auto offset = right * (i ? ipd * 0.5f : -ipd * 0.5f);
        views[i].pose = head;
        views[i].pose.position.x += offset.x;
        views[i].pose.position.y += offset.y;
        views[i].pose.position.z += offset.z;
        views[i].fov = i ? XrFovf{-left.angleRight, -left.angleLeft, left.angleUp, left.angleDown} : left;
    }
    const XrPosef controllers[] = {Pose(packet.leftControllerPos, packet.leftControllerRot),
                                    Pose(packet.rightControllerPos, packet.rightControllerRot)};
    const bool active[] = {(packet.trackingFlags & TRACKING_FLAG_LEFT_CONTROLLER_ACTIVE) != 0,
                           (packet.trackingFlags & TRACKING_FLAG_RIGHT_CONTROLLER_ACTIVE) != 0};
    const float triggers[] = {packet.leftTrigger, packet.rightTrigger};
    scene.Update(views, controllers, active, triggers);
}

bool CreateEye(FrameImageSource& eye, id<MTLDevice> device, uint32_t width, uint32_t height)
{
    auto* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    if (!texture)
        return false;
    eye.image = std::shared_ptr<void>((void*)texture, [](void* value) { [(id)value release]; });
    eye.imageWidth = eye.sourceWidth = width;
    eye.imageHeight = eye.sourceHeight = height;
    return true;
}

bool Draw(LinkHomeScene& scene, const XrView* views, FrameSource& frame, id<MTLCommandQueue> queue)
{
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    for (int i = 0; i < 2; ++i)
    {
        auto& eye = i ? frame.right : frame.left;
        const auto& fov = views[i].fov;
        eye.fov[0] = fov.angleLeft;
        eye.fov[1] = fov.angleRight;
        eye.fov[2] = fov.angleUp;
        eye.fov[3] = fov.angleDown;
        auto* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = (id<MTLTexture>)eye.image.get();
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
        if (!encoder)
            return false;
        scene.Draw(encoder, views[i]);
        [encoder endEncoding];
    }
    // Only the standalone room's drawing thread waits. No XR submission,
    // sensor reader or encoder callback ever waits on this command buffer.
    [buffer commit];
    [buffer waitUntilCompleted];
    return buffer.status == MTLCommandBufferStatusCompleted;
}

int Run(const char* path, pid_t parent)
{
    id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
    id<MTLCommandQueue> queue = [[device newCommandQueue] autorelease];
    LinkHomeScene scene;
    if (!queue || !scene.Initialize(device, format))
        return 1;

    uint32_t width, height;
    RenderBaseEyeResolution(width, height);
    const float scale = std::min({1.f, 960.f / width, 1088.f / height});
    std::array<FrameSource, 3> slots;
    for (auto& frame : slots)
        if (!CreateEye(frame.left, device, width * scale, height * scale) ||
            !CreateEye(frame.right, device, width * scale, height * scale))
            return 1;

    LinkServer server(LinkServer::Role::Home, path);
    server.SetGraphicsContext(GraphicsContext::Metal(device, queue));
    RuntimeStatus::SetApplicationName("OXRSys Home");
    if (!server.Start(width, height, 72))
        return 1;
    using Clock = std::chrono::steady_clock;
    auto next = Clock::now();
    bool drawing = false;
    bool ok = true;
    while (!stopping && getppid() == parent)
    {
        @autoreleasepool
        {
            TrackingPacket packet{};
            if (!server.IsClientConnected() || server.IsGameActive() ||
                !server.GetTrackingReceiver()->GetFreshPose(packet))
            {
                if (drawing)
                    scene.Reset();
                drawing = false;
                std::this_thread::sleep_for(10ms);
                next = Clock::now();
                continue;
            }
            drawing = true;
            XrView views[2]{{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
            UpdateScene(scene, packet, views);
            if (scene.ShouldExit())
                break;
            // Keep each pair immutable while the encoder owns a reference.
            for (auto& frame : slots)
            {
                if (frame.left.image.use_count() != 1 || frame.right.image.use_count() != 1)
                    continue;
                ok = Draw(scene, views, frame, queue);
                if (ok)
                    server.SendFrame(frame, packet.headOrientation, packet.headPosition);
                break;
            }
            if (!ok)
                break;
            next = std::max(next + 1'000'000'000ns / server.GetTargetRefreshRateHz(), Clock::now());
            std::this_thread::sleep_until(next);
        }
    }
    const bool stopped = server.Stop();
    RuntimeStatus::ClearApplicationName();
    return ok && stopped ? 0 : 1;
}
} // namespace

int main()
{
    const auto parent = getppid();
    const char* path = std::getenv("OXRSYS_LINK_HOME_HOST");
    if (parent <= 1 || !path || !*path || std::getenv("OXRSYS_LINK_HOME_CLIENT"))
        return 1;
    std::signal(SIGINT, [](int) { stopping = 1; });
    std::signal(SIGTERM, [](int) { stopping = 1; });
    @autoreleasepool
    {
        return Run(path, parent);
    }
}

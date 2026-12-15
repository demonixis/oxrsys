// SPDX-License-Identifier: MPL-2.0

#import <Metal/Metal.h>

#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>

#include <algorithm>
#include <atomic>
#include <charconv>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <string_view>
#include <thread>
#include <vector>

namespace
{
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;
volatile std::sig_atomic_t interrupted = 0;
std::atomic<bool> gpuFailed{false};
constexpr auto stereo = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
constexpr auto format = MTLPixelFormatBGRA8Unorm_sRGB;

// Trace a stationary scene in stage space. Each eye uses its own asymmetric
// frustum and predicted pose. No animation or head-locked reference objects.
constexpr const char* scene = R"metal(
#include <metal_stdlib>
using namespace metal;
struct Vertex { float4 position [[position]]; float2 uv; };
vertex Vertex triangle(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * 2 - 1, 0, 1), uv};
}

void box(float3 eye, float3 ray, float3 center, float3 halfSize, float3 tint,
         thread float& distance, thread float3& color) {
    float3 local = eye - center;
    float3 inv = sign(ray) / max(abs(ray), float3(1e-6));
    float3 a = (-halfSize - local) * inv, b = (halfSize - local) * inv;
    float3 nearPlane = min(a, b), farPlane = max(a, b);
    float t = max(nearPlane.x, max(nearPlane.y, nearPlane.z));
    if (t <= 0 || t >= distance || t > min(farPlane.x, min(farPlane.y, farPlane.z))) return;
    distance = t;
    float light = t == nearPlane.y ? 1.0 : (t == nearPlane.x ? 0.54 : 0.82);
    color = tint * light;
}

struct Camera { float4 eye, orientation, tangents; };
fragment float4 world(Vertex v [[stage_in]], constant Camera& camera [[buffer(0)]]) {
    float3 ray = normalize(float3(mix(camera.tangents.xz, camera.tangents.yw, v.uv), -1));
    float4 q = camera.orientation;
    ray += 2.0 * cross(q.xyz, cross(q.xyz, ray) + q.w * ray);
    float3 eye = camera.eye.xyz;
    float3 horizon = float3(0.13, 0.29, 0.50);
    float3 color = mix(horizon, float3(0.012, 0.035, 0.10), smoothstep(0.0, 0.85, ray.y));
    float distance = eye.y / max(-ray.y, 0.0001);
    float2 floorUV = (eye + distance * ray).xz;
    float2 edge = abs(fract(floorUV + 0.5) - 0.5) / max(fwidth(floorUV), float2(0.005));
    float grid = 1.0 - smoothstep(0.0, 1.5, min(edge.x, edge.y));
    float3 floorTint = mix(float3(0.016, 0.05, 0.11), float3(0.1, 0.54, 0.87), grid);
    if (ray.y < 0) color = mix(floorTint, horizon, smoothstep(4.0, 18.0, distance));
    box(eye, ray, float3(-1.65, 0.85, -3.2), float3(0.24, 0.85, 0.24),
        float3(0.07, 0.87, 0.62), distance, color);
    box(eye, ray, float3(1.65, 0.56, -2.6), float3(0.38, 0.56, 0.38),
        float3(0.65, 0.27, 1), distance, color);
    float2x2 yaw = float2x2(float2(0.8, 0.6), float2(-0.6, 0.8));
    eye.z += 2.35;
    eye.xz = yaw * eye.xz;
    ray.xz = yaw * ray.xz;
    box(eye, ray, float3(0, 1.4, 0), float3(0.34), float3(1, 0.25, 0.025), distance, color);
    return float4(color, 1);
}
)metal";

bool Check(XrResult result, const char* operation)
{
    if (XR_SUCCEEDED(result))
        return true;
    std::fprintf(stderr, "%s failed (%d).\n", operation, int(result));
    return false;
}

#define XR_STEP(call) do { if (!Check((call), #call)) return false; } while (false)

struct App
{
    XrInstance instance = XR_NULL_HANDLE;
    XrSession session = XR_NULL_HANDLE;
    XrSpace space = XR_NULL_HANDLE;
    XrSwapchain swapchain = XR_NULL_HANDLE;
    XrExtent2Di size{};
    std::vector<XrSwapchainImageMetalKHR> images;
    id<MTLCommandQueue> queue = nil;
    id<MTLRenderPipelineState> pipeline = nil;
    unsigned submitted = 0, skipped = 0;

    ~App()
    {
        if (swapchain) xrDestroySwapchain(swapchain);
        if (space) xrDestroySpace(space);
        if (session) xrDestroySession(session);
        if (instance) xrDestroyInstance(instance);
        [pipeline release];
        [queue release];
    }

    bool Initialize()
    {
        XrInstanceCreateInfo info{XR_TYPE_INSTANCE_CREATE_INFO};
        std::strcpy(info.applicationInfo.applicationName, "OXRSys Link Video Test");
        info.applicationInfo.apiVersion = XR_CURRENT_API_VERSION;
        const char* extension = XR_KHR_METAL_ENABLE_EXTENSION_NAME;
        info.enabledExtensionCount = 1;
        info.enabledExtensionNames = &extension;
        XR_STEP(xrCreateInstance(&info, &instance));
        XrSystemGetInfo systemInfo{XR_TYPE_SYSTEM_GET_INFO};
        systemInfo.formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY;
        XrSystemId system = XR_NULL_SYSTEM_ID;
        XR_STEP(xrGetSystem(instance, &systemInfo, &system));
        PFN_xrVoidFunction function = nullptr;
        XR_STEP(xrGetInstanceProcAddr(instance, "xrGetMetalGraphicsRequirementsKHR", &function));
        XrGraphicsRequirementsMetalKHR requirements{XR_TYPE_GRAPHICS_REQUIREMENTS_METAL_KHR};
        XR_STEP(reinterpret_cast<PFN_xrGetMetalGraphicsRequirementsKHR>(function)(instance, system, &requirements));
        id<MTLDevice> device = (__bridge id<MTLDevice>)requirements.metalDevice;
        queue = [device newCommandQueue];
        NSError* error = nil;
        id<MTLLibrary> library = [[device newLibraryWithSource:@(scene) options:nil error:&error] autorelease];
        if (library)
        {
            auto* desc = [[MTLRenderPipelineDescriptor new] autorelease];
            desc.vertexFunction = [[library newFunctionWithName:@"triangle"] autorelease];
            desc.fragmentFunction = [[library newFunctionWithName:@"world"] autorelease];
            desc.colorAttachments[0].pixelFormat = format;
            pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        }
        if (!pipeline || !queue)
        {
            std::fprintf(stderr, "Metal setup failed. %s\n", error ? error.localizedDescription.UTF8String : "");
            return false;
        }
        XrGraphicsBindingMetalKHR binding{XR_TYPE_GRAPHICS_BINDING_METAL_KHR};
        binding.commandQueue = (__bridge void*)queue;
        XrSessionCreateInfo sessionInfo{XR_TYPE_SESSION_CREATE_INFO, &binding};
        sessionInfo.systemId = system;
        XR_STEP(xrCreateSession(instance, &sessionInfo, &session));
        XrReferenceSpaceCreateInfo reference{XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
        reference.referenceSpaceType = XR_REFERENCE_SPACE_TYPE_STAGE;
        reference.poseInReferenceSpace.orientation.w = 1;
        XR_STEP(xrCreateReferenceSpace(session, &reference, &space));

        XrViewConfigurationView views[2]{{XR_TYPE_VIEW_CONFIGURATION_VIEW}, {XR_TYPE_VIEW_CONFIGURATION_VIEW}};
        uint32_t count = 0;
        XR_STEP(xrEnumerateViewConfigurationViews(instance, system, stereo, 2, &count, views));
        if (count != 2)
            return false;
        XrSwapchainCreateInfo swap{XR_TYPE_SWAPCHAIN_CREATE_INFO};
        swap.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
        swap.format = format;
        swap.sampleCount = swap.faceCount = swap.mipCount = 1;
        swap.arraySize = 2;
        swap.width = std::min(960u, views[0].recommendedImageRectWidth);
        swap.height = std::min(1040u, views[0].recommendedImageRectHeight);
        size = {int32_t(swap.width), int32_t(swap.height)};
        XR_STEP(xrCreateSwapchain(session, &swap, &swapchain));
        XR_STEP(xrEnumerateSwapchainImages(swapchain, 0, &count, nullptr));
        images.resize(count, {XR_TYPE_SWAPCHAIN_IMAGE_METAL_KHR});
        XR_STEP(xrEnumerateSwapchainImages(swapchain, count, &count,
                                           reinterpret_cast<XrSwapchainImageBaseHeader*>(images.data())));
        std::printf("Metal stereo test, %d x %d per eye. Headset display is unverified.\n", size.width, size.height);
        return true;
    }

    bool Render(XrTime time, XrCompositionLayerProjectionView* projection, bool& drawn)
    {
        XrViewLocateInfo locate{XR_TYPE_VIEW_LOCATE_INFO, nullptr, stereo, time, space};
        XrViewState state{XR_TYPE_VIEW_STATE};
        XrView views[2]{{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
        uint32_t count = 0;
        XR_STEP(xrLocateViews(session, &locate, &state, 2, &count, views));
        constexpr auto valid = XR_VIEW_STATE_POSITION_VALID_BIT | XR_VIEW_STATE_ORIENTATION_VALID_BIT;
        if (count != 2 || (state.viewStateFlags & valid) != valid)
            return true;
        uint32_t index = 0;
        XrSwapchainImageAcquireInfo acquire{XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO};
        XR_STEP(xrAcquireSwapchainImage(swapchain, &acquire, &index));
        XrSwapchainImageWaitInfo wait{XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, nullptr, 1'000'000'000};
        const auto result = xrWaitSwapchainImage(swapchain, &wait);
        if (result == XR_TIMEOUT_EXPIRED)
        {
            std::fputs("Timed out waiting for the swapchain image.\n", stderr);
            return false;
        }
        XR_STEP(result);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        for (uint32_t i = 0; i < 2; ++i)
        {
            const auto& [type, next, pose, fov] = views[i];
            projection[i] = {XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW, nullptr, pose, fov,
                             {swapchain, {{0, 0}, size}, i}};
            const float camera[] = {
                pose.position.x, pose.position.y, pose.position.z, 1,
                pose.orientation.x, pose.orientation.y, pose.orientation.z, pose.orientation.w,
                std::tan(fov.angleLeft), std::tan(fov.angleRight), std::tan(fov.angleDown), std::tan(fov.angleUp)
            };
            auto* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            auto* target = pass.colorAttachments[0];
            target.texture = (__bridge id<MTLTexture>)images[index].texture;
            target.slice = i;
            target.loadAction = MTLLoadActionDontCare;
            target.storeAction = MTLStoreActionStore;
            auto encoder = [commands renderCommandEncoderWithDescriptor:pass];
            if (!encoder)
            {
                std::fputs("Could not begin the Metal render pass.\n", stderr);
                break;
            }
            [encoder setRenderPipelineState:pipeline];
            [encoder setFragmentBytes:camera length:sizeof(camera) atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
            drawn = i == 1;
        }
        if (drawn)
        {
            [commands addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
                if (buffer.status == MTLCommandBufferStatusError)
                    gpuFailed.store(true);
            }];
            [commands commit];
        }
        XrSwapchainImageReleaseInfo release{XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
        XR_STEP(xrReleaseSwapchainImage(swapchain, &release));
        return drawn;
    }

    bool Frame()
    {
        XrFrameState state{XR_TYPE_FRAME_STATE};
        XrFrameWaitInfo wait{XR_TYPE_FRAME_WAIT_INFO};
        XR_STEP(xrWaitFrame(session, &wait, &state));
        XrFrameBeginInfo begin{XR_TYPE_FRAME_BEGIN_INFO};
        XR_STEP(xrBeginFrame(session, &begin));
        XrCompositionLayerProjectionView views[2]{};
        bool drawn = false;
        const bool ok = !state.shouldRender || Render(state.predictedDisplayTime, views, drawn);
        XrCompositionLayerProjection layer{XR_TYPE_COMPOSITION_LAYER_PROJECTION, nullptr, 0, space, 2, views};
        const auto* base = reinterpret_cast<const XrCompositionLayerBaseHeader*>(&layer);
        XrFrameEndInfo end{XR_TYPE_FRAME_END_INFO, nullptr, state.predictedDisplayTime, XR_ENVIRONMENT_BLEND_MODE_OPAQUE};
        end.layerCount = ok && drawn ? 1 : 0;
        end.layers = end.layerCount ? &base : nullptr;
        XR_STEP(xrEndFrame(session, &end));
        if (end.layerCount)
        {
            if (++submitted == 1)
                std::puts("First stereo xrEndFrame succeeded. This confirms host submission only.");
        }
        else
            ++skipped;
        return ok;
    }

    bool Run(unsigned seconds)
    {
        const auto start = Clock::now();
        auto deadline = start + std::chrono::seconds(seconds);
        bool running = false, stopping = false;
        while (true)
        {
            @autoreleasepool
            {
                XrEventDataBuffer event{XR_TYPE_EVENT_DATA_BUFFER};
                const auto result = xrPollEvent(instance, &event);
                if (result == XR_SUCCESS)
                {
                    if (event.type == XR_TYPE_EVENT_DATA_INSTANCE_LOSS_PENDING)
                        return false;
                    if (event.type != XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED)
                        continue;
                    const auto state = reinterpret_cast<const XrEventDataSessionStateChanged*>(&event)->state;
                    if (state == XR_SESSION_STATE_READY)
                    {
                        XrSessionBeginInfo begin{XR_TYPE_SESSION_BEGIN_INFO, nullptr, stereo};
                        XR_STEP(xrBeginSession(session, &begin));
                        running = true;
                    }
                    if (state == XR_SESSION_STATE_LOSS_PENDING)
                        return false;
                    if (state == XR_SESSION_STATE_STOPPING)
                    {
                        XR_STEP(xrEndSession(session));
                        break;
                    }
                    if (state == XR_SESSION_STATE_EXITING)
                        break;
                    continue;
                }
                XR_STEP(result);
                if (stopping && Clock::now() >= deadline)
                {
                    std::fputs("Timed out waiting for STOPPING.\n", stderr);
                    return false;
                }
                if (!stopping && (interrupted || Clock::now() >= deadline || gpuFailed.load()))
                {
                    if (!running)
                        break;
                    XR_STEP(xrRequestExitSession(session));
                    stopping = true;
                    deadline = Clock::now() + 2s;
                }
                if (!running || stopping)
                    std::this_thread::sleep_for(5ms);
                else if (!Frame())
                    return false;
            }
        }
        const auto elapsed = std::chrono::duration<double>(Clock::now() - start).count();
        std::printf("%u stereo submissions, %u empty frames in %.2f s (%.1f submissions/s).\n",
                    submitted, skipped, elapsed, submitted / std::max(elapsed, 0.001));
        if (gpuFailed.load())
            std::fputs("A Metal command buffer failed.\n", stderr);
        return submitted && !gpuFailed.load();
    }
};
} // namespace

int main(int argc, char** argv)
{
    unsigned seconds = 180;
    if (argc != 1)
    {
        const std::string_view input(argv[1]);
        const auto result = std::from_chars(input.begin(), input.end(), seconds);
        if (argc != 2 || result.ec != std::errc{} || result.ptr != input.end() || !seconds)
        {
            std::puts("Usage: oxrsys_link_video_test [seconds] (default 180). Press Ctrl+C to exit.");
            return input == "--help" && argc == 2 ? 0 : 1;
        }
    }
    std::signal(SIGINT, [](int) { interrupted = 1; });
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    @autoreleasepool
    {
        App app;
        return app.Initialize() && app.Run(seconds) ? 0 : 1;
    }
}

// SPDX-License-Identifier: MPL-2.0

#include "LinkHomeScene.h"

#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#include <simd/simd.h>

#include <cmath>
#include <cstdio>

namespace
{
using namespace oxr::quest_shell;

struct Scene
{
    simd_float4 eye, orientation, tangents, center, right;
    simd_float4 buttons[2], origins[2], directions[2];
};

// Intersect the stage floor, upright shell and controller rays in world space.
// The panel and hit testing use the same dimensions in metres.
constexpr const char* source = R"metal(
#include <metal_stdlib>
using namespace metal;
struct Scene {
    float4 eye, orientation, tangents, center, right;
    float4 buttons[2], origins[2], directions[2];
};
struct Vertex { float4 position [[position]]; float2 uv; };
vertex Vertex triangle(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * 2 - 1, 0, 1), uv};
}

float grid(float2 point, float2 footprint) {
    float2 d = abs(fract(point + 0.5) - 0.5) / max(footprint, float2(0.0001));
    return 1.0 - smoothstep(0.0, 1.15, min(d.x, d.y));
}

fragment float4 shell(Vertex v [[stage_in]], constant Scene& s [[buffer(0)]],
                      texture2d<float> labels [[texture(0)]]) {
    float3 ray = normalize(float3(mix(s.tangents.xz, s.tangents.yw, v.uv), -1));
    float4 q = s.orientation;
    ray += 2.0 * cross(q.xyz, cross(q.xyz, ray) + q.w * ray);
    float pixel = length(dfdx(ray));
    float3 eye = s.eye.xyz;
    float3 color = mix(float3(0.003, 0.007, 0.012), float3(0.012, 0.034, 0.045),
                       1.0 - smoothstep(0.0, 0.6, abs(ray.y)));
    float floorDistance = eye.y / max(-ray.y, 0.0001);
    float2 floorXZ = eye.xz + floorDistance * ray.xz;
    float2 footprint = fwidth(floorXZ);
    float extent = max(abs(floorXZ.x), abs(floorXZ.y));
    if (ray.y < 0 && floorDistance > 0 && extent < 4.0) {
        float minor = grid(floorXZ * 2, footprint * 2);
        float major = grid(floorXZ * 0.5, footprint * 0.5);
        color += float3(0.095, 0.19, 0.22) * (minor * 0.35 + major * 0.65);
    }

    float3 normal = cross(s.right.xyz, float3(0, 1, 0));
    float facing = -dot(ray, normal);
    float t = dot(eye - s.center.xyz, normal) / max(0.0001, facing);
    float3 point = eye + ray * t - s.center.xyz;
    float2 p = float2(dot(point, s.right.xyz), point.y);
    float2 size = float2(s.center.w, s.right.w);
    float2 uv = 0.5 + p / size * float2(1, -1);
    float2 offset = fwidth(uv) * 0.25;
    float depth = 1e5;
    if (facing > 0 && t > 0 && all(abs(p) <= size * 0.5)) {
        depth = t;
        float2 edge = size * 0.5 - abs(p);
        float3 border = float3(0.075, 0.26, 0.29);
        float3 surface = float3(0.009, 0.023, 0.031);
        if (min(edge.x, edge.y) < 0.003)
            surface = border;
        if (abs(p.y - 0.070) < 0.001 && abs(p.x) < 0.335)
            surface = border * 0.6;
        for (int i = 0; i < 2; ++i) {
            float4 b = s.buttons[i];
            if (all(abs(p - b.xy) <= b.zw * 0.5)) {
                bool hover = s.directions[0].w == i + 1 || s.directions[1].w == i + 1;
                surface = hover ? float3(0.033, 0.205, 0.226) : float3(0.019, 0.058, 0.072);
            }
        }
        constexpr sampler linearFilter(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 other = offset * float2(1, -1);
        float mask = 0.25 * (labels.sample(linearFilter, uv + offset).r + labels.sample(linearFilter, uv - offset).r
                           + labels.sample(linearFilter, uv + other).r + labels.sample(linearFilter, uv - other).r);
        float3 ink = p.y > 0.07 && p.x > 0.12 ? float3(0.27, 0.88, 0.78) : float3(0.80, 0.93, 0.89);
        color = mix(surface, ink, mask);
    }
    for (int hand = 0; hand < 2; ++hand) {
        float range = s.origins[hand].w;
        if (range <= 0) continue;
        float3 origin = s.origins[hand].xyz - eye, axis = s.directions[hand].xyz;
        float c = dot(ray, axis);
        float u = clamp((dot(origin, ray) * c - dot(origin, axis)) / max(1e-6, 1 - c*c), 0.0, range);
        float3 closest = origin + u * axis;
        float z = dot(closest, ray);
        if (z <= 0.01 || z > depth + 0.01) continue;
        float radius = u < 0.015 ? 0.012 : 0.0014;
        float d = length(closest - z * ray) - radius;
        if (s.directions[hand].w > 0)
            d = min(d, length(cross(origin + range * axis, ray)) - 0.008);
        float3 tint = hand == 0 ? float3(0.95, 0.33, 0.08) : float3(0.08, 0.54, 1.0);
        color = mix(color, tint, 1.0 - smoothstep(0.0, pixel * z, d));
    }
    return float4(color, 1);
}
)metal";

// Rasterize the static labels once. Placement and hover remain in panel space.
id<MTLTexture> MakeLabels(id<MTLDevice> device, const PanelLayout& panel)
{
    constexpr size_t width = 1560, height = 880;
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef context = CGBitmapContextCreate(nullptr, width, height, 8, width, gray, kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!context)
        return nil;
    CGContextClearRect(context, CGRectMake(0, 0, width, height));
    CGContextSetGrayFillColor(context, 1, 1);
    const CGFloat scale = width / panel.width;
    auto label = [&](NSString* title, float x, float y, float size, bool bold) {
        CTFontRef font = CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem,
                                                      scale * size, nullptr);
        NSDictionary* style = @{(id)kCTFontAttributeName: (id)font,
                                (id)kCTForegroundColorFromContextAttributeName: @YES};
        auto* text = [[NSAttributedString alloc] initWithString:title attributes:style];
        CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)text);
        CGFloat ascent = 0, descent = 0;
        double advance = CTLineGetTypographicBounds(line, &ascent, &descent, nullptr);
        CGContextSetTextPosition(context, width * 0.5 + scale * x - advance * 0.5,
                                 height * 0.5 + scale * y - (ascent - descent) * 0.5);
        CTLineDraw(line, context);
        CFRelease(line);
        [text release];
        CFRelease(font);
    };
    label(@"OXRSys Home", -0.137f, 0.138f, 0.056f, true);
    label(@"Link USB", 0.238f, 0.138f, 0.039f, true);
    label(@"Launch an app on your Mac", 0, -0.009f, 0.047f, false);
    for (const auto& button : panel.buttons)
        label(button.id == ButtonId::Reset ? @"RESET" : @"Exit Link", button.centerX, button.centerY, 0.039f, true);
    auto* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                  width:width height:height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0
                 withBytes:CGBitmapContextGetData(context) bytesPerRow:width];
    CGContextRelease(context);
    return texture;
}

Vec3 Forward(const XrQuaternionf& q)
{
    const auto rotation = simd_normalize(simd_quaternion(q.x, q.y, q.z, q.w));
    const auto f = simd_act(rotation, simd_make_float3(0, 0, -1));
    return {f.x, f.y, f.z};
}
} // namespace

LinkHomeScene::~LinkHomeScene()
{
    [labels_ release];
    [pipeline_ release];
}

bool LinkHomeScene::Initialize(id<MTLDevice> device, MTLPixelFormat format)
{
    NSError* error = nil;
    id<MTLLibrary> library = [[device newLibraryWithSource:@(source) options:nil error:&error] autorelease];
    if (library)
    {
        auto* desc = [[MTLRenderPipelineDescriptor new] autorelease];
        desc.vertexFunction = [[library newFunctionWithName:@"triangle"] autorelease];
        desc.fragmentFunction = [[library newFunctionWithName:@"shell"] autorelease];
        desc.colorAttachments[0].pixelFormat = format;
        pipeline_ = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    }
    if (!pipeline_)
    {
        std::fprintf(stderr, "Link Home Metal setup failed. %s\n", error.localizedDescription.UTF8String ?: "");
        return false;
    }
    labels_ = MakeLabels(device, MakeDefaultPanelLayout({}, {}, {}, {}, false));
    return labels_ != nil;
}

void LinkHomeScene::Reset()
{
    centered_ = false;
    exit_ = false;
    for (auto& pointer : pointers_)
        pointer = {};
}

void LinkHomeScene::Recenter(const XrView* views)
{
    const auto& left = views[0].pose;
    const auto& right = views[1].pose;
    auto f = Forward(left.orientation);
    const float length = std::hypot(f.x, f.z);
    f = length > 0.001f ? Vec3{f.x / length, 0, f.z / length} : Vec3{0, 0, -1};
    const Vec3 center{(left.position.x + right.position.x) * 0.5f + f.x,
                      (left.position.y + right.position.y) * 0.5f,
                      (left.position.z + right.position.z) * 0.5f + f.z};
    panel_ = MakeDefaultPanelLayout(center, {-f.z, 0, f.x}, {0, 1, 0}, {-f.x, 0, -f.z}, false);
    panel_.buttons[1].enabled = true; // Reuse the second rectangle for Exit Link.
    centered_ = true;
}

void LinkHomeScene::Update(const XrView* views, const XrPosef* controllers, const bool* active, const float* triggers)
{
    if (!centered_)
        Recenter(views);
    bool recenter = false;
    for (int hand = 0; hand < 2; ++hand)
    {
        auto& pointer = pointers_[hand];
        if (!active[hand])
        {
            pointer = {};
            continue;
        }
        const auto& pose = controllers[hand];
        pointer.active = true;
        pointer.ray = {{pose.position.x, pose.position.y, pose.position.z}, Forward(pose.orientation)};
        const auto result = UpdateController(panel_, pointer.ray, triggers[hand], &pointer.click);
        pointer.hit = result.hover;
        if (result.click == ButtonId::Reset)
            recenter = true;
        else if (result.click == panel_.buttons[1].id)
            exit_ = true;
    }
    if (recenter)
    {
        Recenter(views);
        for (auto& pointer : pointers_)
            if (pointer.active)
                pointer.hit = RaycastButtons(panel_, pointer.ray);
    }
}

void LinkHomeScene::Draw(id<MTLRenderCommandEncoder> encoder, const XrView& view)
{
    const auto& p = view.pose.position;
    const auto& q = view.pose.orientation;
    const auto& f = view.fov;
    Scene scene{};
    scene.eye = {p.x, p.y, p.z, 0};
    scene.orientation = simd_normalize(simd_make_float4(q.x, q.y, q.z, q.w));
    scene.tangents = {std::tan(f.angleLeft), std::tan(f.angleRight), std::tan(f.angleDown), std::tan(f.angleUp)};
    scene.center = {panel_.center.x, panel_.center.y, panel_.center.z, panel_.width};
    scene.right = {panel_.right.x, panel_.right.y, panel_.right.z, panel_.height};
    for (int i = 0; i < 2; ++i)
    {
        const auto& b = panel_.buttons[i];
        scene.buttons[i] = {b.centerX, b.centerY, b.width, b.height};
        const auto& pointer = pointers_[i];
        if (!pointer.active)
            continue;
        const auto& o = pointer.ray.origin;
        const auto& d = pointer.ray.direction;
        const auto hover = pointer.hit.id;
        const float button = hover == ButtonId::None ? 0 : hover == ButtonId::Reset ? 1 : 2;
        const float range = pointer.hit.enabled ? pointer.hit.distance : 1.45f;
        scene.origins[i] = {o.x, o.y, o.z, range};
        scene.directions[i] = {d.x, d.y, d.z, button};
    }
    [encoder setRenderPipelineState:pipeline_];
    [encoder setFragmentBytes:&scene length:sizeof(scene) atIndex:0];
    [encoder setFragmentTexture:labels_ atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

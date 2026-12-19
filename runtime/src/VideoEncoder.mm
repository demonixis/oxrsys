// SPDX-License-Identifier: MPL-2.0

#import "VideoEncoder.h"
#import "Config.h"
#import "EncoderHelperClient.h"
#import "EncoderPathPolicy.h"
#import "EncoderSessionColor.h"
#import "OverlayCompositor.h"
#import "VideoTextureFormat.h"

#include <Foveation.h>

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <VideoToolbox/VideoToolbox.h>
#import <simd/simd.h>

#import <spdlog/spdlog.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <utility>
#include <vector>

namespace
{

using Clock = std::chrono::steady_clock;

double ToMilliseconds(Clock::duration duration)
{
    return std::chrono::duration_cast<std::chrono::duration<double, std::milli>>(duration).count();
}

struct EncodeFrameContext
{
    VideoEncoder::OnNalUnitCallback nalCallback;
    VideoEncoder::OnNalUnitCallback rightCallback;
    VideoEncoder::OnFrameEncodedCallback frameCallback;
    std::function<void(size_t)> releaseSlot;
    BoundedDrain* callbackDrain = nullptr;
    FrameSource frameSource;
    VideoEncoder::FrameMetrics metrics;
    oxr::protocol::VideoCodec codec = oxr::protocol::VideoCodec::H265;
    size_t slotIndex = 0;
    Clock::time_point encodeStart;
    Clock::time_point encodeSubmitFinished;
};

class ScopedDrainLease
{
public:
    explicit ScopedDrainLease(BoundedDrain& drain)
        : drain_(drain.TryAcquire() ? &drain : nullptr)
    {
    }

    ~ScopedDrainLease()
    {
        if (drain_ != nullptr)
        {
            drain_->Release();
        }
    }

    explicit operator bool() const { return drain_ != nullptr; }
    void TransferToCallback() { drain_ = nullptr; }

private:
    BoundedDrain* drain_ = nullptr;
};

struct MetalFoveationUniforms
{
    vector_float2 centerSize;
    vector_float2 centerShift;
    vector_float2 edgeRatio;
    vector_float2 eyeSizeRatio;
    vector_uint2 sourceSrgb;
    vector_float2 rightCenterShift;
};

struct MetalAlphaPackUniforms
{
    uint32_t outputWidth;
    uint32_t eyeWidth;
    uint32_t eyeHeight;
    uint32_t alphaRows;
    uint32_t stereo;
    uint32_t padding;
    float sourceUvScale[2];
    float rightSourceUvOffset[2];
};

struct MetalVideoCopyUniforms
{
    vector_uint2 destinationOrigin;
    vector_uint2 destinationSize;
    uint32_t sourceSrgb;
    uint32_t padding[3];
};

constexpr const char* kVideoCopyMetalSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct VideoCopyUniforms
{
    uint2 destinationOrigin;
    uint2 destinationSize;
    uint sourceSrgb;
    uint padding0;
    uint padding1;
    uint padding2;
};

static float3 linear_to_srgb(float3 value)
{
    value = clamp(value, float3(0.0), float3(1.0));
    float3 linearSegment = value * 12.92;
    float3 powerSegment = 1.055 * pow(value, float3(1.0 / 2.4)) - 0.055;
    return select(powerSegment, linearSegment, value <= float3(0.0031308));
}

static float4 catmull_rom_weights(float t)
{
    float t2 = t * t;
    float t3 = t2 * t;
    return float4(
        -0.5 * t + t2 - 0.5 * t3,
         1.0 - 2.5 * t2 + 1.5 * t3,
         0.5 * t + 2.0 * t2 - 1.5 * t3,
        -0.5 * t2 + 0.5 * t3);
}

kernel void video_copy_kernel(texture2d<float, access::sample> sourceTexture [[texture(0)]],
                              texture2d<float, access::write> outputTexture [[texture(1)]],
                              sampler linearSampler [[sampler(0)]],
                              constant VideoCopyUniforms& params [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= params.destinationSize.x || gid.y >= params.destinationSize.y)
    {
        return;
    }

    const uint2 srcSize = uint2(sourceTexture.get_width(), sourceTexture.get_height());
    float4 color;
    if (srcSize.x == params.destinationSize.x && srcSize.y == params.destinationSize.y)
    {
        color = sourceTexture.read(gid);
    }
    else
    {
        // 4x4 Catmull-Rom bicubic resample when scaling (e.g., resolution_scale < 1.0)
        // for sharper edges and UI legibility than single-tap bilinear filtering.
        float2 srcPos = (float2(gid) + float2(0.5)) * (float2(srcSize) / float2(params.destinationSize)) - float2(0.5);
        int2 base = int2(floor(srcPos));
        float2 frac = srcPos - float2(base);
        float4 wx = catmull_rom_weights(frac.x);
        float4 wy = catmull_rom_weights(frac.y);
        int2 maxCoord = int2(srcSize) - int2(1);
        color = float4(0.0);
        for (int dy = -1; dy <= 2; ++dy)
        {
            int sy = clamp(base.y + dy, 0, maxCoord.y);
            float4 row = float4(0.0);
            for (int dx = -1; dx <= 2; ++dx)
            {
                int sx = clamp(base.x + dx, 0, maxCoord.x);
                row += sourceTexture.read(uint2(sx, sy)) * wx[dx + 1];
            }
            color += row * wy[dy + 1];
        }
        color = clamp(color, float4(0.0), float4(1.0));
    }
    if (params.sourceSrgb != 0)
    {
        // Sampling an sRGB texture decodes it to linear. Re-encode before
        // writing the unorm VideoToolbox surface so the source code values and
        // the runtime's BT.709 transfer contract are preserved.
        color.rgb = linear_to_srgb(color.rgb);
    }
    outputTexture.write(color, params.destinationOrigin + gid);
}

struct AlphaPackUniforms
{
    uint outputWidth;
    uint eyeWidth;
    uint eyeHeight;
    uint alphaRows;
    uint stereo;
    uint padding;
    float2 sourceUvScale;
    float2 rightSourceUvOffset;
};

kernel void alpha_pack_kernel(texture2d<float, access::sample> leftTexture [[texture(0)]],
                              texture2d<float, access::sample> rightTexture [[texture(1)]],
                              texture2d<float, access::write> outputTexture [[texture(2)]],
                              sampler linearSampler [[sampler(0)]],
                              constant AlphaPackUniforms& params [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= params.outputWidth || gid.y >= params.alphaRows)
    {
        return;
    }

    uint tileWidth = max(params.eyeWidth / 2, 1u);
    uint tile = min(gid.x / tileWidth, params.stereo != 0 ? 3u : 1u);
    bool rightEye = tile >= 2;
    uint lowerHalf = tile & 1u;
    float2 alphaSize = float2(tileWidth, params.alphaRows * 2);
    float2 alphaTexel = float2(gid.x - tile * tileWidth, gid.y + lowerHalf * params.alphaRows);
    texture2d<float, access::sample> source = rightEye ? rightTexture : leftTexture;
    float2 sourceTexel = 1.0 / float2(source.get_width(), source.get_height());
    float2 eyeOrigin = rightEye ? params.rightSourceUvOffset : float2(0.0);
    float2 eyeMin = eyeOrigin + 0.5 * sourceTexel;
    float2 eyeMax = eyeOrigin + params.sourceUvScale - 0.5 * sourceTexel;
    float2 span = 1.0 / alphaSize;
    // Each bilinear tap averages a 2x2 source block, so taps one source texel pair apart cover the span.
    int2 taps = clamp(int2(ceil(span * params.sourceUvScale / sourceTexel * 0.5)), int2(1), int2(4));
    float alpha = 0.0;
    for (int y = 0; y < taps.y; ++y)
    {
        for (int x = 0; x < taps.x; ++x)
        {
            float2 eyeUv = (alphaTexel + (float2(x, y) + 0.5) / float2(taps)) * span;
            alpha += source.sample(linearSampler, clamp(eyeOrigin + eyeUv * params.sourceUvScale, eyeMin, eyeMax)).a;
        }
    }
    alpha /= float(taps.x * taps.y);
    outputTexture.write(float4(alpha, alpha, alpha, 1.0), uint2(gid.x, params.eyeHeight + gid.y));
}
)METAL";

// Axis-aligned foveated encoding shader logic adapted from ALVR's AADT
// compression shader (MIT licensed).
constexpr const char* kFoveationMetalSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct FoveationUniforms
{
    float2 centerSize;
    float2 centerShift;
    float2 edgeRatio;
    float2 eyeSizeRatio;
    uint2 sourceSrgb;
    float2 rightCenterShift;
};

static float3 linear_to_srgb(float3 value)
{
    value = clamp(value, float3(0.0), float3(1.0));
    float3 linearSegment = value * 12.92;
    float3 powerSegment = 1.055 * pow(value, float3(1.0 / 2.4)) - 0.055;
    return select(powerSegment, linearSegment, value <= float3(0.0031308));
}

static float compress_axis(float eyeUv, float centerSize, float centerShift, float edgeRatio)
{
    float c0 = (1.0 - centerSize) * 0.5;
    float c1 = (edgeRatio - 1.0) * c0 * (centerShift + 1.0) / edgeRatio;
    float c2 = (edgeRatio - 1.0) * centerSize + 1.0;
    float loBound = c0 * (centerShift + 1.0) / c2;
    float hiBound = c0 * (centerShift - 1.0) / c2 + 1.0;

    float center = eyeUv * c2 / edgeRatio + c1;
    float d2 = eyeUv * c2;
    float d3 = (eyeUv - 1.0) * c2 + 1.0;
    float g1 = loBound > 0.0 ? eyeUv / loBound : 1.0;
    float g2 = (1.0 - hiBound) > 0.0 ? (1.0 - eyeUv) / (1.0 - hiBound) : 1.0;
    float leftEdge = g1 * center + (1.0 - g1) * d2;
    float rightEdge = g2 * center + (1.0 - g2) * d3;

    if (eyeUv < loBound)
    {
        return leftEdge;
    }
    if (eyeUv > hiBound)
    {
        return rightEdge;
    }
    return center;
}

kernel void foveation_kernel(texture2d<float, access::sample> leftTexture [[texture(0)]],
                             texture2d<float, access::sample> rightTexture [[texture(1)]],
                             texture2d<float, access::write> outputTexture [[texture(2)]],
                             sampler linearSampler [[sampler(0)]],
                             constant FoveationUniforms& params [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]])
{
    uint outputWidth = outputTexture.get_width();
    uint outputHeight = outputTexture.get_height();
    if (gid.x >= outputWidth || gid.y >= outputHeight)
    {
        return;
    }

    uint eyeWidth = max(outputWidth / 2, 1u);
    bool rightEye = gid.x >= eyeWidth;
    uint localX = rightEye ? gid.x - eyeWidth : gid.x;
    float2 shift = rightEye ? params.rightCenterShift : params.centerShift;
    float2 outputTexel = 1.0 / float2(eyeWidth, outputHeight);
    float2 eyeScale = 1.0 / max(params.eyeSizeRatio, float2(0.0001));
    float2 uv = (float2(localX, gid.y) + float2(0.5)) * outputTexel;

    // The source span this output pixel covers. In compressed bands it spans several source pixels,
    // which are averaged instead of keeping one bilinear sample.
    float2 lo = (uv - 0.5 * outputTexel) * eyeScale;
    float2 hi = (uv + 0.5 * outputTexel) * eyeScale;
    float2 sourceLo = float2(compress_axis(lo.x, params.centerSize.x, shift.x, params.edgeRatio.x),
                             compress_axis(lo.y, params.centerSize.y, shift.y, params.edgeRatio.y));
    float2 sourceHi = float2(compress_axis(hi.x, params.centerSize.x, shift.x, params.edgeRatio.x),
                             compress_axis(hi.y, params.centerSize.y, shift.y, params.edgeRatio.y));
    float2 sourceSize = rightEye ? float2(rightTexture.get_width(), rightTexture.get_height())
                                 : float2(leftTexture.get_width(), leftTexture.get_height());
    int2 taps = clamp(int2(ceil(abs(sourceHi - sourceLo) * sourceSize)), int2(1), int2(6));

    float4 color = float4(0.0);
    for (int ty = 0; ty < taps.y; ++ty)
    {
        for (int tx = 0; tx < taps.x; ++tx)
        {
            float2 sourceUv = clamp(mix(sourceLo, sourceHi, (float2(tx, ty) + 0.5) / float2(taps)),
                                    float2(0.0), float2(1.0));
            color += rightEye ? rightTexture.sample(linearSampler, sourceUv)
                              : leftTexture.sample(linearSampler, sourceUv);
        }
    }
    color /= float(taps.x * taps.y);
    if (params.sourceSrgb[rightEye ? 1 : 0] != 0)
    {
        color.rgb = linear_to_srgb(color.rgb);
    }
    outputTexture.write(color, gid);
}
)METAL";

void FinalizeEncodeFrame(EncodeFrameContext* context, bool frameDropped)
{
    if (context == nullptr)
    {
        return;
    }

    auto now = Clock::now();
    context->metrics.frameDropped = frameDropped;
    context->metrics.callbackLatencyMs = ToMilliseconds(now - context->encodeSubmitFinished);
    context->metrics.totalLatencyMs = ToMilliseconds(now - context->encodeStart);

    if (context->frameCallback)
    {
        try
        {
            context->frameCallback(context->metrics);
        }
        catch (const std::exception& error)
        {
            spdlog::warn("VideoEncoder: frame callback threw: {}", error.what());
        }
        catch (...)
        {
            spdlog::warn("VideoEncoder: frame callback threw an unknown exception");
        }
    }

    if (context->releaseSlot)
    {
        context->releaseSlot(context->slotIndex);
    }

    // Drop every callback capture and FrameSource lease before publishing the
    // drain decrement. A successful Shutdown therefore means no context can
    // still own the encoder or an exported swapchain texture.
    context->frameSource = {};
    context->nalCallback = {};
    context->rightCallback = {};
    context->frameCallback = {};
    context->releaseSlot = {};
    BoundedDrain* callbackDrain = context->callbackDrain;
    context->callbackDrain = nullptr;
    if (callbackDrain != nullptr)
    {
        callbackDrain->Release();
    }

    delete context;
}

bool IsKeyframeSample(CMSampleBufferRef sampleBuffer)
{
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments == nullptr || CFArrayGetCount(attachments) == 0)
    {
        return true;
    }

    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    CFBooleanRef notSync = nullptr;
    if (!CFDictionaryGetValueIfPresent(dict, kCMSampleAttachmentKey_NotSync, (const void**)&notSync))
    {
        return true;
    }

    return !CFBooleanGetValue(notSync);
}

const char* VideoCodecName(oxr::protocol::VideoCodec codec)
{
    switch (codec)
    {
        case oxr::protocol::VideoCodec::H264:
            return "H.264";
        case oxr::protocol::VideoCodec::AV1:
            return "AV1";
        case oxr::protocol::VideoCodec::H265:
        default:
            return "H.265";
    }
}

CMVideoCodecType VideoToolboxCodecType(oxr::protocol::VideoCodec codec)
{
    switch (codec)
    {
        case oxr::protocol::VideoCodec::H264:
            return kCMVideoCodecType_H264;
        case oxr::protocol::VideoCodec::H265:
        default:
            return kCMVideoCodecType_HEVC;
    }
}

// Does THIS process actually get a hardware encoder for `codecType`?
//
// The answer is not a property of the machine: VideoToolbox grants an x86_64
// (Rosetta) process the hardware H.264 encoder but not the hardware HEVC one,
// and that grant is Apple's to change. So ask VideoToolbox rather than reading
// the architecture: VTCopyVideoEncoderList reports, per codec, whether a
// hardware encoder is visible here. If the list cannot be had, fall back to the
// definitive test — try to create a RequireHardware=YES session and see.
bool ProbeHardwareSession(CMVideoCodecType codecType, uint32_t width, uint32_t height)
{
    NSDictionary* spec = @{
        (NSString*)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES,
        (NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES,
    };
    VTCompressionSessionRef probe = nullptr;
    const OSStatus status = VTCompressionSessionCreate(
        kCFAllocatorDefault, (int32_t)std::max(width, 16u), (int32_t)std::max(height, 16u),
        codecType, (__bridge CFDictionaryRef)spec, nullptr, kCFAllocatorDefault, nullptr, nullptr,
        &probe);
    if (status != noErr || probe == nullptr)
    {
        spdlog::info("VideoEncoder: RequireHardware=YES probe failed ({}) - no hardware encoder in "
                     "this process",
                     status);
        return false;
    }
    VTCompressionSessionInvalidate(probe);
    CFRelease(probe);
    return true;
}

bool HardwareEncoderAvailableInProcess(CMVideoCodecType codecType, uint32_t width, uint32_t height)
{
    CFArrayRef encoderList = nullptr;
    if (VTCopyVideoEncoderList(nullptr, &encoderList) == noErr && encoderList != nullptr)
    {
        bool sawCodec = false;
        bool hardware = false;
        const CFIndex count = CFArrayGetCount(encoderList);
        for (CFIndex i = 0; i < count; i++)
        {
            NSDictionary* entry = (__bridge NSDictionary*)(CFDictionaryRef)CFArrayGetValueAtIndex(
                encoderList, i);
            NSNumber* entryCodec = entry[(NSString*)kVTVideoEncoderList_CodecType];
            if (entryCodec == nil || (CMVideoCodecType)[entryCodec intValue] != codecType)
            {
                continue;
            }
            sawCodec = true;
            NSNumber* isHardware = entry[(NSString*)kVTVideoEncoderList_IsHardwareAccelerated];
            if (isHardware != nil && [isHardware boolValue])
            {
                hardware = true;
                break;
            }
        }
        CFRelease(encoderList);
        if (sawCodec)
        {
            return hardware;
        }
    }
    return ProbeHardwareSession(codecType, width, height);
}

bool QuerySessionUsesHardware(VTCompressionSessionRef session)
{
    if (session == nullptr)
    {
        return false;
    }
    CFBooleanRef hardwareRef = nullptr;
    if (VTSessionCopyProperty(session,
                              kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                              kCFAllocatorDefault, &hardwareRef) == noErr &&
        hardwareRef != nullptr)
    {
        const bool usesHardware = CFBooleanGetValue(hardwareRef);
        CFRelease(hardwareRef);
        return usesHardware;
    }
    return false;
}

CFStringRef VideoToolboxProfileLevel(oxr::protocol::VideoCodec codec, bool tenBit)
{
    switch (codec)
    {
        case oxr::protocol::VideoCodec::H264:
            return kVTProfileLevel_H264_Main_AutoLevel;
        case oxr::protocol::VideoCodec::H265:
        default:
            return tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel;
    }
}

bool EmitParameterSetNalUnit(CMFormatDescriptionRef formatDesc,
                             oxr::protocol::VideoCodec codec,
                             size_t index,
                             int64_t timestampNs,
                             const VideoEncoder::OnNalUnitCallback& callback)
{
    const uint8_t* paramSet = nullptr;
    size_t paramSetSize = 0;
    OSStatus status = noErr;
    if (codec == oxr::protocol::VideoCodec::H264)
    {
        status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc, index, &paramSet, &paramSetSize, nullptr, nullptr);
    }
    else
    {
        status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDesc, index, &paramSet, &paramSetSize, nullptr, nullptr);
    }
    if (status != noErr || paramSet == nullptr || paramSetSize == 0)
    {
        return false;
    }

    std::vector<uint8_t> nalUnit(4 + paramSetSize);
    nalUnit[0] = 0x00;
    nalUnit[1] = 0x00;
    nalUnit[2] = 0x00;
    nalUnit[3] = 0x01;
    memcpy(nalUnit.data() + 4, paramSet, paramSetSize);
    callback(nalUnit.data(), nalUnit.size(), true, timestampNs);
    return true;
}

void EmitSampleNalUnits(CMSampleBufferRef sampleBuffer, bool isKeyframe,
                        oxr::protocol::VideoCodec codec,
                        const VideoEncoder::OnNalUnitCallback& callback)
{
    if (!callback)
    {
        return;
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    int64_t timestampNs = (int64_t)(CMTimeGetSeconds(pts) * 1e9);

    if (isKeyframe)
    {
        CMFormatDescriptionRef formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer);
        if (formatDesc != nullptr)
        {
            size_t paramSetCount = 0;
            if (codec == oxr::protocol::VideoCodec::H264)
            {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc, 0, nullptr, nullptr, &paramSetCount, nullptr);
            }
            else
            {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc, 0, nullptr, nullptr, &paramSetCount, nullptr);
            }

            for (size_t i = 0; i < paramSetCount; i++)
            {
                EmitParameterSetNalUnit(formatDesc, codec, i, timestampNs, callback);
            }
        }
    }

    CMBlockBufferRef dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (dataBuffer == nullptr)
    {
        return;
    }

    size_t lengthAtOffset = 0;
    size_t totalLength = 0;
    char* dataPointer = nullptr;
    const OSStatus ptrStatus = CMBlockBufferGetDataPointer(
        dataBuffer, 0, &lengthAtOffset, &totalLength, &dataPointer);

    std::vector<uint8_t> contiguousData;
    const uint8_t* sampleBytes = nullptr;
    if (ptrStatus == kCMBlockBufferNoErr && dataPointer != nullptr &&
        totalLength > 0 && lengthAtOffset >= totalLength)
    {
        sampleBytes = reinterpret_cast<const uint8_t*>(dataPointer);
    }
    else
    {
        totalLength = CMBlockBufferGetDataLength(dataBuffer);
        if (totalLength == 0)
        {
            return;
        }
        contiguousData.resize(totalLength);
        if (CMBlockBufferCopyDataBytes(dataBuffer, 0, totalLength, contiguousData.data()) !=
            kCMBlockBufferNoErr)
        {
            return;
        }
        sampleBytes = contiguousData.data();
    }

    size_t offset = 0;
    while (offset + 4 <= totalLength)
    {
        uint32_t naluLength = 0;
        memcpy(&naluLength, sampleBytes + offset, 4);
        naluLength = CFSwapInt32BigToHost(naluLength);
        offset += 4;

        if (naluLength == 0 || naluLength > totalLength - offset)
        {
            break;
        }

        std::vector<uint8_t> nalUnit(4 + naluLength);
        nalUnit[0] = 0x00;
        nalUnit[1] = 0x00;
        nalUnit[2] = 0x00;
        nalUnit[3] = 0x01;
        memcpy(nalUnit.data() + 4, sampleBytes + offset, naluLength);

        callback(nalUnit.data(), nalUnit.size(), isKeyframe, timestampNs);
        offset += naluLength;
    }
}

void EncodeWaitForFrameImage(id<MTLCommandBuffer> commandBuffer, const FrameImageSource& source)
{
    if (commandBuffer == nil ||
        source.sync.kind != FrameSyncKind::MetalSharedEvent ||
        !source.sync.IsValid())
    {
        return;
    }

    id<MTLSharedEvent> event = (__bridge id<MTLSharedEvent>)source.sync.waitObject.get();
    if (event != nil)
    {
        [commandBuffer encodeWaitForEvent:event value:source.sync.waitValue];
    }
}

bool IsFiniteRatio(float value)
{
    return std::isfinite(value) && value > 0.0f && value <= 1.0f;
}

bool IsFiniteNormalized(float value)
{
    return std::isfinite(value) && value >= 0.0f && value <= 1.0f;
}

bool IsFoveationSettingsValid(const VideoEncoder::FoveationSettings& settings,
                              uint32_t sourceEyeWidth,
                              uint32_t sourceEyeHeight)
{
    // The kernel samples the source in normalized coordinates, so a source eye of another size is
    // simply rescaled; only its shape must match. The Lab renders 1600x1777 for a 1512x1680 target
    // and an exact-size check dropped every frame.
    const bool sameAspect = sourceEyeWidth > 0 && sourceEyeHeight > 0 &&
        settings.targetEyeWidth > 0 && settings.targetEyeHeight > 0 &&
        std::fabs((double)sourceEyeWidth * settings.targetEyeHeight -
                  (double)settings.targetEyeWidth * sourceEyeHeight) <=
            0.01 * (double)settings.targetEyeWidth * sourceEyeHeight;
    return settings.enabled &&
           sameAspect &&
           IsFiniteRatio(settings.eyeWidthRatio) &&
           IsFiniteRatio(settings.eyeHeightRatio) &&
           IsFiniteNormalized(settings.centerSizeX) &&
           IsFiniteNormalized(settings.centerSizeY) &&
           std::isfinite(settings.centerShiftX) &&
           std::isfinite(settings.centerShiftY) &&
           std::isfinite(settings.edgeRatioX) &&
           std::isfinite(settings.edgeRatioY) &&
           settings.edgeRatioX > 1.0f &&
           settings.edgeRatioY > 1.0f;
}

bool TextureAllowsUsage(id<MTLTexture> texture, MTLTextureUsage requiredUsage)
{
    if (texture == nil)
    {
        return false;
    }
    const MTLTextureUsage declaredUsage = texture.usage;
    return declaredUsage == MTLTextureUsageUnknown ||
           (declaredUsage & requiredUsage) == requiredUsage;
}

id<MTLComputePipelineState> CreateVideoComputePipeline(id<MTLDevice> device, NSString* functionName)
{
    NSError* error = nil;
    NSString* source = [NSString stringWithUTF8String:kVideoCopyMetalSource];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (library == nil)
    {
        spdlog::error("VideoEncoder: Failed to compile texture conversion shader: {}",
                      error != nil ? error.localizedDescription.UTF8String : "unknown error");
        return nil;
    }

    id<MTLFunction> kernelFunction = [library newFunctionWithName:functionName];
    if (kernelFunction == nil)
    {
        spdlog::error("VideoEncoder: Failed to load texture conversion entry point");
        [library release];
        return nil;
    }

    error = nil;
    id<MTLComputePipelineState> pipeline =
        [device newComputePipelineStateWithFunction:kernelFunction error:&error];
    if (pipeline == nil)
    {
        spdlog::error("VideoEncoder: Failed to create texture conversion pipeline: {}",
                      error != nil ? error.localizedDescription.UTF8String : "unknown error");
    }
    [kernelFunction release];
    [library release];
    return pipeline;
}

id<MTLComputePipelineState> CreateFoveationPipeline(id<MTLDevice> device)
{
    NSError* error = nil;
    NSString* source = [NSString stringWithUTF8String:kFoveationMetalSource];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (library == nil)
    {
        spdlog::error("VideoEncoder: Failed to compile foveation shader: {}",
                      error != nil ? error.localizedDescription.UTF8String : "unknown error");
        return nil;
    }

    id<MTLFunction> kernelFunction = [library newFunctionWithName:@"foveation_kernel"];
    if (kernelFunction == nil)
    {
        spdlog::error("VideoEncoder: Failed to load foveation compute shader entry point");
        [library release];
        return nil;
    }

    error = nil;
    id<MTLComputePipelineState> pipeline =
        [device newComputePipelineStateWithFunction:kernelFunction error:&error];
    if (pipeline == nil)
    {
        spdlog::error("VideoEncoder: Failed to create foveation compute pipeline: {}",
                      error != nil ? error.localizedDescription.UTF8String : "unknown error");
    }

    [kernelFunction release];
    [library release];
    return pipeline;
}

id<MTLSamplerState> CreateLinearClampSampler(id<MTLDevice> device)
{
    MTLSamplerDescriptor* descriptor = [[MTLSamplerDescriptor alloc] init];
    descriptor.minFilter = MTLSamplerMinMagFilterLinear;
    descriptor.magFilter = MTLSamplerMinMagFilterLinear;
    descriptor.sAddressMode = MTLSamplerAddressModeClampToEdge;
    descriptor.tAddressMode = MTLSamplerAddressModeClampToEdge;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:descriptor];
    [descriptor release];
    return sampler;
}

bool EncodeVideoTextureCopy(id<MTLCommandBuffer> commandBuffer,
                            id<MTLComputePipelineState> pipeline,
                            id<MTLSamplerState> sampler,
                            id<MTLTexture> source,
                            id<MTLTexture> destination,
                            MTLOrigin destinationOrigin,
                            MTLSize destinationSize,
                            bool sourceSrgb)
{
    if (commandBuffer == nil || pipeline == nil || sampler == nil ||
        source == nil || destination == nil ||
        destinationSize.width == 0 || destinationSize.height == 0 ||
        destinationOrigin.x + destinationSize.width > destination.width ||
        destinationOrigin.y + destinationSize.height > destination.height ||
        !TextureAllowsUsage(source, MTLTextureUsageShaderRead) ||
        !TextureAllowsUsage(destination, MTLTextureUsageShaderWrite))
    {
        return false;
    }

    MetalVideoCopyUniforms uniforms = {};
    uniforms.destinationOrigin = {
        static_cast<uint32_t>(destinationOrigin.x),
        static_cast<uint32_t>(destinationOrigin.y),
    };
    uniforms.destinationSize = {
        static_cast<uint32_t>(destinationSize.width),
        static_cast<uint32_t>(destinationSize.height),
    };
    uniforms.sourceSrgb = sourceSrgb ? 1u : 0u;

    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    if (encoder == nil)
    {
        return false;
    }
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:source atIndex:0];
    [encoder setTexture:destination atIndex:1];
    [encoder setSamplerState:sampler atIndex:0];
    [encoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];

    const NSUInteger threadsX =
        std::max<NSUInteger>(1, std::min<NSUInteger>(pipeline.threadExecutionWidth, 16));
    const NSUInteger threadsY = std::max<NSUInteger>(
        1, std::min<NSUInteger>(pipeline.maxTotalThreadsPerThreadgroup / threadsX, 16));
    const MTLSize threadsPerGroup = MTLSizeMake(threadsX, threadsY, 1);
    const MTLSize threadgroups = MTLSizeMake(
        (destinationSize.width + threadsX - 1) / threadsX,
        (destinationSize.height + threadsY - 1) / threadsY,
        1);
    [encoder dispatchThreadgroups:threadgroups threadsPerThreadgroup:threadsPerGroup];
    [encoder endEncoding];
    return true;
}

} // namespace

struct VideoEncoder::CompressionCallbackBridge
{
    static void Callback(void* outputCallbackRefCon,
                         void* sourceFrameRefCon,
                         OSStatus status,
                         VTEncodeInfoFlags infoFlags,
                         CMSampleBufferRef sampleBuffer)
    {
        auto* encoder = static_cast<VideoEncoder*>(outputCallbackRefCon);
        if (encoder == nullptr)
        {
            return;
        }
        const uint64_t cookie =
            static_cast<uint64_t>(reinterpret_cast<uintptr_t>(sourceFrameRefCon));
        auto* context = static_cast<EncodeFrameContext*>(encoder->TakeInProcessContext(cookie));
        if (context == nullptr)
        {
            return;
        }

        if (status != noErr || sampleBuffer == nullptr || (infoFlags & kVTEncodeInfo_FrameDropped))
        {
            FinalizeEncodeFrame(context, true);
            return;
        }

        bool isKeyframe = IsKeyframeSample(sampleBuffer);
        context->metrics.keyframe = isKeyframe;
        try
        {
            EmitSampleNalUnits(sampleBuffer, isKeyframe, context->codec, context->nalCallback);
        }
        catch (const std::exception& error)
        {
            spdlog::warn("VideoEncoder: NAL callback threw: {}", error.what());
            FinalizeEncodeFrame(context, true);
            return;
        }
        catch (...)
        {
            spdlog::warn("VideoEncoder: NAL callback threw an unknown exception");
            FinalizeEncodeFrame(context, true);
            return;
        }
        FinalizeEncodeFrame(context, false);
    }
};

#include "DualEyeEncoder.inc"

VideoEncoder::VideoEncoder() = default;

VideoEncoder::~VideoEncoder()
{
    if (!Shutdown())
    {
        // A timed-out public shutdown retains this object for retry. Reaching
        // the destructor would otherwise free memory still captured by Metal
        // or VideoToolbox callbacks, which is never a recoverable state.
        std::terminate();
    }
}

bool VideoEncoder::SupportsFoveatedEncoding(const GraphicsContext& graphicsContext)
{
    id<MTLDevice> device = (__bridge id<MTLDevice>)graphicsContext.metalDevice;
    if (device == nil)
    {
        return false;
    }

    id<MTLComputePipelineState> pipeline = CreateFoveationPipeline(device);
    id<MTLSamplerState> sampler = CreateLinearClampSampler(device);
    const bool supported = pipeline != nil && sampler != nil;
    [pipeline release];
    [sampler release];
    return supported;
}

VideoEncoder::BackendCapabilities VideoEncoder::QueryBackendCapabilities(
    const GraphicsContext* graphicsContext)
{
    BackendCapabilities capabilities = {};
    capabilities.backendName = "VideoToolbox";
    capabilities.hardwareEncoder = true;
    capabilities.supportsH264 = true;
    capabilities.supportsH265 = true;
    capabilities.supportsTenBitH265 = true;
    capabilities.supportsFoveatedEncoding =
        graphicsContext != nullptr && SupportsFoveatedEncoding(*graphicsContext);
    return capabilities;
}

bool VideoEncoder::SupportsCodec(oxr::protocol::VideoCodec codec)
{
    return QueryBackendCapabilities(nullptr).SupportsCodec(codec);
}

bool VideoEncoder::Initialize(uint32_t width, uint32_t height, uint32_t fps,
                               uint32_t bitrateMbps, const GraphicsContext& graphicsContext,
                               oxr::protocol::VideoCodec codec, bool requestDual)
{
    @autoreleasepool
    {
    if (!Shutdown())
    {
        spdlog::error("VideoEncoder: Previous encoder generation did not drain");
        return false;
    }
    if (!callbackDrain_.Reset())
    {
        return false;
    }
    {
        std::lock_guard<std::mutex> lock(shutdownMutex_);
        sessionShutdownStarted_ = false;
        sessionShutdownComplete_ = true;
        resourcesDestroyed_ = false;
    }

    if (codec == oxr::protocol::VideoCodec::AV1)
    {
        spdlog::error("VideoEncoder: AV1 is not implemented in the VideoToolbox path");
        return false;
    }

    // Dual sessions may retain the two eye surfaces until the slower callback.
    slotCount_ = requestDual ? DualSlots : PackedSlots;
    width_ = width;
    height_ = height;
    frameHeight_ = packedAlpha_ ? height + oxr::protocol::PackedAlphaRows(height) : height;
    eyeWidth_ = width / 2;
    fps_ = fps;
    bitrateMbps_ = bitrateMbps;
    codec_ = codec;
    graphicsContext_ = graphicsContext;
    videoToolbox_.metalDevice = graphicsContext.metalDevice;
    shuttingDown_.store(false);
    snapshotWaitSettings_ = oxrsys::SnapshotWaitSettingsForFps(fps);
    snapshotWait_ = {};
    snapshotWaitSwitches_ = 0;
    snapshotWaitSwitchesLogged_ = 0;
    snapshotWaitLastLog_ = {};
    preEncodeDropCount_.store(0);
    droppedFrameCount_.store(0);
    inFlightFrameCount_.store(0);
    frameNumberCounter_.store(0);
    frameCount_ = 0;
    inProcessSessionHardware_ = false;
    inProcessTenBitActive_.store(false, std::memory_order_release);
    helperTenBitActive_.store(false, std::memory_order_release);

    id<MTLDevice> device = (__bridge id<MTLDevice>)graphicsContext.metalDevice;
    if (device == nil)
    {
        spdlog::error("VideoEncoder: No Metal device");
        return false;
    }

    videoToolbox_.commandQueue = (void*)[device newCommandQueue];
    videoToolbox_.scaler = (void*)[[MPSImageBilinearScale alloc] initWithDevice:device];
    videoToolbox_.copyPipeline = (void*)CreateVideoComputePipeline(device, @"video_copy_kernel");
    videoToolbox_.copySampler = (void*)CreateLinearClampSampler(device);
    if (videoToolbox_.commandQueue == nullptr || videoToolbox_.scaler == nullptr ||
        videoToolbox_.copyPipeline == nullptr || videoToolbox_.copySampler == nullptr)
    {
        spdlog::error("VideoEncoder: Required Metal copy resources are unavailable");
        Shutdown();
        return false;
    }
    if (foveationSettings_.enabled)
    {
        videoToolbox_.foveationPipeline = (void*)CreateFoveationPipeline(device);
        videoToolbox_.foveationSampler = (void*)CreateLinearClampSampler(device);
        if (videoToolbox_.foveationPipeline == nullptr || videoToolbox_.foveationSampler == nullptr)
        {
            spdlog::error("VideoEncoder: Foveated encoding was negotiated but the shader is unavailable");
            Shutdown();
            return false;
        }
    }
    if (packedAlpha_)
    {
        videoToolbox_.alphaPackPipeline = (void*)CreateVideoComputePipeline(device, @"alpha_pack_kernel");
        if (videoToolbox_.alphaPackPipeline == nullptr)
        {
            spdlog::error("VideoEncoder: Packed alpha was negotiated but the shader is unavailable");
            Shutdown();
            return false;
        }
        spdlog::info("VideoEncoder: packing eye alpha into {} rows below the {}x{} eyes", frameHeight_ - height_, width_, height_);
    }

    CVMetalTextureCacheRef cache = nullptr;
    CVReturn cvResult = CVMetalTextureCacheCreate(
        kCFAllocatorDefault, nullptr, device, nullptr, &cache);
    if (cvResult != kCVReturnSuccess)
    {
        spdlog::error("VideoEncoder: Failed to create Metal texture cache: {}", cvResult);
        return false;
    }
    videoToolbox_.textureCache = cache;

    NSDictionary* poolConfig = @{
        (NSString*)kCVPixelBufferPoolMinimumBufferCountKey: @(slotCount_),
    };
    NSDictionary* poolAttrs = @{
        (NSString*)kCVPixelBufferWidthKey: @(width),
        (NSString*)kCVPixelBufferHeightKey: @(frameHeight_),
        (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString*)kCVPixelBufferMetalCompatibilityKey: @YES,
    };

    CVPixelBufferPoolRef pool = nullptr;
    cvResult = CVPixelBufferPoolCreate(
        kCFAllocatorDefault,
        (__bridge CFDictionaryRef)poolConfig,
        (__bridge CFDictionaryRef)poolAttrs,
        &pool);
    if (cvResult != kCVReturnSuccess)
    {
        spdlog::error("VideoEncoder: Failed to create pixel buffer pool: {}", cvResult);
        Shutdown();
        return false;
    }
    videoToolbox_.pixelBufferPool = pool;

    MTLTextureDescriptor* tmpDesc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                     width:MAX((uint32_t)1, eyeWidth_)
                                    height:MAX((uint32_t)1, height_)
                                 mipmapped:NO];
    tmpDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    tmpDesc.storageMode = MTLStorageModePrivate;

    MTLTextureDescriptor* foveatedScratchDesc = nil;
    if (foveationSettings_.enabled)
    {
        foveatedScratchDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                         width:MAX((uint32_t)1, width_)
                                        height:MAX((uint32_t)1, height_)
                                     mipmapped:NO];
        foveatedScratchDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        foveatedScratchDesc.storageMode = MTLStorageModePrivate;
    }

    for (size_t i = 0; i < slotCount_; i++)
    {
        CVPixelBufferRef pixelBuffer = nullptr;
        cvResult = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, (CVPixelBufferPoolRef)videoToolbox_.pixelBufferPool, &pixelBuffer);
        if (cvResult != kCVReturnSuccess || pixelBuffer == nullptr)
        {
            spdlog::error("VideoEncoder: Failed to preallocate pixel buffer slot {}", i);
            Shutdown();
            return false;
        }

        CVMetalTextureRef cvMetalTexture = nullptr;
        cvResult = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            (CVMetalTextureCacheRef)videoToolbox_.textureCache,
            pixelBuffer,
            nullptr,
            MTLPixelFormatBGRA8Unorm,
            width_,
            frameHeight_,
            0,
            &cvMetalTexture);
        if (cvResult != kCVReturnSuccess || cvMetalTexture == nullptr)
        {
            spdlog::error("VideoEncoder: Failed to create Metal texture for slot {}", i);
            CVPixelBufferRelease(pixelBuffer);
            Shutdown();
            return false;
        }

        slots_[i].pixelBuffer = pixelBuffer;
        slots_[i].metalTexture = cvMetalTexture;
        slots_[i].tmpLeftTexture = (void*)[device newTextureWithDescriptor:tmpDesc];
        slots_[i].tmpRightTexture = (void*)[device newTextureWithDescriptor:tmpDesc];
        if (foveatedScratchDesc != nil)
        {
            slots_[i].foveatedScratchTexture =
                (void*)[device newTextureWithDescriptor:foveatedScratchDesc];
            if (slots_[i].foveatedScratchTexture == nullptr)
            {
                spdlog::error("VideoEncoder: Failed to create foveated compute scratch texture for slot {}", i);
                Shutdown();
                return false;
            }
        }
        slots_[i].inUse = false;
    }

    const ConfigValues initialConfig = Config::Get().GetValues();

    // Which process encodes this codec, and why. Decided from what VideoToolbox
    // will actually grant this process — not from its architecture — so the
    // logic survives Apple changing what Rosetta is allowed.
    // Tests can pin the in-process session to the software encoder, the one a
    // Rosetta host falls back to when the helper dies, on any machine.
    const bool forceSoftware = forceSoftwareForTesting_;
    const bool hardwareInProcess =
        !forceSoftware &&
        HardwareEncoderAvailableInProcess(VideoToolboxCodecType(codec_), width, frameHeight_);
    {
        oxrsys::encoder::EncodePathInputs pathInputs;
        pathInputs.codec = codec_;
        pathInputs.tenBit = tenBit_ && codec_ == oxr::protocol::VideoCodec::H265;
        pathInputs.inProcessHardwareAvailable = hardwareInProcess;
        pathInputs.override_ =
            forceSoftware ? oxrsys::encoder::HelperOverride::ForceInProcess
                          : oxrsys::encoder::ParseHelperOverride(initialConfig.encoderHelperMode);
        encodePath_ = oxrsys::encoder::ChooseEncodePath(pathInputs);
        spdlog::info("VideoEncoder: {} encode path for {} - {} (in-process hardware encoder: {})",
                     encodePath_.useHelper ? "out-of-process native-arm64 helper" : "in-process",
                     VideoCodecName(codec_),
                     oxrsys::encoder::DescribeEncodePathReason(encodePath_.reason),
                     hardwareInProcess ? "yes" : "no");
    }

    // RequireHardware is an assertion, not a wish: we only demand it when the
    // query above says this process can have it. The @NO that used to be
    // unconditional is what made a Rosetta host silently get the ~27-40ms/frame
    // software HEVC encoder; now that path is entered knowingly, logged, and
    // (when the helper covers the codec) only as the fallback behind it.
    NSDictionary* encoderSpec = @{
        (NSString*)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder:
            forceSoftware ? @NO : @YES,
        (NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:
            hardwareInProcess ? @YES : @NO,
    };

    VTCompressionSessionRef compressionSession = nullptr;
    bool usedRelaxedHardwareFallback = false;
    OSStatus status = VTCompressionSessionCreate(
        kCFAllocatorDefault,
        width,
        frameHeight_,
        VideoToolboxCodecType(codec_),
        (__bridge CFDictionaryRef)encoderSpec,
        nullptr,
        kCFAllocatorDefault,
        &VideoEncoder::CompressionCallbackBridge::Callback,
        this,
        &compressionSession);
    if (status != noErr && hardwareInProcess)
    {
        usedRelaxedHardwareFallback = true;
        // The query promised a hardware encoder and the create still refused it.
        // Retry without the requirement rather than failing the session: a slow
        // encoder beats no video. Loudly, because it should not happen.
        spdlog::warn("VideoEncoder: hardware-required compression session failed ({}) although a "
                     "hardware {} encoder was reported - retrying without the requirement",
                     status, VideoCodecName(codec_));
        NSDictionary* relaxedSpec = @{
            (NSString*)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES,
            (NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @NO,
        };
        status = VTCompressionSessionCreate(
            kCFAllocatorDefault, width, frameHeight_, VideoToolboxCodecType(codec_),
            (__bridge CFDictionaryRef)relaxedSpec, nullptr, kCFAllocatorDefault,
            &VideoEncoder::CompressionCallbackBridge::Callback, this, &compressionSession);
    }
    if (status != noErr)
    {
        spdlog::error("VideoEncoder: Failed to create compression session: {}", status);
        Shutdown();
        return false;
    }

    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);

    // Define one deterministic SDR color contract for every encoded stream. VideoToolbox embeds
    // these values in H.264/H.265 metadata and uses the matching matrix for RGB-to-YCbCr conversion.
    // The contract lives in EncoderSessionColor.h, shared with the out-of-process helper's session,
    // so the two encode paths cannot drift apart.
    const oxrsys::encoder_color::ApplyResult colorStatus =
        oxrsys::encoder_color::ApplySessionColorProperties(compressionSession);
    if (!colorStatus.ok())
    {
        spdlog::warn("VideoEncoder: failed to apply complete BT.709 color metadata (primaries={} transfer={} matrix={})",
                     colorStatus.primaries, colorStatus.transferFunction, colorStatus.yCbCrMatrix);
    }

    const ConfigValues& config = initialConfig;
    const std::string& preset = config.encoderPreset;
    const bool requestedTenBit = tenBit_ && codec_ == oxr::protocol::VideoCodec::H265;
    const bool inProcessHardwareAllowed =
        !forceSoftware &&
        hardwareInProcess &&
        (!usedRelaxedHardwareFallback || QuerySessionUsesHardware(compressionSession));
    bool inProcessTenBit = false;
    if (requestedTenBit && !inProcessHardwareAllowed)
    {
        // In-process software HEVC Main10 is ~72% slower than 8-bit Main (33.6 ms vs 19.5 ms
        // under Rosetta), so software fallback sessions always downgrade to 8-bit Main.
        VTSessionSetProperty(compressionSession,
            kVTCompressionPropertyKey_ProfileLevel,
            VideoToolboxProfileLevel(codec_, false));
        if (encodePath_.useHelper)
        {
            spdlog::info("VideoEncoder: in-process software fallback session downgraded from HEVC Main10 to 8-bit Main (helper will encode hardware Main10)");
        }
        else
        {
            spdlog::warn("VideoEncoder: downgrading HEVC Main10 to 8-bit Main for in-process software session");
        }
    }
    else
    {
        const OSStatus profileStatus = VTSessionSetProperty(compressionSession,
            kVTCompressionPropertyKey_ProfileLevel,
            VideoToolboxProfileLevel(codec_, requestedTenBit));
        if (requestedTenBit)
        {
            if (profileStatus == noErr)
            {
                inProcessTenBit = true;
                spdlog::info("VideoEncoder: Using HEVC Main10 (10-bit) profile");
            }
            else
            {
                VTSessionSetProperty(compressionSession,
                    kVTCompressionPropertyKey_ProfileLevel,
                    VideoToolboxProfileLevel(codec_, false));
                spdlog::warn("VideoEncoder: HEVC Main10 profile unavailable ({}); falling back to 8-bit Main",
                             profileStatus);
            }
        }
    }
    if (preset == "speed")
    {
        VTSessionSetProperty(compressionSession,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
        spdlog::info("VideoEncoder: Using 'speed' preset (prioritize speed)");
    }
    else if (preset == "quality")
    {
        VTSessionSetProperty(compressionSession,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanFalse);
        spdlog::info("VideoEncoder: Using 'quality' preset");
    }
    else
    {
        spdlog::info("VideoEncoder: Using 'balanced' preset");
    }

    int avgBitrate = bitrateMbps * 1000000;
    CFNumberRef bitrateRef = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &avgBitrate);
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_AverageBitRate, bitrateRef);
    CFRelease(bitrateRef);

    double peakBytesPerSecond = (double)(bitrateMbps * 1000000) * 1.5 / 8.0;
    NSArray* dataRateLimits = @[@(peakBytesPerSecond), @(1.0)];
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)dataRateLimits);

    uint32_t keyframeIntervalSec = config.keyframeIntervalSec;
    int keyframeInterval = keyframeIntervalSec * std::max(fps, 1u);
    CFNumberRef intervalRef = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &keyframeInterval);
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_MaxKeyFrameInterval, intervalRef);
    CFRelease(intervalRef);

    double keyframeDuration = (double)keyframeIntervalSec;
    CFNumberRef durationRef = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat64Type, &keyframeDuration);
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, durationRef);
    CFRelease(durationRef);

    int expectedFps = std::max(fps, 1u);
    CFNumberRef fpsRef = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &expectedFps);
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_ExpectedFrameRate, fpsRef);
    CFRelease(fpsRef);

    int maxFrameDelay = 0;
    CFNumberRef delayRef = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &maxFrameDelay);
    VTSessionSetProperty(compressionSession,
        kVTCompressionPropertyKey_MaxFrameDelayCount, delayRef);
    CFRelease(delayRef);

    OSStatus prepareStatus = VTCompressionSessionPrepareToEncodeFrames(compressionSession);
    if (prepareStatus != noErr && inProcessTenBit)
    {
        spdlog::warn("VideoEncoder: HEVC Main10 failed to prepare ({}); downgrading to 8-bit Main",
                     prepareStatus);
        const OSStatus downgradeStatus = VTSessionSetProperty(compressionSession,
            kVTCompressionPropertyKey_ProfileLevel,
            VideoToolboxProfileLevel(codec_, false));
        if (downgradeStatus != noErr)
        {
            spdlog::warn("VideoEncoder: failed to set 8-bit Main profile after HEVC Main10 prepare failure ({})",
                         downgradeStatus);
        }
        else
        {
            inProcessTenBit = false;
            const OSStatus reprepareStatus = VTCompressionSessionPrepareToEncodeFrames(compressionSession);
            if (reprepareStatus != noErr)
            {
                spdlog::warn("VideoEncoder: failed to re-prepare downgraded 8-bit Main HEVC session ({})",
                             reprepareStatus);
            }
        }
    }
    {
        std::lock_guard<std::mutex> sessionLock(videoToolboxSessionMutex_);
        videoToolbox_.session = compressionSession;
    }

    // Say out loud what this session actually is. The old unconditional
    // RequireHardware=NO meant a Rosetta host ran the software HEVC encoder with
    // nothing in the log to say so; a line here makes that impossible.
    {
        const bool sessionUsesHardware = QuerySessionUsesHardware(compressionSession);
        inProcessSessionHardware_ = sessionUsesHardware;
        if (inProcessTenBit && !sessionUsesHardware)
        {
            spdlog::warn("VideoEncoder: HEVC Main10 session fell back to software; downgrading to 8-bit Main");
            const OSStatus downgradeStatus = VTSessionSetProperty(compressionSession,
                kVTCompressionPropertyKey_ProfileLevel,
                VideoToolboxProfileLevel(codec_, false));
            if (downgradeStatus != noErr)
            {
                spdlog::warn("VideoEncoder: failed to downgrade post-prepare software HEVC session to 8-bit Main ({})",
                             downgradeStatus);
            }
            else
            {
                inProcessTenBit = false;
                const OSStatus reprepareStatus =
                    VTCompressionSessionPrepareToEncodeFrames(compressionSession);
                if (reprepareStatus != noErr)
                {
                    spdlog::warn("VideoEncoder: failed to re-prepare downgraded 8-bit Main HEVC session ({})",
                                 reprepareStatus);
                }
            }
        }
        inProcessTenBitActive_.store(inProcessTenBit, std::memory_order_release);
        if (sessionUsesHardware)
        {
            spdlog::info("VideoEncoder: in-process {} session is hardware-accelerated",
                         VideoCodecName(codec_));
        }
        else if (encodePath_.useHelper)
        {
            spdlog::info("VideoEncoder: in-process {} session is SOFTWARE - kept only as the "
                         "fallback behind the native-arm64 hardware helper",
                         VideoCodecName(codec_));
        }
        else
        {
            spdlog::warn("VideoEncoder: in-process {} session is SOFTWARE ({}) - expect high "
                         "per-frame encode cost",
                         VideoCodecName(codec_),
                         oxrsys::encoder::DescribeEncodePathReason(encodePath_.reason));
        }
    }

    // A software session writes full range for a BGRA source (HEVC Main), which
    // would break the limited-range stream contract exactly when the helper dies
    // and this session takes over mid-stream. Hand it an explicitly video-range
    // 4:2:0 conversion of each frame instead; see EncoderSessionColor.h. Set up
    // now, not on helper death, so the fallback never allocates on the frame path.
    if (!inProcessSessionHardware_ && !CreateVideoRangeConversion(width, frameHeight_))
    {
        spdlog::warn("VideoEncoder: could not set up the video-range conversion for the software "
                     "{} session - its stream may signal full range",
                     VideoCodecName(codec_));
    }

    // VideoToolbox refuses the hardware HEVC encoder to an x86_64/Rosetta
    // process and silently returns a software session instead. When the policy
    // above chose the helper, delegate the per-frame encode to a native-arm64
    // child process that is granted the hardware encoder; this session stays
    // live as the fallback. See runtime/encoder_helper/README.md.
    if (encodePath_.useHelper && !forceSoftware && TryStartHelper())
    {
        spdlog::info("VideoEncoder: hardware {} via the native-arm64 out-of-process helper",
                     VideoCodecName(codec_));
    }

    initialized_ = true;

    spdlog::info("VideoEncoder: Initialized {} encoder {}x{} @ {}fps, {}Mbps (slots={}, keyframe={}s, preset={})",
                  VideoCodecName(codec_), width, height, fps, bitrateMbps, slotCount_, keyframeIntervalSec, preset);
    return true;
    }
}

bool VideoEncoder::CreateVideoRangeConversion(uint32_t width, uint32_t height)
{
    VTPixelTransferSessionRef transfer = oxrsys::encoder_color::CreateVideoRangeTransferSession();
    if (transfer == nullptr)
    {
        return false;
    }
    NSDictionary* poolAttributes = @{
        (NSString*)kCVPixelBufferPoolMinimumBufferCountKey: @(slotCount_),
    };
    NSDictionary* bufferAttributes = @{
        (NSString*)kCVPixelBufferWidthKey: @(width),
        (NSString*)kCVPixelBufferHeightKey: @(height),
        (NSString*)kCVPixelBufferPixelFormatTypeKey:
            @(oxrsys::encoder_color::kVideoRangeSourcePixelFormat),
        (NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVPixelBufferPoolRef pool = nullptr;
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttributes,
                                (__bridge CFDictionaryRef)bufferAttributes,
                                &pool) != kCVReturnSuccess ||
        pool == nullptr)
    {
        VTPixelTransferSessionInvalidate(transfer);
        CFRelease(transfer);
        return false;
    }
    videoToolbox_.videoRangeTransfer = transfer;
    videoToolbox_.videoRangePool = pool;
    spdlog::info("VideoEncoder: software {} session is fed a BT.709 video-range 4:2:0 conversion "
                 "of each frame, keeping the stream limited-range",
                 VideoCodecName(codec_));
    return true;
}

void* VideoEncoder::ConvertToVideoRange(void* bgraPixelBuffer)
{
    VTPixelTransferSessionRef transfer =
        (VTPixelTransferSessionRef)videoToolbox_.videoRangeTransfer;
    CVPixelBufferPoolRef pool = (CVPixelBufferPoolRef)videoToolbox_.videoRangePool;
    if (transfer == nullptr || pool == nullptr || bgraPixelBuffer == nullptr)
    {
        return nullptr;
    }
    CVPixelBufferRef converted = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &converted) !=
            kCVReturnSuccess ||
        converted == nullptr)
    {
        return nullptr;
    }
    const OSStatus status =
        VTPixelTransferSessionTransferImage(transfer, (CVPixelBufferRef)bgraPixelBuffer, converted);
    if (status != noErr)
    {
        if (!videoRangeConversionWarningLogged_.exchange(true))
        {
            spdlog::warn("VideoEncoder: video-range conversion failed ({}); encoding the BGRA "
                         "surface directly, which may signal full range",
                         status);
        }
        CVPixelBufferRelease(converted);
        return nullptr;
    }
    return converted;
}

bool VideoEncoder::TryStartHelper()
{
    const ConfigValues config = Config::Get().GetValues();

    // Resolve the helper binary: explicit config, then environment override,
    // then a sibling of the runtime dylib.
    std::string helperPath = config.encoderHelperPath;
    if (const char* environmentPath = std::getenv("OXRSYS_ENCODER_HELPER_PATH"))
    {
        helperPath = environmentPath;
    }
    if (helperPath.empty())
    {
        const std::string& dylibDir = Config::Get().dylibDir;
        helperPath = (dylibDir.empty() ? std::string(".") : dylibDir) + "/oxrsys-encoder-helper";
    }

    // The IOSurface behind each preallocated slot is what the helper encodes
    // from; it is shared zero-copy as a mach send right, never copied.
    std::vector<void*> surfaces(slotCount_, nullptr);
    for (size_t i = 0; i < slotCount_; i++)
    {
        CVPixelBufferRef pixelBuffer = (CVPixelBufferRef)slots_[i].pixelBuffer;
        IOSurfaceRef surface =
            pixelBuffer != nullptr ? CVPixelBufferGetIOSurface(pixelBuffer) : nullptr;
        if (surface == nullptr)
        {
            spdlog::warn("VideoEncoder: encoder helper disabled - slot {} is not IOSurface-backed",
                         i);
            return false;
        }
        surfaces[i] = (void*)surface;
    }

    EncoderHelperClient::Config helperConfig;
    helperConfig.width = width_;
    helperConfig.height = frameHeight_;
    helperConfig.fps = fps_;
    helperConfig.bitrateMbps = bitrateMbps_;
    helperConfig.keyframeIntervalSec = config.keyframeIntervalSec;
    helperConfig.preset = config.encoderPreset == "speed"      ? 1u
                          : config.encoderPreset == "quality"  ? 2u
                                                               : 0u;
    // The helper encodes what the client and runtime negotiated, nothing else.
    helperConfig.codec = codec_ == oxr::protocol::VideoCodec::H264
                             ? EncoderHelperClient::Codec::H264
                             : EncoderHelperClient::Codec::H265;
    helperConfig.profile = (tenBit_ && codec_ == oxr::protocol::VideoCodec::H265)
                               ? EncoderHelperClient::Profile::Main10
                               : EncoderHelperClient::Profile::Main;
    helperConfig.helperPath = helperPath;

    auto client = std::make_shared<EncoderHelperClient>();
    client->SetDiedCallback([this]() { OnHelperDied(); });
    const bool started = client->Start(
        helperConfig, surfaces.data(), surfaces.size(),
        [this](uint64_t cookie, const uint8_t* data, size_t size, bool keyframe, int64_t ptsNs) {
            OnHelperNal(cookie, data, size, keyframe, ptsNs);
        },
        [this](uint64_t cookie, bool dropped, double encodeMs, bool keyframe) {
            OnHelperFrameDone(cookie, dropped, encodeMs, keyframe);
        });
    if (!started)
    {
        spdlog::warn("VideoEncoder: native-arm64 hardware helper unavailable - continuing on the "
                     "in-process encoder");
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(helperClientMutex_);
        helperClient_ = std::move(client);
    }
    helperTenBitActive_.store(tenBit_ && codec_ == oxr::protocol::VideoCodec::H265,
                              std::memory_order_release);
    useHelper_.store(true, std::memory_order_release);
    return true;
}

bool VideoEncoder::IsTenBitActive() const
{
    if (!initialized_.load(std::memory_order_acquire))
    {
        return false;
    }
    if (useHelper_.load(std::memory_order_acquire))
    {
        std::shared_ptr<EncoderHelperClient> client = AcquireHelperClient();
        if (client != nullptr && client->IsAlive())
        {
            return helperTenBitActive_.load(std::memory_order_acquire);
        }
    }
    return inProcessTenBitActive_.load(std::memory_order_acquire);
}

int VideoEncoder::EncoderHelperPid() const
{
    if (!useHelper_.load())
    {
        return -1;
    }
    std::shared_ptr<EncoderHelperClient> client = AcquireHelperClient();
    return client != nullptr && client->IsAlive() ? client->HelperPid() : -1;
}

std::shared_ptr<EncoderHelperClient> VideoEncoder::AcquireHelperClient() const
{
    // Only the pointer copy is guarded: callers keep the client alive for the
    // duration of their use, so teardown never frees it underneath them.
    std::lock_guard<std::mutex> lock(helperClientMutex_);
    return helperClient_;
}

void VideoEncoder::StopHelper()
{
    useHelper_.store(false, std::memory_order_release);
    helperTenBitActive_.store(false, std::memory_order_release);
    if (std::shared_ptr<EncoderHelperClient> client = AcquireHelperClient())
    {
        client->Stop();
    }
    // The helper will send no further completions, so reclaim whatever is still
    // in flight: each context owns a slot and a callback-drain lease that
    // Shutdown waits on.
    ReclaimHelperFrames(nullptr);
}

void VideoEncoder::ReleaseHelperClient()
{
    std::lock_guard<std::mutex> lock(helperClientMutex_);
    helperClient_.reset();
}

void VideoEncoder::ReclaimHelperFrames(const char* reason)
{
    std::vector<EncodeFrameContext*> pending;
    {
        std::lock_guard<std::mutex> lock(helperContextMutex_);
        pending.reserve(helperContexts_.size());
        for (const auto& entry : helperContexts_)
        {
            pending.push_back(static_cast<EncodeFrameContext*>(entry.second));
        }
        helperContexts_.clear();
    }
    if (!pending.empty() && reason != nullptr)
    {
        spdlog::warn("VideoEncoder: {} with {} frame(s) in flight - reclaiming their slots",
                     reason, pending.size());
    }
    for (EncodeFrameContext* context : pending)
    {
        FinalizeEncodeFrame(context, true);
    }
}

void VideoEncoder::OnHelperNal(uint64_t cookie, const uint8_t* data, size_t size, bool keyframe,
                               int64_t ptsNs)
{
    // The context stays owned by helperContexts_ until FrameDone, and the helper
    // client delivers NAL and FrameDone from one reader thread in order, so the
    // pointer cannot be finalized underneath this call.
    EncodeFrameContext* context = nullptr;
    {
        std::lock_guard<std::mutex> lock(helperContextMutex_);
        auto it = helperContexts_.find(cookie);
        if (it != helperContexts_.end())
        {
            context = static_cast<EncodeFrameContext*>(it->second);
        }
    }
    if (context == nullptr || !context->nalCallback)
    {
        return;
    }
    try
    {
        context->nalCallback(data, size, keyframe, ptsNs);
    }
    catch (const std::exception& error)
    {
        spdlog::warn("VideoEncoder: helper NAL callback threw: {}", error.what());
    }
    catch (...)
    {
        spdlog::warn("VideoEncoder: helper NAL callback threw an unknown exception");
    }
}

void VideoEncoder::OnHelperFrameDone(uint64_t cookie, bool dropped, double encodeMs, bool keyframe)
{
    EncodeFrameContext* context = nullptr;
    {
        std::lock_guard<std::mutex> lock(helperContextMutex_);
        auto it = helperContexts_.find(cookie);
        if (it != helperContexts_.end())
        {
            context = static_cast<EncodeFrameContext*>(it->second);
            helperContexts_.erase(it);
        }
    }
    if (context == nullptr)
    {
        return;
    }
    context->metrics.keyframe = keyframe;
    // The helper measures the hardware VideoToolbox encode entirely within its
    // own process and reports it in milliseconds; mach clocks are not comparable
    // across the Rosetta boundary, so nothing else it sends is a timestamp.
    context->metrics.encodeSubmitMs = encodeMs;
    FinalizeEncodeFrame(context, dropped);
}

void VideoEncoder::OnHelperDied()
{
    // No completion will ever arrive for these. useHelper_ stays set, but the
    // client now reports not-alive, so EncodeInternal takes the in-process path.
    // Force a keyframe so the client decoder picks up the fallback session's
    // parameter sets (e.g. switching cleanly from helper Main10 to software Main).
    helperTenBitActive_.store(false, std::memory_order_release);
    forceKeyframe_.store(true);
    ReclaimHelperFrames("encoder helper died");
}

void* VideoEncoder::TakeInProcessContext(uint64_t cookie)
{
    std::lock_guard<std::mutex> lock(inProcessContextMutex_);
    auto it = inProcessContexts_.find(cookie);
    if (it == inProcessContexts_.end())
    {
        return nullptr;
    }
    void* context = it->second;
    inProcessContexts_.erase(it);
    return context;
}

void VideoEncoder::ReclaimInProcessFrames(const char* reason)
{
    std::vector<EncodeFrameContext*> pending;
    {
        std::lock_guard<std::mutex> lock(inProcessContextMutex_);
        pending.reserve(inProcessContexts_.size());
        for (const auto& entry : inProcessContexts_)
        {
            pending.push_back(static_cast<EncodeFrameContext*>(entry.second));
        }
        inProcessContexts_.clear();
    }
    if (!pending.empty() && reason != nullptr)
    {
        spdlog::warn("VideoEncoder: {} with {} frame(s) in flight - reclaiming their slots",
                     reason, pending.size());
    }
    for (EncodeFrameContext* context : pending)
    {
        FinalizeEncodeFrame(context, true);
    }
}

bool VideoEncoder::EncodeAlphaPack(void* commandBuffer, void* leftTexture, void* rightTexture, void* outputTexture,
                                   bool stereo, bool eyesSideBySide)
{
    id<MTLCommandBuffer> cmdBuf = (id<MTLCommandBuffer>)commandBuffer;
    id<MTLTexture> leftTex = (id<MTLTexture>)leftTexture;
    id<MTLTexture> rightTex = (id<MTLTexture>)rightTexture;
    id<MTLTexture> dstTexture = (id<MTLTexture>)outputTexture;
    id<MTLComputePipelineState> pipeline = (id<MTLComputePipelineState>)videoToolbox_.alphaPackPipeline;
    if (pipeline == nil || dstTexture.height < (NSUInteger)frameHeight_ ||
        !TextureAllowsUsage(leftTex, MTLTextureUsageShaderRead) ||
        !TextureAllowsUsage(rightTex, MTLTextureUsageShaderRead) ||
        !TextureAllowsUsage(dstTexture, MTLTextureUsageShaderWrite))
    {
        return false;
    }

    MetalAlphaPackUniforms uniforms = {};
    uniforms.outputWidth = width_;
    uniforms.eyeWidth = stereo ? eyeWidth_ : width_;
    uniforms.eyeHeight = height_;
    uniforms.alphaRows = frameHeight_ - height_;
    uniforms.stereo = stereo ? 1u : 0u;
    uniforms.sourceUvScale[0] = eyesSideBySide ? static_cast<float>(uniforms.eyeWidth) / leftTex.width : 1.0f;
    uniforms.sourceUvScale[1] = eyesSideBySide ? static_cast<float>(height_) / leftTex.height : 1.0f;
    uniforms.rightSourceUvOffset[0] = eyesSideBySide ? uniforms.sourceUvScale[0] : 0.0f;
    uniforms.rightSourceUvOffset[1] = 0.0f;

    id<MTLComputeCommandEncoder> computeEncoder = [cmdBuf computeCommandEncoder];
    if (computeEncoder == nil)
    {
        return false;
    }
    [computeEncoder setComputePipelineState:pipeline];
    [computeEncoder setTexture:leftTex atIndex:0];
    [computeEncoder setTexture:rightTex atIndex:1];
    [computeEncoder setTexture:dstTexture atIndex:2];
    [computeEncoder setSamplerState:(id<MTLSamplerState>)videoToolbox_.copySampler atIndex:0];
    [computeEncoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];

    const NSUInteger threadsX = std::max<NSUInteger>(1, std::min<NSUInteger>(pipeline.threadExecutionWidth, 16));
    const NSUInteger threadsY = std::max<NSUInteger>(
        1,
        std::min<NSUInteger>(pipeline.maxTotalThreadsPerThreadgroup / threadsX, 16));
    const MTLSize threadgroups = MTLSizeMake(
        ((NSUInteger)uniforms.outputWidth + threadsX - 1) / threadsX,
        ((NSUInteger)uniforms.alphaRows + threadsY - 1) / threadsY,
        1);
    [computeEncoder dispatchThreadgroups:threadgroups threadsPerThreadgroup:MTLSizeMake(threadsX, threadsY, 1)];
    [computeEncoder endEncoding];
    return true;
}

bool VideoEncoder::Shutdown(std::chrono::nanoseconds timeout)
{
    const auto deadline = Clock::now() + timeout;
    shuttingDown_.store(true);
    initialized_.store(false, std::memory_order_release);
    inProcessTenBitActive_.store(false, std::memory_order_release);
    helperTenBitActive_.store(false, std::memory_order_release);
    // Close admission before starting the VT drain. Existing EncodeInternal
    // calls retain a lease until they either return or transfer it to their
    // Metal/VideoToolbox callback context.
    callbackDrain_.Stop();
    // Stop the helper before the VideoToolbox drain so no new frame is submitted
    // to it, and so frames in flight to it release their slots and drain leases.
    StopHelper();

    {
        std::lock_guard<std::mutex> lock(shutdownMutex_);
        if (!sessionShutdownStarted_)
        {
            sessionShutdownStarted_ = true;
            sessionShutdownComplete_ = false;
            shutdownThread_ = std::thread([this] {
                // CompleteFrames can block in VideoToolbox. Keep it off the
                // OpenXR teardown thread and expose only a bounded retryable
                // wait to xrDestroySwapchain/xrDestroySession. Taking the
                // session lock first also lets an EncodeFrame call that
                // already entered finish before invalidation.
                VTCompressionSessionRef compressionSession = nullptr;
                {
                    std::lock_guard<std::mutex> sessionLock(videoToolboxSessionMutex_);
                    compressionSession =
                        (VTCompressionSessionRef)videoToolbox_.session;
                    videoToolbox_.session = nullptr;
                }
                if (dualEye_) dualEye_->Close();
                if (compressionSession != nullptr)
                {
                    VTCompressionSessionCompleteFrames(compressionSession, kCMTimeInvalid);
                    VTCompressionSessionInvalidate(compressionSession);
                    CFRelease(compressionSession);
                }
                ReclaimInProcessFrames("VideoToolbox session invalidated");
                {
                    std::lock_guard<std::mutex> completionLock(shutdownMutex_);
                    sessionShutdownComplete_ = true;
                }
                shutdownCondition_.notify_all();
            });
        }
    }

    {
        std::unique_lock<std::mutex> lock(shutdownMutex_);
        if (!shutdownCondition_.wait_until(lock, deadline, [this] {
                return sessionShutdownComplete_;
            }))
        {
            spdlog::warn("VideoEncoder: VideoToolbox session drain timed out");
            return false;
        }
    }
    if (shutdownThread_.joinable())
    {
        shutdownThread_.join();
    }

    const auto now = Clock::now();
    if (now >= deadline ||
        !callbackDrain_.StopAndWait(
            std::chrono::duration_cast<std::chrono::nanoseconds>(deadline - now)))
    {
        spdlog::warn("VideoEncoder: asynchronous callback drain timed out");
        return false;
    }
    // Every Metal completion handler has returned, so nothing can still be
    // holding the helper client.
    ReleaseHelperClient();

    {
        std::lock_guard<std::mutex> lock(shutdownMutex_);
        if (resourcesDestroyed_)
        {
            return true;
        }
    }

    dualEye_.reset();
    DestroySlots();

    if (videoToolbox_.scaler != nullptr)
    {
        [(MPSImageBilinearScale*)videoToolbox_.scaler release];
        videoToolbox_.scaler = nullptr;
    }
    if (videoToolbox_.copyPipeline != nullptr)
    {
        [(id<MTLComputePipelineState>)videoToolbox_.copyPipeline release];
        videoToolbox_.copyPipeline = nullptr;
    }
    if (videoToolbox_.copySampler != nullptr)
    {
        [(id<MTLSamplerState>)videoToolbox_.copySampler release];
        videoToolbox_.copySampler = nullptr;
    }
    if (videoToolbox_.foveationPipeline != nullptr)
    {
        [(id<MTLComputePipelineState>)videoToolbox_.foveationPipeline release];
        videoToolbox_.foveationPipeline = nullptr;
    }
    if (videoToolbox_.foveationSampler != nullptr)
    {
        [(id<MTLSamplerState>)videoToolbox_.foveationSampler release];
        videoToolbox_.foveationSampler = nullptr;
    }
    if (videoToolbox_.alphaPackPipeline != nullptr)
    {
        [(id<MTLComputePipelineState>)videoToolbox_.alphaPackPipeline release];
        videoToolbox_.alphaPackPipeline = nullptr;
    }
    if (videoToolbox_.commandQueue != nullptr)
    {
        [(id<MTLCommandQueue>)videoToolbox_.commandQueue release];
        videoToolbox_.commandQueue = nullptr;
    }
    if (videoToolbox_.pixelBufferPool != nullptr)
    {
        CFRelease(videoToolbox_.pixelBufferPool);
        videoToolbox_.pixelBufferPool = nullptr;
    }
    if (videoToolbox_.videoRangeTransfer != nullptr)
    {
        VTPixelTransferSessionInvalidate((VTPixelTransferSessionRef)videoToolbox_.videoRangeTransfer);
        CFRelease(videoToolbox_.videoRangeTransfer);
        videoToolbox_.videoRangeTransfer = nullptr;
    }
    if (videoToolbox_.videoRangePool != nullptr)
    {
        CFRelease(videoToolbox_.videoRangePool);
        videoToolbox_.videoRangePool = nullptr;
    }
    if (videoToolbox_.textureCache != nullptr)
    {
        CFRelease(videoToolbox_.textureCache);
        videoToolbox_.textureCache = nullptr;
    }

    {
        std::lock_guard<std::mutex> lock(shutdownMutex_);
        resourcesDestroyed_ = true;
    }

    spdlog::info("VideoEncoder: Shut down (submitted={} dropped={})",
                  frameCount_, droppedFrameCount_.load());
    if (snapshotWaitSwitches_ > 0)
    {
        spdlog::info("VideoEncoder: snapshot wait switched {} times in this encoder, {} at the end",
                     snapshotWaitSwitches_, snapshotWait_.longWait ? "long" : "short");
    }
    return true;
}

bool VideoEncoder::Encode(FrameImageSource imageSource, int64_t timestampNs, OnNalUnitCallback callback,
                           OnFrameEncodedCallback frameCallback)
{
    FrameSource frameSource = {};
    frameSource.left = std::move(imageSource);
    bool submitted = false;
    @autoreleasepool
    {
        submitted = EncodeInternal(std::move(frameSource), false, timestampNs,
                                   std::move(callback), std::move(frameCallback), {});
    }
    return submitted;
}

bool VideoEncoder::FlushPendingFrames(std::chrono::milliseconds timeout)
{
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    while (true)
    {
        // Retain under the lock, complete outside it: CompleteFrames blocks and would otherwise
        // stall a concurrent EncodeFrame.
        VTCompressionSessionRef compressionSession = nullptr;
        {
            std::lock_guard<std::mutex> sessionLock(videoToolboxSessionMutex_);
            compressionSession = (VTCompressionSessionRef)videoToolbox_.session;
            if (compressionSession && dualEye_) dualEye_->Complete();
            if (compressionSession != nullptr)
            {
                CFRetain(compressionSession);
            }
        }
        if (compressionSession == nullptr)
        {
            return true;
        }
        VTCompressionSessionCompleteFrames(compressionSession, kCMTimeInvalid);
        CFRelease(compressionSession);

        if (inFlightFrameCount_.load() == 0)
        {
            return true;
        }
        if (std::chrono::steady_clock::now() >= deadline)
        {
            return false;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
}

bool VideoEncoder::EncodeStereo(FrameSource frameSource, int64_t timestampNs, OnNalUnitCallback callback,
                                 OnFrameEncodedCallback frameCallback, std::function<bool()> isSuperseded,
                                 OnNalUnitCallback rightCallback)
{
    bool submitted = false;
    @autoreleasepool
    {
        submitted = EncodeInternal(std::move(frameSource), true, timestampNs,
                                   std::move(callback), std::move(frameCallback), isSuperseded, std::move(rightCallback));
    }
    return submitted;
}

// Encode and EncodeStereo drain an autorelease pool around each frame. The runtime is built
// without ARC and its encode thread has no pool of its own, so the autoreleased command buffer
// from [queue commandBuffer] lived until the thread exited. A committed one completes and stops
// counting against the queue; one abandoned by a drop before encode never does, and after the
// queue's 64 the next commandBuffer call blocked the encoder for good.
bool VideoEncoder::EncodeInternal(FrameSource frameSource, bool stereo,
                                   int64_t timestampNs, OnNalUnitCallback callback,
                                   OnFrameEncodedCallback frameCallback,
                                   const std::function<bool()>& isSuperseded, OnNalUnitCallback rightCallback)
{
    if (!frameSource.left.IsValid() ||
        (stereo && !frameSource.right.IsValid()))
    {
        return false;
    }
    if (shuttingDown_.load())
    {
        return false;
    }
    ScopedDrainLease drainLease(callbackDrain_);
    if (!drainLease || shuttingDown_.load())
    {
        return false;
    }
    {
        std::lock_guard<std::mutex> sessionLock(videoToolboxSessionMutex_);
        if (videoToolbox_.session == nullptr)
        {
            return false;
        }
    }


    // Vulkan/MoltenVK snapshots are submitted from xrReleaseSwapchainImage on
    // the application's queue (projection and overlay layers alike, and from
    // xrEndFrame for an overlay whose release took none), behind the
    // application's own rendering, so the fence signals only when the
    // application's GPU frame is done. Wait for those copies only on this
    // encoder worker, never from Session::EndFrame().
    //
    // The wait was min(frame period, 16.7 ms), so that a stalled GPU drops the
    // frame instead of accumulating latency. But then an application whose GPU
    // frame takes longer than one panel period (11.1 ms at 90 Hz) never had a
    // single frame encoded: every snapshot timed out, silently, and the headset
    // got a black stream.
    //
    // So the wait has two modes (SnapshotWaitPolicy.h). While frames arrive on
    // time it is still the short wait, and a stray late frame is dropped as it
    // always was. After three late frames in a row it becomes the long wait, up
    // to 100 ms, and a slow application degrades to a slow picture instead of a
    // black one; two seconds of frames on time bring it back. An application
    // that keeps up gets exactly the wait it had before, and the hysteresis
    // keeps one near the period from flapping between the two.
    //
    // The long wait cannot pile up latency: frameQueue_ is latest-only
    // (StreamingFrameQueue::PushLatest), so while this worker waits, newer
    // frames replace one another in its single pending slot and the next one
    // encoded is the newest. The overlay layers and both eyes share one
    // deadline, so a frame waits at most the one budget. A frame that is ready
    // but whose successor has also finished meanwhile is stale and dropped, so
    // the newer one is encoded next. A frame that is already done returns at
    // once. The wait is still bounded, so a GPU that hangs or a swapchain being
    // torn down lets the worker go: below about 10 fps the frame is dropped.
    const uint64_t snapshotWaitNs = oxrsys::SnapshotWaitNs(snapshotWait_, snapshotWaitSettings_);
    uint64_t snapshotWaitedNs = 0;
    const oxrsys::SnapshotWaitResult snapshotResult = oxrsys::WaitForFrameSnapshots(
        frameSource, stereo, snapshotWaitNs,
        [] { return (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(
                 Clock::now().time_since_epoch()).count(); },
        isSuperseded, snapshotWaitedNs);
    const bool snapshotReady = snapshotResult != oxrsys::SnapshotWaitResult::TimedOut;
    if (oxrsys::RecordSnapshotWait(snapshotWait_, snapshotWaitSettings_, snapshotReady, snapshotWaitedNs))
    {
        // Each switch is counted; a line goes out for the first and then at most one a second, carrying the switches
        // it stood for, so an application that flapped would show as a count, not a flood.
        ++snapshotWaitSwitches_;
        const auto now = Clock::now();
        if (snapshotWaitSwitchesLogged_ == 0 || now - snapshotWaitLastLog_ >= std::chrono::seconds(1))
        {
            const uint64_t unlogged = snapshotWaitSwitches_ - snapshotWaitSwitchesLogged_ - 1;
            if (snapshotWait_.longWait)
            {
                spdlog::info("VideoEncoder: snapshot wait now long ({:.1f} ms) after {} late frames in a row "
                             "(switch {}, {} unlogged since the last line)",
                             (double)snapshotWaitSettings_.longWaitNs / 1.0e6, snapshotWaitSettings_.enterLongAfterLate,
                             snapshotWaitSwitches_, unlogged);
            }
            else
            {
                spdlog::info("VideoEncoder: snapshot wait now short ({:.1f} ms) after {} frames on time in a row "
                             "(switch {}, {} unlogged since the last line)",
                             (double)snapshotWaitSettings_.shortWaitNs / 1.0e6,
                             snapshotWaitSettings_.leaveLongAfterOnTime, snapshotWaitSwitches_, unlogged);
            }
            snapshotWaitSwitchesLogged_ = snapshotWaitSwitches_;
            snapshotWaitLastLog_ = now;
        }
    }
    if (!snapshotReady)
    {
        droppedFrameCount_.fetch_add(1);
        if (frameCallback)
        {
            FrameMetrics metrics = {};
            metrics.frameNumber = frameNumberCounter_.fetch_add(1);
            metrics.timestampNs = timestampNs;
            metrics.frameDropped = true;
            frameCallback(metrics);
        }
        return false;
    }
    if (snapshotResult == oxrsys::SnapshotWaitResult::Superseded)
    {
        // Not an encoder drop: the caller counts it as a replaced frame, as the latest-only queue does.
        return false;
    }

    size_t slotIndex = 0;
    if (!AcquireSlot(slotIndex))
    {
        FrameMetrics metrics = {};
        metrics.frameNumber = frameNumberCounter_.fetch_add(1);
        metrics.timestampNs = timestampNs;
        metrics.frameDropped = true;
        if (frameCallback)
        {
            frameCallback(metrics);
        }
        return false;
    }

    BufferSlot& slot = slots_[slotIndex];
    CVPixelBufferRef pixelBuffer = (CVPixelBufferRef)slot.pixelBuffer;
    CVMetalTextureRef cvMetalTexture = (CVMetalTextureRef)slot.metalTexture;
    id<MTLTexture> dstTexture = CVMetalTextureGetTexture(cvMetalTexture);
    if (pixelBuffer == nullptr || cvMetalTexture == nullptr || dstTexture == nil)
    {
        ReleaseSlot(slotIndex);
        return false;
    }

    id<MTLTexture> leftTex = (__bridge id<MTLTexture>)frameSource.left.GetImage();
    id<MTLTexture> rightTex = stereo ? (__bridge id<MTLTexture>)frameSource.right.GetImage() : nil;
    auto dropAcquiredSlot = [&](const char* reason) {
        const uint64_t drops = preEncodeDropCount_.fetch_add(1) + 1;
        if (reason != nullptr && ShouldLogPreEncodeDrop(drops))
        {
            spdlog::warn("VideoEncoder: dropping frame before encode: {} ({} dropped before encode so far)",
                         reason, drops);
        }
        droppedFrameCount_.fetch_add(1);
        ReleaseSlot(slotIndex);
        if (frameCallback)
        {
            FrameMetrics metrics = {};
            metrics.frameNumber = frameNumberCounter_.fetch_add(1);
            metrics.timestampNs = timestampNs;
            metrics.frameDropped = true;
            frameCallback(metrics);
        }
        return false;
    };
    if (leftTex == nil || (stereo && rightTex == nil))
    {
        return dropAcquiredSlot("missing source texture");
    }

    id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)videoToolbox_.commandQueue;
    if (queue == nil)
    {
        ReleaseSlot(slotIndex);
        return false;
    }
    id<MTLCommandBuffer> cmdBuf = [queue commandBuffer];
    if (cmdBuf == nil)
    {
        ReleaseSlot(slotIndex);
        return false;
    }

    EncodeWaitForFrameImage(cmdBuf, frameSource.left);
    if (stereo)
    {
        EncodeWaitForFrameImage(cmdBuf, frameSource.right);
    }
    for (const auto& overlay : frameSource.overlays)
    {
        EncodeWaitForFrameImage(cmdBuf, overlay.image);
    }
    const bool leftHasOverlay = oxrsys::video::OverlayCompositor::AnyVisibleTo(frameSource.overlays, 0);
    const bool rightHasOverlay = stereo && oxrsys::video::OverlayCompositor::AnyVisibleTo(frameSource.overlays, 1);

    // Crop each eye out of its swapchain sub-rectangle (subImage.imageRect). UE packs both eyes
    // side-by-side in one swapchain, so without this both eyes would receive the full [L|R] frame.
    // The crop target is cached per-eye and only reallocated when size/format actually changes
    // (session start, or a resolution/foveation reconfigure) -- not on every single frame.
    {
        id<MTLDevice> cropDev = queue.device;
        // An eye with a quad or cylinder over it is always copied, full rect if need be:
        // the overlays are drawn into the copy, never into the application's image.
        auto cropEye = [&](id<MTLTexture> tex, FrameImageSource src, void** cachedTexture,
                           bool needsCopy) -> id<MTLTexture> {
            if (tex == nil) return tex;
            if (!src.HasSourceRect())
            {
                if (!needsCopy) return tex;
                src.sourceX = 0;
                src.sourceY = 0;
                src.sourceWidth = (uint32_t)tex.width;
                src.sourceHeight = (uint32_t)tex.height;
            }
            if (!needsCopy &&
                src.sourceX == 0 && src.sourceY == 0 &&
                src.sourceWidth == (uint32_t)tex.width &&
                src.sourceHeight == (uint32_t)tex.height) return tex;

            id<MTLTexture> eye = (__bridge id<MTLTexture>)*cachedTexture;
            if (eye == nil || eye.pixelFormat != tex.pixelFormat ||
                eye.width != (NSUInteger)src.sourceWidth ||
                eye.height != (NSUInteger)src.sourceHeight)
            {
                MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tex.pixelFormat
                                                                                              width:src.sourceWidth
                                                                                             height:src.sourceHeight
                                                                                          mipmapped:NO];
                d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                d.storageMode = MTLStorageModePrivate;
                id<MTLTexture> newEye = [cropDev newTextureWithDescriptor:d];
                if (newEye == nil)
                {
                    return nil;
                }
                if (eye != nil)
                {
                    [eye release];
                }
                eye = newEye;
                *cachedTexture = (void*)eye;
            }

            id<MTLBlitCommandEncoder> cb = [cmdBuf blitCommandEncoder];
            if (cb == nil)
            {
                return nil;
            }
            [cb copyFromTexture:tex sourceSlice:0 sourceLevel:0
                   sourceOrigin:MTLOriginMake(src.sourceX, src.sourceY, 0)
                     sourceSize:MTLSizeMake(src.sourceWidth, src.sourceHeight, 1)
                      toTexture:eye destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
            [cb endEncoding];
            return eye;
        };
        leftTex = cropEye(leftTex, frameSource.left, &slot.leftCropTexture, leftHasOverlay);
        if (leftTex == nil)
        {
            return dropAcquiredSlot("failed to crop left eye texture");
        }
        if (stereo)
        {
            rightTex = cropEye(rightTex, frameSource.right, &slot.rightCropTexture, rightHasOverlay);
            if (rightTex == nil)
            {
                return dropAcquiredSlot("failed to crop right eye texture");
            }
        }
    }

    // Quad and cylinder layers, drawn into each eye from that eye's render pose and fov.
    uint32_t overlaysDrawn = 0;
    if (leftHasOverlay || rightHasOverlay)
    {
        if (overlayCompositor_ == nullptr)
        {
            overlayCompositor_ = std::make_shared<oxrsys::video::OverlayCompositor>();
        }
        const int leftDrawn = leftHasOverlay
            ? overlayCompositor_->Draw((void*)cmdBuf, (void*)leftTex, 0, frameSource.overlays) : 0;
        const int rightDrawn = rightHasOverlay
            ? overlayCompositor_->Draw((void*)cmdBuf, (void*)rightTex, 1, frameSource.overlays) : 0;
        if ((leftDrawn < 0 || rightDrawn < 0) && !overlayFailureLogged_.exchange(true))
        {
            spdlog::warn("VideoEncoder: overlay composition failed; streaming the eyes without their quad/cylinder layers");
        }
        overlaysDrawn = static_cast<uint32_t>(std::max(leftDrawn, 0) + std::max(rightDrawn, 0));
    }

    const auto leftCopyMode = oxrsys::video::SelectTextureCopyMode(
        static_cast<uint64_t>(leftTex.pixelFormat));
    const auto rightCopyMode = stereo
        ? oxrsys::video::SelectTextureCopyMode(static_cast<uint64_t>(rightTex.pixelFormat))
        : oxrsys::video::TextureCopyMode::DirectBgra;
    if (leftCopyMode == oxrsys::video::TextureCopyMode::Unsupported ||
        rightCopyMode == oxrsys::video::TextureCopyMode::Unsupported)
    {
        return dropAcquiredSlot("unsupported Metal source texture format");
    }

    bool forceKeyframe = forceKeyframe_.exchange(false);
    const bool useFoveatedEncoding = stereo &&
        foveationSettings_.enabled &&
        videoToolbox_.foveationPipeline != nullptr &&
        videoToolbox_.foveationSampler != nullptr &&
        slot.foveatedScratchTexture != nullptr;
    bool needsDownscale = stereo
        ? (leftTex.width != (NSUInteger)eyeWidth_ || leftTex.height != (NSUInteger)height_ ||
           rightTex.width != (NSUInteger)eyeWidth_ || rightTex.height != (NSUInteger)height_)
        : (leftTex.width != (NSUInteger)width_ || leftTex.height != (NSUInteger)height_);
    const bool needsExplicitConversion =
        leftCopyMode == oxrsys::video::TextureCopyMode::ComputeConversion ||
        rightCopyMode == oxrsys::video::TextureCopyMode::ComputeConversion;

    if (frameCount_ == 0)
    {
        spdlog::info("VideoEncoder: submit {} frame srcL={}x{} srcR={}x{} dst={}x{} downscale={} conversion={}",
                      stereo ? "stereo" : "mono",
                      (uint32_t)leftTex.width, (uint32_t)leftTex.height,
                      stereo ? (uint32_t)rightTex.width : 0,
                      stereo ? (uint32_t)rightTex.height : 0,
                      (uint32_t)dstTexture.width, (uint32_t)dstTexture.height,
                      useFoveatedEncoding ? true : needsDownscale,
                      needsExplicitConversion);
        if (useFoveatedEncoding)
        {
            spdlog::info("VideoEncoder: foveated path targetEye={}x{} encoded={}x{} ratio={:.4f}x{:.4f} via compute scratch texture",
                          foveationSettings_.targetEyeWidth,
                          foveationSettings_.targetEyeHeight,
                          width_,
                          height_,
                          foveationSettings_.eyeWidthRatio,
                          foveationSettings_.eyeHeightRatio);
        }
    }

    if (useFoveatedEncoding)
    {
        id<MTLTexture> foveatedDstTexture = (id<MTLTexture>)slot.foveatedScratchTexture;
        if (foveatedDstTexture == nil ||
            foveatedDstTexture.width != (NSUInteger)width_ ||
            foveatedDstTexture.height != (NSUInteger)height_ ||
            rightTex.width != leftTex.width ||
            rightTex.height != leftTex.height ||
            !TextureAllowsUsage(leftTex, MTLTextureUsageShaderRead) ||
            !TextureAllowsUsage(rightTex, MTLTextureUsageShaderRead) ||
            !TextureAllowsUsage(foveatedDstTexture, MTLTextureUsageShaderWrite) ||
            (width_ % 2u) != 0 ||
            eyeWidth_ == 0 ||
            height_ == 0 ||
            !IsFoveationSettingsValid(foveationSettings_,
                                      (uint32_t)leftTex.width,
                                      (uint32_t)leftTex.height))
        {
            return dropAcquiredSlot("invalid foveated texture, dimensions, usage, or settings");
        }

        MetalFoveationUniforms uniforms = {};
        uniforms.centerSize = {foveationSettings_.centerSizeX, foveationSettings_.centerSizeY};
        uniforms.centerShift = {foveationSettings_.centerShiftX, foveationSettings_.centerShiftY};
        uniforms.rightCenterShift = uniforms.centerShift;
        if (foveationSettings_.eyeCentered)
        {
            const float* leftFov = frameSource.left.fov;
            const float* rightFov = frameSource.right.fov;
            float leftX = 0.0f;
            float leftY = 0.0f;
            float rightX = 0.0f;
            float rightY = 0.0f;
            oxr::protocol::EyeCenterShifts(leftFov[0], leftFov[1], leftFov[2], leftFov[3],
                                           foveationSettings_.centerSizeX, foveationSettings_.centerSizeY,
                                           leftX, leftY);
            oxr::protocol::EyeCenterShifts(rightFov[0], rightFov[1], rightFov[2], rightFov[3],
                                           foveationSettings_.centerSizeX, foveationSettings_.centerSizeY,
                                           rightX, rightY);
            uniforms.centerShift = {leftX, leftY};
            uniforms.rightCenterShift = {rightX, rightY};
        }
        uniforms.edgeRatio = {foveationSettings_.edgeRatioX, foveationSettings_.edgeRatioY};
        uniforms.eyeSizeRatio = {foveationSettings_.eyeWidthRatio, foveationSettings_.eyeHeightRatio};
        uniforms.sourceSrgb = {
            oxrsys::video::IsSrgbTextureFormat(static_cast<uint64_t>(leftTex.pixelFormat)) ? 1u : 0u,
            oxrsys::video::IsSrgbTextureFormat(static_cast<uint64_t>(rightTex.pixelFormat)) ? 1u : 0u,
        };

        id<MTLComputeCommandEncoder> computeEncoder = [cmdBuf computeCommandEncoder];
        if (computeEncoder == nil)
        {
            return dropAcquiredSlot("failed to create foveated compute encoder");
        }
        id<MTLComputePipelineState> pipeline =
            (id<MTLComputePipelineState>)videoToolbox_.foveationPipeline;
        [computeEncoder setComputePipelineState:pipeline];
        [computeEncoder setTexture:leftTex atIndex:0];
        [computeEncoder setTexture:rightTex atIndex:1];
        [computeEncoder setTexture:foveatedDstTexture atIndex:2];
        [computeEncoder setSamplerState:(id<MTLSamplerState>)videoToolbox_.foveationSampler
                                atIndex:0];
        [computeEncoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];

        const NSUInteger threadsX = std::max<NSUInteger>(1, std::min<NSUInteger>(pipeline.threadExecutionWidth, 16));
        const NSUInteger threadsY = std::max<NSUInteger>(
            1,
            std::min<NSUInteger>(pipeline.maxTotalThreadsPerThreadgroup / threadsX, 16));
        const MTLSize threadsPerGroup = MTLSizeMake(threadsX, threadsY, 1);
        const MTLSize threadgroups = MTLSizeMake(
            ((NSUInteger)width_ + threadsX - 1) / threadsX,
            ((NSUInteger)height_ + threadsY - 1) / threadsY,
            1);
        [computeEncoder dispatchThreadgroups:threadgroups threadsPerThreadgroup:threadsPerGroup];
        [computeEncoder endEncoding];

        id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
        if (blit == nil)
        {
            return dropAcquiredSlot("failed to create foveated blit encoder");
        }
        [blit copyFromTexture:foveatedDstTexture
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(width_, height_, 1)
                    toTexture:dstTexture
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    }
    else if (needsExplicitConversion)
    {
        id<MTLComputePipelineState> pipeline =
            (id<MTLComputePipelineState>)videoToolbox_.copyPipeline;
        id<MTLSamplerState> sampler =
            (id<MTLSamplerState>)videoToolbox_.copySampler;
        const bool leftCopied = EncodeVideoTextureCopy(
            cmdBuf, pipeline, sampler, leftTex, dstTexture,
            MTLOriginMake(0, 0, 0),
            MTLSizeMake(stereo ? eyeWidth_ : width_, height_, 1),
            oxrsys::video::IsSrgbTextureFormat(
                static_cast<uint64_t>(leftTex.pixelFormat)));
        const bool rightCopied = !stereo || EncodeVideoTextureCopy(
            cmdBuf, pipeline, sampler, rightTex, dstTexture,
            MTLOriginMake(eyeWidth_, 0, 0),
            MTLSizeMake(eyeWidth_, height_, 1),
            oxrsys::video::IsSrgbTextureFormat(
                static_cast<uint64_t>(rightTex.pixelFormat)));
        if (!leftCopied || !rightCopied)
        {
            return dropAcquiredSlot("failed explicit Metal texture conversion");
        }
    }
    else if (stereo && needsDownscale)
    {
        id<MTLComputePipelineState> pipeline =
            (id<MTLComputePipelineState>)videoToolbox_.copyPipeline;
        id<MTLSamplerState> sampler =
            (id<MTLSamplerState>)videoToolbox_.copySampler;
        const bool bicubicDownscaled =
            EncodeVideoTextureCopy(cmdBuf, pipeline, sampler, leftTex, dstTexture,
                                   MTLOriginMake(0, 0, 0),
                                   MTLSizeMake(eyeWidth_, height_, 1),
                                   false) &&
            EncodeVideoTextureCopy(cmdBuf, pipeline, sampler, rightTex, dstTexture,
                                   MTLOriginMake(eyeWidth_, 0, 0),
                                   MTLSizeMake(eyeWidth_, height_, 1),
                                   false);
        if (!bicubicDownscaled)
        {
            id<MTLTexture> tmpLeft = (id<MTLTexture>)slot.tmpLeftTexture;
            id<MTLTexture> tmpRight = (id<MTLTexture>)slot.tmpRightTexture;
            MPSImageBilinearScale* scaler = (MPSImageBilinearScale*)videoToolbox_.scaler;
            [scaler encodeToCommandBuffer:cmdBuf sourceTexture:leftTex destinationTexture:tmpLeft];
            [scaler encodeToCommandBuffer:cmdBuf sourceTexture:rightTex destinationTexture:tmpRight];

            id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
            [blit copyFromTexture:tmpLeft
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(eyeWidth_, height_, 1)
                        toTexture:dstTexture
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit copyFromTexture:tmpRight
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(eyeWidth_, height_, 1)
                        toTexture:dstTexture
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(eyeWidth_, 0, 0)];
            [blit endEncoding];
        }
    }
    else if (stereo)
    {
        id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
        NSUInteger leftCopyW = MIN(leftTex.width, (NSUInteger)eyeWidth_);
        NSUInteger leftCopyH = MIN(leftTex.height, (NSUInteger)height_);
        [blit copyFromTexture:leftTex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(leftCopyW, leftCopyH, 1)
                    toTexture:dstTexture
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];

        NSUInteger rightCopyW = MIN(rightTex.width, (NSUInteger)eyeWidth_);
        NSUInteger rightCopyH = MIN(rightTex.height, (NSUInteger)height_);
        [blit copyFromTexture:rightTex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(rightCopyW, rightCopyH, 1)
                    toTexture:dstTexture
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(eyeWidth_, 0, 0)];
        [blit endEncoding];
    }
    else if (needsDownscale)
    {
        MPSImageBilinearScale* scaler = (MPSImageBilinearScale*)videoToolbox_.scaler;
        [scaler encodeToCommandBuffer:cmdBuf sourceTexture:leftTex destinationTexture:dstTexture];
    }
    else
    {
        id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
        NSUInteger copyW = MIN(leftTex.width, dstTexture.width);
        NSUInteger copyH = MIN(leftTex.height, dstTexture.height);
        [blit copyFromTexture:leftTex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(copyW, copyH, 1)
                    toTexture:dstTexture
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    }

    // Foveated eyes carry their alpha in the scratch image, so the alpha rows follow the same foveation.
    id<MTLTexture> foveatedEyes = useFoveatedEncoding ? (id<MTLTexture>)slot.foveatedScratchTexture : nil;
    const bool packedAlphaPacked = !packedAlpha_ ||
        (foveatedEyes != nil
            ? EncodeAlphaPack((void*)cmdBuf, (void*)foveatedEyes, (void*)foveatedEyes, (void*)dstTexture, stereo, true)
            : EncodeAlphaPack((void*)cmdBuf, (void*)leftTex, (void*)(stereo ? rightTex : leftTex), (void*)dstTexture,
                              stereo, false));
    if (!packedAlphaPacked)
    {
        return dropAcquiredSlot("failed to pack eye alpha");
    }

    if (dualEye_ && (!stereo || !rightCallback || !callback ||
                     !dualEye_->Copy(cmdBuf, dstTexture, slotIndex)))
        return dropAcquiredSlot("dual eye copy failed");

    auto* context = new EncodeFrameContext();
    context->rightCallback = std::move(rightCallback);
    context->nalCallback = std::move(callback);
    context->frameCallback = std::move(frameCallback);
    context->releaseSlot = [this](size_t releasedSlotIndex) {
        ReleaseSlot(releasedSlotIndex);
    };
    context->callbackDrain = &callbackDrain_;
    context->frameSource = std::move(frameSource);
    context->slotIndex = slotIndex;
    context->metrics.frameNumber = frameNumberCounter_.fetch_add(1);
    context->metrics.timestampNs = timestampNs;
    context->metrics.keyframe = forceKeyframe;
    context->codec = codec_;
    context->encodeStart = Clock::now();
    context->encodeSubmitFinished = context->encodeStart;

    [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> commandBuffer)
    {
        if (commandBuffer.status != MTLCommandBufferStatusCompleted || this->shuttingDown_.load())
        {
            FinalizeEncodeFrame(context, true);
            return;
        }

        context->metrics.gpuCopyMs = ToMilliseconds(Clock::now() - context->encodeStart);
        this->RecordOverlayGpuTime(overlaysDrawn,
                                   (commandBuffer.GPUEndTime - commandBuffer.GPUStartTime) * 1000.0);

        if (this->dualEye_)
        {
            std::lock_guard<std::mutex> lock(this->videoToolboxSessionMutex_);
            if (!this->videoToolbox_.session || this->shuttingDown_)
                FinalizeEncodeFrame(context, true);
            else
                this->dualEye_->Submit(context, forceKeyframe);
            return;
        }
        // Preferred path: delegate the VideoToolbox encode to the native-arm64
        // helper, which is granted the hardware HEVC encoder. Composition into
        // this slot's IOSurface has completed (this is the command buffer's
        // completion handler), so the helper reads finished pixels.
        //
        // Publishing the context (inserting it into helperContexts_) hands its
        // ownership away: from that instant the helper's reader thread may
        // finalize and delete it - on FrameDone, or on helper death via
        // OnHelperDied -> ReclaimHelperFrames, which reclaims every published
        // context whether or not it was ever submitted. So everything the
        // submit needs is read out of `context` BEFORE publishing, and
        // `context` is not dereferenced again on this thread afterwards.
        std::shared_ptr<EncoderHelperClient> helperClient =
            this->useHelper_.load() ? this->AcquireHelperClient() : nullptr;
        if (helperClient != nullptr && helperClient->IsAlive())
        {
            // A per-encoder sequence number, not the context's address: an
            // address can be reused by the next frame's context as soon as this
            // one is freed, and the orphan lookup below must never find (and
            // finalize) a different frame than the one it published.
            const uint64_t cookie = this->nextHelperCookie_.fetch_add(1) + 1;
            const uint32_t slot = (uint32_t)context->slotIndex;
            context->metrics.encodeSubmitMs = 0.0;
            context->encodeSubmitFinished = Clock::now();
            {
                std::lock_guard<std::mutex> lock(this->helperContextMutex_);
                this->helperContexts_[cookie] = context;
            }
            // `context` is published: only `cookie` identifies it from here on.
            if (!helperClient->SubmitFrame(cookie, slot, timestampNs, forceKeyframe))
            {
                // Never sent: the helper was already gone, or died under this
                // write (EPIPE; the client has marked it dead). No completion
                // will come for this frame. OnHelperDied may already have
                // reclaimed it; otherwise take it back here. Looked up by
                // cookie, never through the `context` pointer, which may
                // already have been finalized. A frame that WAS sent is left to
                // the helper: FrameDone, or OnHelperDied if it never answers.
                EncodeFrameContext* orphan = nullptr;
                {
                    std::lock_guard<std::mutex> lock(this->helperContextMutex_);
                    auto it = this->helperContexts_.find(cookie);
                    if (it != this->helperContexts_.end())
                    {
                        orphan = static_cast<EncodeFrameContext*>(it->second);
                        this->helperContexts_.erase(it);
                    }
                }
                if (orphan != nullptr)
                {
                    FinalizeEncodeFrame(orphan, true);
                }
            }
            return;
        }

        CFMutableDictionaryRef frameProps = nullptr;
        if (forceKeyframe)
        {
            frameProps = CFDictionaryCreateMutable(kCFAllocatorDefault, 1,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            CFDictionarySetValue(frameProps,
                kVTEncodeFrameOptionKey_ForceKeyFrame, kCFBooleanTrue);
        }

        CMTime presentationTime = CMTimeMake(timestampNs, 1000000000);
        const auto submitStart = Clock::now();
        OSStatus status = noErr;
        EncodeFrameContext* failedContext = nullptr;
        {
            // Shutdown detaches and invalidates the VT session under the same
            // lock. Recheck after locking so a Metal completion racing teardown
            // cannot submit through a released VTCompressionSessionRef.
            std::lock_guard<std::mutex> sessionLock(this->videoToolboxSessionMutex_);
            VTCompressionSessionRef compressionSession =
                (VTCompressionSessionRef)this->videoToolbox_.session;
            if (this->shuttingDown_.load() || compressionSession == nullptr)
            {
                context->encodeSubmitFinished = Clock::now();
                failedContext = context;
            }
            else
            {
                // A software session encodes a video-range 4:2:0 copy of the
                // slot (EncoderSessionColor.h); VideoToolbox retains it for as
                // long as it needs it, so the local reference is dropped below.
                CVPixelBufferRef videoRangeBuffer =
                    (CVPixelBufferRef)this->ConvertToVideoRange(pixelBuffer);

                // Publish ownership BEFORE calling VTCompressionSessionEncodeFrame:
                // VideoToolbox may invoke CompressionCallbackBridge::Callback
                // synchronously before returning or concurrently on another thread,
                // finalizing and deleting `context`. Record submit telemetry here
                // and never dereference `context` again once published; identify it
                // only by cookie if the encode call fails without running the callback.
                static_assert(sizeof(uintptr_t) >= sizeof(uint64_t));
                const uint64_t cookie = this->nextInProcessCookie_.fetch_add(1) + 1;
                const auto submitReady = Clock::now();
                context->metrics.encodeSubmitMs = ToMilliseconds(submitReady - submitStart);
                context->encodeSubmitFinished = submitReady;
                {
                    std::lock_guard<std::mutex> contextLock(this->inProcessContextMutex_);
                    this->inProcessContexts_[cookie] = context;
                }

                status = VTCompressionSessionEncodeFrame(
                    compressionSession,
                    videoRangeBuffer != nullptr ? videoRangeBuffer : pixelBuffer,
                    presentationTime,
                    kCMTimeInvalid,
                    frameProps,
                    reinterpret_cast<void*>(static_cast<uintptr_t>(cookie)),
                    nullptr);
                if (videoRangeBuffer != nullptr)
                {
                    CVPixelBufferRelease(videoRangeBuffer);
                }

                if (status != noErr)
                {
                    // Reclaim while still holding videoToolboxSessionMutex_ so
                    // Shutdown cannot destroy `this` yet. If the callback already
                    // ran synchronously for this failed frame, the cookie is gone
                    // and we do not double-finalize.
                    failedContext =
                        static_cast<EncodeFrameContext*>(this->TakeInProcessContext(cookie));
                }
            }
        }

        if (frameProps != nullptr)
        {
            CFRelease(frameProps);
        }

        if (status != noErr)
        {
            spdlog::warn("VideoEncoder: VTCompressionSessionEncodeFrame failed: {}", status);
        }

        if (failedContext != nullptr)
        {
            FinalizeEncodeFrame(failedContext, true);
        }
    }];

    drainLease.TransferToCallback();
    [cmdBuf commit];

    frameCount_++;
    return true;
}

bool VideoEncoder::AcquireSlot(size_t& outSlotIndex)
{
    std::lock_guard<std::mutex> lock(slotMutex_);
    for (size_t i = 0; i < slotCount_; i++)
    {
        if (!slots_[i].inUse)
        {
            slots_[i].inUse = true;
            inFlightFrameCount_.fetch_add(1);
            outSlotIndex = i;
            return true;
        }
    }

    droppedFrameCount_.fetch_add(1);
    return false;
}

void VideoEncoder::ReleaseSlot(size_t slotIndex)
{
    std::lock_guard<std::mutex> lock(slotMutex_);
    if (slotIndex >= slotCount_ || !slots_[slotIndex].inUse)
    {
        return;
    }

    slots_[slotIndex].inUse = false;
    uint32_t current = inFlightFrameCount_.load();
    if (current > 0)
    {
        inFlightFrameCount_.fetch_sub(1);
    }
}

void VideoEncoder::DestroySlots()
{
    std::lock_guard<std::mutex> lock(slotMutex_);
    for (BufferSlot& slot : slots_)
    {
        slot.inUse = false;

        if (slot.tmpLeftTexture != nullptr)
        {
            [(id<MTLTexture>)slot.tmpLeftTexture release];
            slot.tmpLeftTexture = nullptr;
        }
        if (slot.tmpRightTexture != nullptr)
        {
            [(id<MTLTexture>)slot.tmpRightTexture release];
            slot.tmpRightTexture = nullptr;
        }
        if (slot.foveatedScratchTexture != nullptr)
        {
            [(id<MTLTexture>)slot.foveatedScratchTexture release];
            slot.foveatedScratchTexture = nullptr;
        }
        if (slot.leftCropTexture != nullptr)
        {
            [(id<MTLTexture>)slot.leftCropTexture release];
            slot.leftCropTexture = nullptr;
        }
        if (slot.rightCropTexture != nullptr)
        {
            [(id<MTLTexture>)slot.rightCropTexture release];
            slot.rightCropTexture = nullptr;
        }
        if (slot.metalTexture != nullptr)
        {
            CFRelease(slot.metalTexture);
            slot.metalTexture = nullptr;
        }
        if (slot.pixelBuffer != nullptr)
        {
            CVPixelBufferRelease((CVPixelBufferRef)slot.pixelBuffer);
            slot.pixelBuffer = nullptr;
        }
    }

    inFlightFrameCount_.store(0);
}

void VideoEncoder::RecordOverlayGpuTime(uint32_t overlaysDrawn, double gpuMs)
{
    std::lock_guard<std::mutex> lock(overlayStatsMutex_);
    (overlaysDrawn > 0 ? overlayGpuMsWith_ : overlayGpuMsWithout_).push_back(gpuMs);
    overlayLayerDraws_ += overlaysDrawn;
    const auto now = std::chrono::steady_clock::now();
    if (overlayGpuMsWith_.empty() && overlayStatsSeenOverlay_ == false)
    {
        // Nothing to report until an application has submitted an overlay once.
        overlayGpuMsWithout_.clear();
        overlayStatsLogged_ = now;
        return;
    }
    overlayStatsSeenOverlay_ = true;
    if (now - overlayStatsLogged_ < std::chrono::seconds(5))
    {
        return;
    }
    auto summarize = [](std::vector<double>& v, double& p50, double& p95) {
        p50 = p95 = 0.0;
        if (v.empty()) return;
        std::sort(v.begin(), v.end());
        p50 = v[v.size() / 2];
        p95 = v[std::min(v.size() - 1, (v.size() * 95) / 100)];
    };
    double withP50 = 0, withP95 = 0, withoutP50 = 0, withoutP95 = 0;
    summarize(overlayGpuMsWith_, withP50, withP95);
    summarize(overlayGpuMsWithout_, withoutP50, withoutP95);
    spdlog::info("VideoEncoder: overlays: {} frames with ({} layer draws), {} without; encoder command buffer GPU p50/p95 {:.3f}/{:.3f} ms with, {:.3f}/{:.3f} ms without",
                 overlayGpuMsWith_.size(), overlayLayerDraws_, overlayGpuMsWithout_.size(),
                 withP50, withP95, withoutP50, withoutP95);
    overlayGpuMsWith_.clear();
    overlayGpuMsWithout_.clear();
    overlayLayerDraws_ = 0;
    overlayStatsLogged_ = now;
}

void VideoEncoder::ForceKeyframe()
{
    forceKeyframe_.store(true);
}

void VideoEncoder::SetBitrate(uint32_t bitrateMbps)
{
    @autoreleasepool
    {
        bool notifyHelper = false;
        OSStatus status = noErr;
        uint32_t previousBitrateMbps = 0;
        {
            std::lock_guard<std::mutex> sessionLock(videoToolboxSessionMutex_);
            VTCompressionSessionRef compressionSession =
                (VTCompressionSessionRef)videoToolbox_.session;
            if (compressionSession == nullptr || bitrateMbps == bitrateMbps_)
            {
                return;
            }

            previousBitrateMbps = bitrateMbps_;
            notifyHelper = useHelper_.load();

            int avgBitrate = bitrateMbps * 1000000;
            CFNumberRef bitrateRef =
                CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &avgBitrate);
            status = VTSessionSetProperty(
                compressionSession, kVTCompressionPropertyKey_AverageBitRate, bitrateRef);
            CFRelease(bitrateRef);

            if (status == noErr)
            {
                double peakBytesPerSecond = (double)(bitrateMbps * 1000000) * 1.5 / 8.0;
                NSArray* dataRateLimits = @[@(peakBytesPerSecond), @(1.0)];
                VTSessionSetProperty(compressionSession,
                    kVTCompressionPropertyKey_DataRateLimits,
                    (__bridge CFArrayRef)dataRateLimits);

                bitrateMbps_ = bitrateMbps;
            }
        }

        // Keep the out-of-process helper's bitrate in lockstep with the in-process
        // fallback session.
        if (notifyHelper)
        {
            if (std::shared_ptr<EncoderHelperClient> client = AcquireHelperClient();
                client != nullptr && client->IsAlive())
            {
                client->SetBitrate(bitrateMbps);
            }
        }

        if (status == noErr)
        {
            spdlog::info("VideoEncoder: Bitrate changed {} -> {} Mbps",
                         previousBitrateMbps, bitrateMbps);
        }
        else
        {
            spdlog::warn("VideoEncoder: Failed to set bitrate to {} Mbps: {}",
                         bitrateMbps, status);
        }
    }
}

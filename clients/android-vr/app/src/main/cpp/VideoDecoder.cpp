// SPDX-License-Identifier: MPL-2.0

#include "VideoDecoder.h"

#include <android/hardware_buffer.h>
#include <android/log.h>
#include <android/native_window.h>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <media/NdkMediaFormat.h>
#include <Protocol.h>

#define LOG_TAG "OXRSys-Decoder"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace oxr
{

namespace
{

const char* CodecMimeType(protocol::VideoCodec codec)
{
    switch (codec)
    {
        case protocol::VideoCodec::H264:
            return "video/avc";
        case protocol::VideoCodec::H265:
            return "video/hevc";
        case protocol::VideoCodec::AV1:
        default:
            return nullptr;
    }
}

const char* CodecDisplayName(protocol::VideoCodec codec)
{
    switch (codec)
    {
        case protocol::VideoCodec::H264:
            return "H.264";
        case protocol::VideoCodec::AV1:
            return "AV1";
        case protocol::VideoCodec::H265:
        default:
            return "H.265";
    }
}

int64_t SteadyClockNowNs()
{
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

} // namespace

VideoDecoder::~VideoDecoder()
{
    Shutdown();
}

bool VideoDecoder::Initialize(uint32_t width, uint32_t height, uint32_t maxWidth, uint32_t maxHeight,
                              protocol::VideoCodec videoCodec, bool paired)
{
    const char* mimeType = CodecMimeType(videoCodec);
    if (mimeType == nullptr)
    {
        LOGE("Unsupported video codec: %u", static_cast<uint32_t>(videoCodec));
        return false;
    }

    if (width == 0 || height == 0)
    {
        LOGE("Invalid video decoder dimensions: %ux%u", width, height);
        return false;
    }

    const uint32_t newMaxWidth = std::max(width, maxWidth);
    const uint32_t newMaxHeight = std::max(height, maxHeight);

    AImageReader* newImageReader = nullptr;
    ANativeWindow* newOutputWindow = nullptr;
    AMediaCodec* newCodec = nullptr;

    auto cleanupLocal = [&]() {
        if (newCodec != nullptr)
        {
            AMediaCodec_delete(newCodec);
            newCodec = nullptr;
        }
        // newOutputWindow is owned by newImageReader, do not release separately.
        newOutputWindow = nullptr;
        if (newImageReader != nullptr)
        {
            AImageReader_delete(newImageReader);
            newImageReader = nullptr;
        }
    };

    // Create AImageReader as the output surface for MediaCodec.
    // We use AHardwareBuffer from the decoded AImage for zero-copy GPU rendering
    // via EGLImage + GL_TEXTURE_EXTERNAL_OES. This avoids CPU YUV access which
    // doesn't work on Quest (Qualcomm UBWC format hides UV plane data).
    media_status_t imgStatus = AImageReader_new(
        newMaxWidth, newMaxHeight,
        AIMAGE_FORMAT_YUV_420_888,
        3,  // current, staged and one pending paired image
        &newImageReader);

    if (imgStatus != AMEDIA_OK || newImageReader == nullptr)
    {
        LOGE("Failed to create AImageReader: %d", imgStatus);
        cleanupLocal();
        return false;
    }

    // Get the ANativeWindow from the image reader (used as MediaCodec output surface)
    imgStatus = AImageReader_getWindow(newImageReader, &newOutputWindow);
    if (imgStatus != AMEDIA_OK || newOutputWindow == nullptr)
    {
        LOGE("Failed to get ANativeWindow from AImageReader: %d", imgStatus);
        cleanupLocal();
        return false;
    }

    LOGI("AImageReader created: %ux%u, format=YUV_420_888", newMaxWidth, newMaxHeight);

    // Create decoder for the selected stream codec in local handles before committing.
    newCodec = AMediaCodec_createDecoderByType(mimeType);
    if (newCodec == nullptr)
    {
        LOGE("Failed to create %s decoder (%s)", CodecDisplayName(videoCodec), mimeType);
        cleanupLocal();
        return false;
    }

    // Configure decoder
    AMediaFormat* format = AMediaFormat_new();
    if (format == nullptr)
    {
        LOGE("Failed to allocate AMediaFormat");
        cleanupLocal();
        return false;
    }
    AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, mimeType);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
    // Adaptive playback: output buffers sized for the largest stream, so a size change needs no new decoder.
    AMediaFormat_setInt32(format, "max-width", static_cast<int32_t>(newMaxWidth));
    AMediaFormat_setInt32(format, "max-height", static_cast<int32_t>(newMaxHeight));
    const uint64_t pixelCount =
        static_cast<uint64_t>(newMaxWidth) * static_cast<uint64_t>(newMaxHeight);
    const uint64_t maxInputSize = std::clamp<uint64_t>(
        pixelCount * 4u,
        2u * 1024u * 1024u,
        protocol::TCP_MAX_RECORD_PAYLOAD);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE,
                          static_cast<int32_t>(maxInputSize));

    // Low latency mode (Android 11+)
    AMediaFormat_setInt32(format, "low-latency", 1);
    if (videoCodec == protocol::VideoCodec::H264)
    {
        // Qualcomm (Quest XR2) decoders ignore "low-latency" for H.264 streams whose VUI lacks
        // bitstream_restriction and hold a full DPB (~16 frames, ~220 ms at 72 Hz) before
        // output. These are the vendor keys ALVR sets: emit pictures in decode order and use
        // the Qualcomm low-latency path. Decoders that do not know a key ignore it.
        // Decode order equals display order only because the host encoders disable frame
        // reordering (kVTCompressionPropertyKey_AllowFrameReordering = false).
        AMediaFormat_setInt32(format, "vendor.qti-ext-dec-picture-order.enable", 1);
        AMediaFormat_setInt32(format, "vendor.qti-ext-dec-low-latency.enable", 1);
    }
    AMediaFormat_setInt32(format, "priority", 0); // realtime

    // Configure with the AImageReader's surface as output
    media_status_t status = AMediaCodec_configure(
        newCodec, format, newOutputWindow, nullptr, 0);
    AMediaFormat_delete(format);

    if (status != AMEDIA_OK)
    {
        LOGE("Failed to configure decoder with surface: %d", status);
        cleanupLocal();
        return false;
    }

    status = AMediaCodec_start(newCodec);
    if (status != AMEDIA_OK)
    {
        LOGE("Failed to start decoder: %d", status);
        cleanupLocal();
        return false;
    }

    // Only tear down any active decoder after the replacement is configured and started.
    Shutdown();

    maxWidth_ = newMaxWidth;
    maxHeight_ = newMaxHeight;
    paired_ = paired;
    activeCodec_ = videoCodec;
    imageReader_ = newImageReader;
    outputWindow_ = newOutputWindow;
    codec_ = newCodec;

    outputThreadRunning_.store(true);
    outputThread_ = std::thread(&VideoDecoder::OutputThreadMain, this);

    LOGI("%s decoder initialized with AImageReader surface: %ux%u mime=%s maxInput=%llu",
         CodecDisplayName(activeCodec_), width, height, mimeType,
         (unsigned long long)maxInputSize);
    return true;
}

void VideoDecoder::Shutdown()
{
    outputThreadRunning_.store(false);
    if (outputThread_.joinable())
    {
        outputThread_.join();
    }

    if (readyImage_) AImage_delete(readyImage_);
    readyImage_ = nullptr;
    DiscardStaged();
    if (currentImage_ != nullptr)
    {
        AImage_delete(currentImage_);
        currentImage_ = nullptr;
    }

    if (codec_ != nullptr)
    {
        AMediaCodec_stop(codec_);
        AMediaCodec_delete(codec_);
        codec_ = nullptr;
    }

    // outputWindow_ is owned by imageReader_, do not release separately
    outputWindow_ = nullptr;

    if (imageReader_ != nullptr)
    {
        AImageReader_delete(imageReader_);
        imageReader_ = nullptr;
    }
    maxWidth_ = 0;
    maxHeight_ = 0;
    {
        std::lock_guard<std::mutex> lock(metadataMutex_);
        pendingFrames_.clear();
    }
    outputFramesReleasedSinceAcquire_.store(0);
}

bool VideoDecoder::SubmitNalUnit(const uint8_t* data, size_t size, int64_t presentationTimeUs,
                                 int64_t receiveTimeNs, bool alphaBlend, int64_t inputWaitUs)
{
    if (codec_ == nullptr)
    {
        return false;
    }

    // Dual USB can wait briefly for the codec to return an input slot.
    ssize_t bufferIndex = AMediaCodec_dequeueInputBuffer(codec_, inputWaitUs);
    if (bufferIndex < 0)
    {
        return false;  // No buffer available, try again next frame
    }

    size_t bufferSize = 0;
    uint8_t* buffer = AMediaCodec_getInputBuffer(codec_, bufferIndex, &bufferSize);
    if (buffer == nullptr || bufferSize < size)
    {
        LOGE("Input buffer too small: %zu < %zu", bufferSize, size);
        AMediaCodec_queueInputBuffer(codec_, bufferIndex, 0, 0, presentationTimeUs, 0);
        return false;
    }

    memcpy(buffer, data, size);
    int64_t submitTimeNs = SteadyClockNowNs();
    media_status_t status = AMediaCodec_queueInputBuffer(
        codec_, bufferIndex, 0, size, presentationTimeUs, 0);
    if (status != AMEDIA_OK)
    {
        LOGE("Failed to queue decoder input: %d", status);
        return false;
    }
    RememberSubmittedFrame(presentationTimeUs, receiveTimeNs, submitTimeNs, alphaBlend);
    return true;
}

uint32_t VideoDecoder::FlushOutputToSurface(int64_t timeoutUs)
{
    // Dequeue all available output buffers and render them to the AImageReader surface.
    // With surface output, we must release buffers with render=true for AImageReader to receive them.
    AMediaCodecBufferInfo info;
    uint32_t releasedCount = 0;
    for (;;)
    {
        ssize_t bufferIndex = AMediaCodec_dequeueOutputBuffer(codec_, &info, timeoutUs);
        timeoutUs = 0;

        if (bufferIndex == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED)
        {
            AMediaFormat* fmt = AMediaCodec_getOutputFormat(codec_);
            if (fmt)
            {
                const char* fmtStr = AMediaFormat_toString(fmt);
                LOGI("Output format changed: %s", fmtStr ? fmtStr : "(null)");
                AMediaFormat_delete(fmt);
            }
            continue;
        }

        if (bufferIndex == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED)
        {
            continue;
        }

        if (bufferIndex < 0)
        {
            break;  // No more output buffers available
        }

        // Release to surface (render = true) so AImageReader receives the frame
        if (paired_) LatchOutput();
        AMediaCodec_releaseOutputBuffer(codec_, bufferIndex, true);
        releasedCount++;
        outputFramesReleasedSinceAcquire_.fetch_add(1);
    }

    return releasedCount;
}

void VideoDecoder::OutputThreadMain()
{
    LOGI("Decoder output thread started");
    while (outputThreadRunning_.load())
    {
        if (codec_ == nullptr)
        {
            break;
        }
        FlushOutputToSurface(1000);
        if (paired_) LatchOutput();
    }
    LOGI("Decoder output thread ended");
}

// Android may replace the last unconsumed output before the next display
// tick. Hold one image if its mate is late. No additional frames are queued.
void VideoDecoder::LatchOutput()
{
    std::lock_guard<std::mutex> lock(imageMutex_);
    if (readyImage_) return;
    AImage* image = nullptr;
    if (AImageReader_acquireNextImage(imageReader_, &image) == AMEDIA_OK) readyImage_ = image;
}

AImage* VideoDecoder::TakeOutput(bool latest)
{
    if (!paired_)
    {
        AImage* output = nullptr;
        auto result = latest ? AImageReader_acquireLatestImage(imageReader_, &output)
                             : AImageReader_acquireNextImage(imageReader_, &output);
        return result == AMEDIA_OK ? output : nullptr;
    }
    std::lock_guard<std::mutex> lock(imageMutex_);
    AImage* image = readyImage_;
    readyImage_ = nullptr;
    if (image && !latest) return image;
    AImage* next = nullptr;
    auto result = latest && !image
        ? AImageReader_acquireLatestImage(imageReader_, &next)
        : AImageReader_acquireNextImage(imageReader_, &next);
    if (result != AMEDIA_OK || !next) return image;
    if (image) AImage_delete(image);
    return next;
}

bool VideoDecoder::AcquireFrame(DecodedFrame* outFrame, void (*beforeReleasePrevious)())
{
    if (!StageFrame(outFrame)) return false;
    if (currentImage_ && beforeReleasePrevious) beforeReleasePrevious();
    PromoteStaged();
    return true;
}

void VideoDecoder::PromoteStaged()
{
    if (!stagedImage_) return;
    ReleaseFrame();
    currentImage_ = stagedImage_;
    stagedImage_ = nullptr;
}

void VideoDecoder::DiscardStaged()
{
    if (stagedImage_) AImage_delete(stagedImage_);
    stagedImage_ = nullptr;
}

bool VideoDecoder::StageFrame(DecodedFrame* outFrame, bool latest)
{
    if (stagedImage_ && outFrame)
    {
        *outFrame = stagedFrame_;
        return true;
    }
    if (codec_ == nullptr || imageReader_ == nullptr || outFrame == nullptr)
    {
        return false;
    }

    // Ordered reads keep a waiting eye from losing its matching partner.
    AImage* nextImage = TakeOutput(latest);
    if (!nextImage) return false;

    // Get AHardwareBuffer for zero-copy GPU rendering
    AHardwareBuffer* hwBuffer = nullptr;
    media_status_t status = AImage_getHardwareBuffer(nextImage, &hwBuffer);
    if (status != AMEDIA_OK || hwBuffer == nullptr)
    {
        LOGE("Failed to get AHardwareBuffer from AImage: %d", status);
        AImage_delete(nextImage);
        return false;
    }

    *outFrame = {};
    stagedImage_ = nextImage;
    const uint32_t outputFramesReleased = outputFramesReleasedSinceAcquire_.exchange(0);

    // Get timestamp
    int64_t timestampNs = 0;
    AImage_getTimestamp(stagedImage_, &timestampNs);

    int32_t imageWidth = 0;
    int32_t imageHeight = 0;
    if (AImage_getWidth(stagedImage_, &imageWidth) != AMEDIA_OK || imageWidth <= 0)
    {
        imageWidth = static_cast<int32_t>(maxWidth_);
    }
    if (AImage_getHeight(stagedImage_, &imageHeight) != AMEDIA_OK || imageHeight <= 0)
    {
        imageHeight = static_cast<int32_t>(maxHeight_);
    }

    AImageCropRect cropRect = {};
    if (AImage_getCropRect(stagedImage_, &cropRect) != AMEDIA_OK ||
        cropRect.right <= cropRect.left || cropRect.bottom <= cropRect.top)
    {
        cropRect.left = 0;
        cropRect.top = 0;
        cropRect.right = imageWidth;
        cropRect.bottom = imageHeight;
    }

    // Log first few frames for diagnostics
    static uint32_t frameCount = 0;
    frameCount++;
    AHardwareBuffer_Desc desc;
    AHardwareBuffer_describe(hwBuffer, &desc);
    if (frameCount <= 5 || frameCount % 300 == 0)
    {
        LOGI("AHardwareBuffer frame #%u: %ux%u format=0x%x stride=%u layers=%u "
             "usage=0x%llx crop=[%d,%d - %d,%d] ts=%lld",
             frameCount, desc.width, desc.height, desc.format, desc.stride,
             desc.layers, (unsigned long long)desc.usage,
             cropRect.left, cropRect.top, cropRect.right, cropRect.bottom,
             (long long)(timestampNs / 1000));
    }

    outFrame->hardwareBuffer = hwBuffer;
    outFrame->presentationTimeUs = timestampNs / 1000;  // ns → us
    outFrame->bufferWidth = desc.width;
    outFrame->bufferHeight = desc.height;
    outFrame->bufferStride = desc.stride;
    outFrame->cropLeft = cropRect.left;
    outFrame->cropTop = cropRect.top;
    outFrame->cropRight = cropRect.right;
    outFrame->cropBottom = cropRect.bottom;
    outFrame->localAcquireTimeNs = SteadyClockNowNs();
    outFrame->skippedFramesBeforeAcquire = outputFramesReleased > 0 ? (outputFramesReleased - 1) : 0;
    skippedFramesBeforeAcquire_.fetch_add(outFrame->skippedFramesBeforeAcquire);

    PendingFrameMetadata metadata = {};
    if (ConsumeSubmittedFrameMetadata(outFrame->presentationTimeUs, &metadata))
    {
        outFrame->localReceiveTimeNs = metadata.receiveTimeNs;
        outFrame->localSubmitTimeNs = metadata.submitTimeNs;
        outFrame->alphaBlend = metadata.alphaBlend;
    }

    stagedFrame_ = *outFrame;
    return true;
}

void VideoDecoder::ReleaseFrame()
{
    if (currentImage_ != nullptr)
    {
        AImage_delete(currentImage_);
        currentImage_ = nullptr;
    }
}

void VideoDecoder::RememberSubmittedFrame(int64_t presentationTimeUs, int64_t receiveTimeNs,
                                          int64_t submitTimeNs, bool alphaBlend)
{
    std::lock_guard<std::mutex> lock(metadataMutex_);

    for (PendingFrameMetadata& metadata : pendingFrames_)
    {
        if (metadata.presentationTimeUs == presentationTimeUs)
        {
            metadata.receiveTimeNs = metadata.receiveTimeNs == 0
                ? receiveTimeNs
                : std::min(metadata.receiveTimeNs, receiveTimeNs);
            metadata.submitTimeNs = std::max(metadata.submitTimeNs, submitTimeNs);
            metadata.alphaBlend = metadata.alphaBlend || alphaBlend;
            return;
        }
    }

    pendingFrames_.push_back({presentationTimeUs, receiveTimeNs, submitTimeNs, alphaBlend});
    while (pendingFrames_.size() > 64)
    {
        pendingFrames_.pop_front();
    }
}

bool VideoDecoder::ConsumeSubmittedFrameMetadata(int64_t presentationTimeUs,
                                                 PendingFrameMetadata* outMetadata)
{
    std::lock_guard<std::mutex> lock(metadataMutex_);
    while (!pendingFrames_.empty())
    {
        PendingFrameMetadata metadata = pendingFrames_.front();
        pendingFrames_.pop_front();

        if (metadata.presentationTimeUs == presentationTimeUs)
        {
            if (outMetadata != nullptr)
            {
                *outMetadata = metadata;
            }
            return true;
        }
    }

    return false;
}

} // namespace oxr

// SPDX-License-Identifier: MPL-2.0
// Included in VideoEncoder.mm to share its NAL writer, frame leases and metrics.
struct DualEyeEncoder
{
    struct Surface
    {
        CVPixelBufferRef pixels = nullptr;
        CVMetalTextureRef texture = nullptr;
        ~Surface()
        {
            if (texture) CFRelease(texture);
            if (pixels) CVPixelBufferRelease(pixels);
        }
    };

    Surface slots[VideoEncoder::DualSlots][2];
    VTCompressionSessionRef sessions[2] = {};
    std::atomic<bool> needSync{true};
    // Only the encoder sees this clock. Map loads must not give the next
    // few frames seconds of unused bitrate. Preserve normal flight timing.
    int64_t framePeriodNs = 0;
    int64_t previousSourceNs = 0;
    int64_t encoderTimeNs = 0;

    ~DualEyeEncoder() { Close(); }

    void Complete()
    {
        for (auto session : sessions)
            if (session) VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
    }

    void Close()
    {
        Complete();
        for (auto& session : sessions)
        {
            if (!session) continue;
            VTCompressionSessionInvalidate(session);
            CFRelease(session);
            session = nullptr;
        }
    }

    bool Prepare(CVMetalTextureCacheRef cache, uint32_t width, uint32_t height,
                 uint32_t fps, uint32_t totalMbps)
    {
        if (!fps) return false;
        framePeriodNs = 1000000000LL / fps;
        NSDictionary* attributes = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (id)kCVPixelBufferMetalCompatibilityKey : @YES
        };
        for (auto& slot : slots)
        {
            for (auto& surface : slot)
            {
                if (CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_32BGRA,
                        (CFDictionaryRef)attributes, &surface.pixels) != kCVReturnSuccess ||
                    CVMetalTextureCacheCreateTextureFromImage(nullptr, cache, surface.pixels,
                        nullptr, MTLPixelFormatBGRA8Unorm, width, height, 0,
                        &surface.texture) != kCVReturnSuccess)
                    return false;
            }
        }
        NSDictionary* hardware = @{
            (id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES
        };
        for (auto& session : sessions)
        {
            if (VTCompressionSessionCreate(nullptr, width, height, kCMVideoCodecType_HEVC,
                    (CFDictionaryRef)hardware, (CFDictionaryRef)attributes, nullptr,
                    nullptr, nullptr, &session) != noErr)
                return false;
            const int64_t rate = totalMbps * 500000LL;
            NSDictionary* settings = @{
                (id)kVTCompressionPropertyKey_RealTime : @YES,
                (id)kVTCompressionPropertyKey_AllowFrameReordering : @NO,
                (id)kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality : @YES,
                (id)kVTCompressionPropertyKey_AverageBitRate : @(rate),
                (id)kVTCompressionPropertyKey_ExpectedFrameRate : @(fps),
                (id)kVTCompressionPropertyKey_ProfileLevel : (id)kVTProfileLevel_HEVC_Main_AutoLevel,
                (id)kVTCompressionPropertyKey_MaxKeyFrameInterval : @(fps * 2),
                (id)kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration : @2.0
            };
            if (VTSessionSetProperties(session, (CFDictionaryRef)settings) != noErr ||
                !oxrsys::encoder_color::ApplySessionColorProperties(session).ok())
                return false;
            VTSessionSetProperty(session, kVTCompressionPropertyKey_DataRateLimits,
                                 (CFTypeRef)@[@(rate * 1.5 / 8), @1.0]);
            VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxFrameDelayCount, (CFTypeRef)@0);
            if (VTCompressionSessionPrepareToEncodeFrames(session) != noErr) return false;
        }
        return true;
    }

    bool Copy(id<MTLCommandBuffer> command, id<MTLTexture> source, size_t index)
    {
        auto blit = [command blitCommandEncoder];
        if (!blit) return false;
        const NSUInteger width = source.width / 2;
        for (unsigned eye = 0; eye < 2; ++eye)
        {
            [blit copyFromTexture:source sourceSlice:0 sourceLevel:0
                sourceOrigin:MTLOriginMake(eye * width, 0, 0)
                sourceSize:MTLSizeMake(width, source.height, 1)
                toTexture:CVMetalTextureGetTexture(slots[index][eye].texture)
                destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [blit endEncoding];
        return true;
    }

    // The third completion belongs to the submitting thread. A synchronous callback
    // cannot free the frame while the second session or submit metrics still need it.
    struct Pair
    {
        EncodeFrameContext* context;
        std::atomic<bool>* needSync;
        CMSampleBufferRef samples[2] = {};
        std::atomic<int> remaining{3};

        Pair(EncodeFrameContext* frame, std::atomic<bool>* sync) : context(frame), needSync(sync) {}

        void Finish()
        {
            if (remaining.fetch_sub(1) != 1) return;
            bool valid = samples[0] && samples[1];
            if (valid)
            {
                context->metrics.keyframe = IsKeyframeSample(samples[0]) && IsKeyframeSample(samples[1]);
                try
                {
                    // One Annex B access unit per eye. Giving MediaCodec separate
                    // VPS, SPS, PPS and slice buffers can exhaust its input queue.
                    std::vector<uint8_t> units[2];
                    int64_t timestamps[2] = {};
                    constexpr size_t maxPayload = oxr::protocol::TCP_MAX_RECORD_PAYLOAD -
                                                  sizeof(oxr::protocol::TcpVideoNalHeader);
                    for (unsigned eye = 0; eye < 2; ++eye)
                    {
                        bool hasSlice = false;
                        EmitSampleNalUnits(samples[eye], IsKeyframeSample(samples[eye]), context->codec,
                            [&](const uint8_t* data, size_t size, bool, int64_t timestamp) {
                                if (size > 5 && ((data[4] >> 1) & 63) < 32) hasSlice = true;
                                timestamps[eye] = timestamp;
                                units[eye].insert(units[eye].end(), data, data + size);
                            });
                        valid &= hasSlice && units[eye].size() <= maxPayload;
                    }
                    if (valid && timestamps[0] == timestamps[1])
                    {
                        context->nalCallback(units[0].data(), units[0].size(),
                                             IsKeyframeSample(samples[0]), context->metrics.timestampNs);
                        context->rightCallback(units[1].data(), units[1].size(),
                                               IsKeyframeSample(samples[1]), context->metrics.timestampNs);
                    }
                    else valid = false;
                }
                catch (...) { valid = false; }
            }
            for (auto sample : samples) if (sample) CFRelease(sample);
            if (!valid) needSync->store(true);
            FinalizeEncodeFrame(context, !valid);
        }
    };

    // Serialized by videoToolboxSessionMutex_. Both sessions advance together.
    void Submit(EncodeFrameContext* frame, bool force)
    {
        const int64_t sourceNs = frame->metrics.timestampNs;
        const int64_t gap = sourceNs - previousSourceNs;
        previousSourceNs = sourceNs;
        encoderTimeNs += gap > 0 && gap <= 100000000LL ? gap : framePeriodNs;
        const CMTime timestamp = CMTimeMake(encoderTimeNs, 1000000000);
        auto pair = std::make_shared<Pair>(frame, &needSync);
        const bool sync = needSync.exchange(false) || force;
        CFDictionaryRef options = sync ?
            (CFDictionaryRef)@{(id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nullptr;
        const auto start = Clock::now();
        for (int eye = 0; eye < 2; ++eye)
        {
            const auto result = VTCompressionSessionEncodeFrameWithOutputHandler(sessions[eye],
                slots[frame->slotIndex][eye].pixels, timestamp, kCMTimeInvalid, options, nullptr,
                ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
                    if (status == noErr && sample && !(flags & kVTEncodeInfo_FrameDropped))
                    {
                        CFRetain(sample);
                        pair->samples[eye] = sample;
                    }
                    pair->Finish();
                });
            if (result != noErr) pair->Finish();
        }
        frame->encodeSubmitFinished = Clock::now();
        frame->metrics.encodeSubmitMs = ToMilliseconds(frame->encodeSubmitFinished - start);
        pair->Finish();
    }
};

bool VideoEncoder::EnableDualEye()
{
    if (!initialized_ || useHelper_ || !inProcessSessionHardware_ || tenBit_ || packedAlpha_ ||
        codec_ != oxr::protocol::VideoCodec::H265 || width_ % 4 || height_ % 2 || inFlightFrameCount_)
        return false;
    @autoreleasepool
    {
        auto dual = std::make_unique<DualEyeEncoder>();
        if (!dual->Prepare((CVMetalTextureCacheRef)videoToolbox_.textureCache,
                           width_ / 2, height_, fps_, bitrateMbps_))
            return false;
        dualEye_ = std::move(dual);
    }
    spdlog::info("VideoEncoder: dual hardware HEVC {}x{} per eye, total {} Mbps", width_/2, height_, bitrateMbps_);
    return true;
}

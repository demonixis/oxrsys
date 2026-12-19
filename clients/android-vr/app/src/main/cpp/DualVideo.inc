// SPDX-License-Identifier: MPL-2.0
// Included by XrApp.cpp. The network and render threads share videoDecoderMutex_.
void XrApp::FallbackToPacked(const char* reason)
{
    if (!dualRecovery_.Fail()) return;
    LOGE("Dual HEVC stalled: %s. Reconnecting in packed mode.", reason);
    needsReconnect_.store(true);
}

bool XrApp::BindVideoBuffer(GLuint texture, AHardwareBuffer* buffer)
{
    if (!buffer) return false;
    auto native = eglGetNativeClientBufferANDROID_(buffer);
    if (!native) return false;
    EGLint attributes[] = { EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE };
    auto image = eglCreateImageKHR_(eglDisplay_, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID,
                                    native, attributes);
    if (image == EGL_NO_IMAGE_KHR) return false;
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, texture);
    glEGLImageTargetTexture2DOES_(GL_TEXTURE_EXTERNAL_OES, image);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, 0);
    eglDestroyImageKHR_(eglDisplay_, image);
    return glGetError() == GL_NO_ERROR;
}

bool XrApp::AcquireVideo(VideoDecoder::DecodedFrame& frame)
{
    std::lock_guard<std::mutex> lock(videoDecoderMutex_);
    if (!videoDecoder_ || !videoDecoder_->IsInitialized()) return false;
    if (!rightDecoder_)
    {
        if (!videoDecoder_->AcquireFrame(&frame, [] { glFinish(); })) return false;
        if (!BindVideoBuffer(videoTexture_, frame.hardwareBuffer)) return false;
        if (transportMode_ == TransportMode::UsbAdbTcp &&
            dualRecovery_.OnPackedFrame(frame.localAcquireTimeNs / 1000000))
        {
            LOGI("Packed playback stable for 30 s, retrying dual HEVC once");
            needsReconnect_.store(true);
        }
        return true;
    }
    if (!dualActive_ || !dualRecovery_.CanOffer()) return false;
    if (dualWatchdog_.Stalled(SteadyClockNowNs() / 1000000))
    {
        FallbackToPacked("no matching output for 1.5 s");
        return false;
    }
    VideoDecoder::DecodedFrame right;
    for (int attempt = 0; attempt < 3; ++attempt)
    {
        // USB sends left first. If left holds N and N+1 while right only
        // holds N, taking the latest of each would throw away a complete
        // pair. Read left in order and advance it to the available right.
        const bool freshRead = attempt == 0 && !videoDecoder_->HasStaged() && !rightDecoder_->HasStaged();
        const bool leftReady = videoDecoder_->StageFrame(&frame, false);
        const bool catchUp = freshRead && leftReady &&
            ShouldCatchUp(frame.localReceiveTimeNs, frame.localAcquireTimeNs);
        const bool rightReady = rightDecoder_->StageFrame(&right, catchUp);
        if (!leftReady || !rightReady) return false;
        const auto decision = SelectEyePair(frame.presentationTimeUs, right.presentationTimeUs, lastPairPts_);
        if (decision != EyePair::Present)
        {
            (decision == EyePair::DiscardLeft ? videoDecoder_ : rightDecoder_)->DiscardStaged();
            ++unpairedImages_;
            continue;
        }
        // Both images use one crop and one pose. Import both into spare textures
        // before replacing either displayed image. Never display a partial pair.
        if (frame.bufferWidth != right.bufferWidth || frame.bufferHeight != right.bufferHeight ||
            frame.cropLeft != right.cropLeft || frame.cropRight != right.cropRight ||
            frame.cropTop != right.cropTop || frame.cropBottom != right.cropBottom ||
            !BindVideoBuffer(nextLeftTexture_, frame.hardwareBuffer) ||
            !BindVideoBuffer(nextRightTexture_, right.hardwareBuffer))
        {
            FallbackToPacked("incompatible output surfaces");
            return false;
        }
        glFinish();
        std::swap(videoTexture_, nextLeftTexture_);
        std::swap(rightTexture_, nextRightTexture_);
        videoDecoder_->PromoteStaged();
        rightDecoder_->PromoteStaged();
        lastPairPts_ = frame.presentationTimeUs;
        dualWatchdog_.Presented(SteadyClockNowNs() / 1000000);
        frame.localAcquireTimeNs = std::max(frame.localAcquireTimeNs, right.localAcquireTimeNs);
        frame.skippedFramesBeforeAcquire = std::max(frame.skippedFramesBeforeAcquire,
                                                    right.skippedFramesBeforeAcquire);
        if (++pairedFrames_ <= 3 || pairedFrames_ % 72 == 0)
            LOGI("Dual paired=%u pts=%lld right=%lld unmatched=%u surface=%ux%u",
                 pairedFrames_, (long long)lastPairPts_, (long long)right.presentationTimeUs,
                 unpairedImages_, frame.bufferWidth, frame.bufferHeight);
        return true;
    }
    return false;
}

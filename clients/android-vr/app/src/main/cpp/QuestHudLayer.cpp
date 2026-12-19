// SPDX-License-Identifier: MPL-2.0

#include "QuestHudLayer.h"

#ifdef XR_USE_PLATFORM_ANDROID
#include <jni.h>
#endif
#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <openxr/openxr_platform.h>
#include <xr_linear.h>

namespace oxr
{
namespace
{
constexpr int kWidth = QuestHudStream::Width;
constexpr int kHeight = QuestHudStream::Height;

bool UploadPixels(GLuint texture, const uint8_t* pixels)
{
    GLint previous, buffer, alignment, rowLength, skipRows, skipPixels;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &previous);
    glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &buffer);
    glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
    glGetIntegerv(GL_UNPACK_ROW_LENGTH, &rowLength);
    glGetIntegerv(GL_UNPACK_SKIP_ROWS, &skipRows);
    glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skipPixels);
    if (glGetError() != GL_NO_ERROR) return false;

    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, 0);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS, 0);
    glBindTexture(GL_TEXTURE_2D, texture);
    const bool bound = glGetError() == GL_NO_ERROR;
    if (bound)
    {
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, kWidth, kHeight, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    }
    glBindTexture(GL_TEXTURE_2D, previous);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS, skipPixels);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, skipRows);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, rowLength);
    glPixelStorei(GL_UNPACK_ALIGNMENT, alignment);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, buffer);
    return glGetError() == GL_NO_ERROR && bound;
}
} // namespace

void QuestHudLayer::Reset()
{
    stream_.Disable();
    frame_.sequence = 0;
    submitted_ = {};
    needsAck_ = false;
    acquired_.reset();
    textures_.clear();
    if (quad_.subImage.swapchain)
    {
        xrDestroySwapchain(quad_.subImage.swapchain);
        quad_.subImage.swapchain = XR_NULL_HANDLE;
    }
    unsupported_ = false;
}

bool QuestHudLayer::Unsupported()
{
    Reset();
    unsupported_ = true;
    return false;
}

bool QuestHudLayer::Create(XrSession session)
{
    XrSwapchainCreateInfo info{XR_TYPE_SWAPCHAIN_CREATE_INFO};
    info.usageFlags = XR_SWAPCHAIN_USAGE_SAMPLED_BIT | XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;
    info.format = GL_SRGB8_ALPHA8;
    info.width = kWidth;
    info.height = kHeight;
    info.sampleCount = info.faceCount = info.arraySize = info.mipCount = 1;
    XrSwapchain swapchain = XR_NULL_HANDLE;
    if (xrCreateSwapchain(session, &info, &swapchain) != XR_SUCCESS) return Unsupported();
    quad_.subImage.swapchain = swapchain;
    uint32_t count = 0;
    if (xrEnumerateSwapchainImages(swapchain, 0, &count, nullptr) != XR_SUCCESS || !count)
        return Unsupported();
    std::vector<XrSwapchainImageOpenGLESKHR> images(count, {XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR});
    if (xrEnumerateSwapchainImages(swapchain, count, &count,
            reinterpret_cast<XrSwapchainImageBaseHeader*>(images.data())) != XR_SUCCESS ||
        count != images.size()) return Unsupported();
    for (const auto& image : images)
    {
        if (!image.image) return Unsupported();
        textures_.push_back(image.image);
    }
    quad_.subImage.imageRect.extent = {kWidth, kHeight};
    quad_.layerFlags = XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT;
    quad_.eyeVisibility = XR_EYE_VISIBILITY_RIGHT;
    quad_.size = {2.0f, 1.2f};
    return true;
}

bool QuestHudLayer::Upload()
{
    const auto swapchain = quad_.subImage.swapchain;
    if (!acquired_)
    {
        XrSwapchainImageAcquireInfo acquire{XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO};
        uint32_t index;
        if (xrAcquireSwapchainImage(swapchain, &acquire, &index) != XR_SUCCESS ||
            index >= textures_.size()) return Unsupported();
        acquired_ = index;
    }

    // On timeout keep this acquisition for the newest frame on the next tick.
    XrSwapchainImageWaitInfo wait{XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO};
    wait.timeout = 0;
    const XrResult result = xrWaitSwapchainImage(swapchain, &wait);
    if (result == XR_TIMEOUT_EXPIRED) return false;
    if (result != XR_SUCCESS) return Unsupported();
    const bool uploaded = UploadPixels(textures_[*acquired_], frame_.pixels.get());
    XrSwapchainImageReleaseInfo release{XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
    if (xrReleaseSwapchainImage(swapchain, &release) != XR_SUCCESS || !uploaded) return Unsupported();
    acquired_.reset();
    return true;
}

bool QuestHudLayer::Submit(XrSession session, XrSpace viewSpace, XrTime time,
                           const XrCompositionLayerBaseHeader* (&layers)[3], uint32_t& count)
{
    if (unsupported_ || !viewSpace || !count || count >= std::size(layers) ||
        layers[count - 1]->type != XR_TYPE_COMPOSITION_LAYER_PROJECTION) return false;
    if (!quad_.subImage.swapchain)
    {
        if (!stream_.Enable()) return Unsupported();
        if (!stream_.NeedsLayer() || !Create(session)) return false;
        stream_.LayerReady();
    }
    stream_.TakeLatest(frame_);
    // A zero-timeout wait leaves the previous release available to the compositor.
    if (stream_.Current(frame_) && (frame_.Clear() || Upload()))
    {
        submitted_ = frame_;
        frame_.sequence = 0;
        needsAck_ = true;
    }
    if (!stream_.Current(submitted_)) return false;
    if (submitted_.Clear()) return needsAck_;

    // Locate directly in VIEW to keep the current IPD and eye cant independent of reprojection.
    XrViewLocateInfo locate{XR_TYPE_VIEW_LOCATE_INFO};
    locate.viewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
    locate.displayTime = time;
    locate.space = viewSpace;
    XrView eyes[2] = {{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
    XrViewState viewState{XR_TYPE_VIEW_STATE};
    uint32_t eyeCount = 0;
    constexpr auto valid = XR_VIEW_STATE_POSITION_VALID_BIT | XR_VIEW_STATE_ORIENTATION_VALID_BIT;
    if (xrLocateViews(session, &locate, &viewState, 2, &eyeCount, eyes) != XR_SUCCESS ||
        eyeCount != 2 || (viewState.viewStateFlags & valid) != valid) return false;

    constexpr float pitch = -10.0f * MATH_PI / 180.0f;
    static const XrPosef offset = {
        {sinf(pitch / 2), 0, 0, cosf(pitch / 2)}, {0, sinf(pitch), -cosf(pitch)}};
    quad_.space = viewSpace;
    XrPosef_Multiply(&quad_.pose, &eyes[1].pose, &offset);
    if (!stream_.Current(submitted_)) return false;
    layers[count++] = reinterpret_cast<const XrCompositionLayerBaseHeader*>(&quad_);
    return true;
}

void QuestHudLayer::OnEndFrame(XrResult result)
{
    if (result == XR_ERROR_LAYER_INVALID || result == XR_ERROR_LAYER_LIMIT_EXCEEDED ||
        result == XR_ERROR_SWAPCHAIN_RECT_INVALID || result == XR_ERROR_POSE_INVALID)
    {
        Unsupported();
        return;
    }
    if (result == XR_SUCCESS && needsAck_)
    {
        if (stream_.Acknowledge(submitted_)) needsAck_ = false;
        else Reset();
    }
}
} // namespace oxr

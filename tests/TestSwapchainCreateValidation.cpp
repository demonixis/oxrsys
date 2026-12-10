// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "Instance.h"
#include "Session.h"
#include "SwapchainCreateValidation.h"

#include <cmath>
#include <limits>
#include <string>
#include <vector>

using Catch::Matchers::WithinAbs;

TEST_CASE("Swapchain validation matches the formats enumerated per graphics API",
          "[graphics][swapchain]")
{
    constexpr int64_t metalFormats[] = {81, 80, 71, 70, 252, 260};
    constexpr int64_t vulkanFormats[] = {50, 44, 43, 37, 126, 130};
    for (const int64_t format : metalFormats)
    {
        CHECK(oxrsys::swapchain::IsSupportedFormat(GraphicsApi::Metal, format));
        CHECK_FALSE(oxrsys::swapchain::IsSupportedFormat(GraphicsApi::Vulkan, format));
    }
    for (const int64_t format : vulkanFormats)
    {
        CHECK(oxrsys::swapchain::IsSupportedFormat(GraphicsApi::Vulkan, format));
        CHECK_FALSE(oxrsys::swapchain::IsSupportedFormat(GraphicsApi::Metal, format));
    }
    CHECK_FALSE(oxrsys::swapchain::IsSupportedFormat(GraphicsApi::Vulkan, 9999));
}

TEST_CASE("Swapchain usage and creation flags are validated per graphics API",
          "[graphics][swapchain]")
{
    XrSwapchainCreateInfo createInfo{XR_TYPE_SWAPCHAIN_CREATE_INFO};
    createInfo.format = 80;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);

    createInfo.usageFlags |= XR_SWAPCHAIN_USAGE_UNORDERED_ACCESS_BIT |
                             XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);
    createInfo.format = 81; // MTLPixelFormatBGRA8Unorm_sRGB
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);
    createInfo.usageFlags |= XR_SWAPCHAIN_USAGE_INPUT_ATTACHMENT_BIT_KHR;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);

    createInfo.format = 80;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_SAMPLED_BIT |
                            XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);
    // OpenComposite copies each submitted OpenVR texture into a Vulkan swapchain image.
    createInfo.format = 37;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) == XR_SUCCESS);
    createInfo.usageFlags |= XR_SWAPCHAIN_USAGE_UNORDERED_ACCESS_BIT |
                             XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) == XR_SUCCESS);
    createInfo.format = 50; // VK_FORMAT_B8G8R8A8_SRGB
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) == XR_SUCCESS);
    createInfo.usageFlags |= XR_SWAPCHAIN_USAGE_INPUT_ATTACHMENT_BIT_KHR;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.format = 80;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT;
    createInfo.createFlags = XR_SWAPCHAIN_CREATE_PROTECTED_CONTENT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.createFlags = 0;
    // Godot's Metal driver renders through an sRGB/UNORM view of the swapchain texture.
    createInfo.format = 71;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_SAMPLED_BIT |
                            XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);
    createInfo.format = 252;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_UNORDERED_ACCESS_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.format = 260;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    // Godot creates UNORM images and renders through an sRGB view of them.
    createInfo.format = 37;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_SAMPLED_BIT |
                            XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) == XR_SUCCESS);
    createInfo.format = 126;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_TRANSFER_SRC_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) == XR_SUCCESS);
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_UNORDERED_ACCESS_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.format = 130;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
}

TEST_CASE("Swapchain attachment usage must match the selected format",
          "[graphics][swapchain]")
{
    XrSwapchainCreateInfo createInfo{XR_TYPE_SWAPCHAIN_CREATE_INFO};

    createInfo.format = 80;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);

    createInfo.format = 252;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT |
                            XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Metal, createInfo) == XR_SUCCESS);

    createInfo.format = 37;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
    createInfo.format = 126;
    createInfo.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT;
    CHECK(oxrsys::swapchain::ValidateCreateInfo(GraphicsApi::Vulkan, createInfo) ==
          XR_ERROR_FEATURE_UNSUPPORTED);
}

TEST_CASE("Swapchain mip count validation honors texture dimensions",
          "[graphics][swapchain]")
{
    CHECK(oxrsys::swapchain::MaxMipCount(0, 16) == 0);
    CHECK(oxrsys::swapchain::MaxMipCount(16, 0) == 0);
    CHECK(oxrsys::swapchain::MaxMipCount(1, 1) == 1);
    CHECK(oxrsys::swapchain::MaxMipCount(16, 16) == 5);
    CHECK(oxrsys::swapchain::MaxMipCount(1920, 1200) == 11);

    CHECK_FALSE(oxrsys::swapchain::IsValidMipCount(0, 16, 1));
    CHECK_FALSE(oxrsys::swapchain::IsValidMipCount(16, 16, 0));
    CHECK(oxrsys::swapchain::IsValidMipCount(16, 16, 1));
    CHECK(oxrsys::swapchain::IsValidMipCount(16, 16, 5));
    CHECK_FALSE(oxrsys::swapchain::IsValidMipCount(16, 16, 6));
    CHECK(oxrsys::swapchain::IsValidMipCount(1920, 1200, 11));
    CHECK_FALSE(oxrsys::swapchain::IsValidMipCount(1920, 1200, 12));
}

TEST_CASE("Instance limits support side-by-side stereo swapchains and OpenXR 1.0 LOCAL_FLOOR",
          "[instance][spaces]")
{
    CHECK(Instance::MaxSwapchainImageWidth >= 8192);
    CHECK(Instance::MaxSwapchainImageHeight >= 8192);

    const std::vector<std::string> noExtensions;
    const std::vector<std::string> localFloorExtension = {XR_EXT_LOCAL_FLOOR_EXTENSION_NAME};
    const std::vector<std::string> otherExtension = {"XR_KHR_metal_enable"};

    CHECK_FALSE(Instance::SupportsLocalFloor(XR_MAKE_VERSION(1, 0, 34), noExtensions));
    CHECK_FALSE(Instance::SupportsLocalFloor(XR_MAKE_VERSION(1, 0, 57), otherExtension));
    CHECK(Instance::SupportsLocalFloor(XR_MAKE_VERSION(1, 0, 34), localFloorExtension));
    CHECK(Instance::SupportsLocalFloor(XR_MAKE_VERSION(1, 1, 0), noExtensions));
}

TEST_CASE("Session derives world render head pose from submitted projection views",
          "[session][views][reprojection]")
{
    // Space rotated +90 deg around +Y (local -Z points along world -X, local +X along world -Z)
    // and anchored at (1.0, 1.6, -0.5).
    const float halfPi = 1.57079632679f;
    XrPosef localSpaceWorld = {};
    localSpaceWorld.position = {1.0f, 1.6f, -0.5f};
    localSpaceWorld.orientation = {0.0f, std::sin(halfPi * 0.5f), 0.0f, std::cos(halfPi * 0.5f)};

    // Views submitted in LOCAL space: cyclopean center at (0.2, 0.1, -0.4), yawed +30 deg in LOCAL,
    // with IPD 0.064 m along the eye's local X axis. Give view 1 the negated quaternion (-q) to
    // verify double-cover handling.
    const float localYaw = 0.5235987756f; // +30 deg
    const XrQuaternionf viewRot = {0.0f, std::sin(localYaw * 0.5f), 0.0f, std::cos(localYaw * 0.5f)};
    XrCompositionLayerProjectionView views[2] = {};
    views[0].type = XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW;
    views[0].pose.orientation = viewRot;
    views[0].pose.position = {0.2f - 0.032f, 0.1f, -0.4f};

    views[1].type = XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW;
    views[1].pose.orientation = {-viewRot.x, -viewRot.y, -viewRot.z, -viewRot.w};
    views[1].pose.position = {0.2f + 0.032f, 0.1f, -0.4f};

    XrPosef derived = {};
    REQUIRE(Session::DeriveRenderHeadPose(localSpaceWorld, views, 2, derived));

    // Rotating local midpoint (0.2, 0.1, -0.4) by +90 deg around +Y gives (-0.4, 0.1, -0.2).
    // Adding space origin (1.0, 1.6, -0.5) yields (0.6, 1.7, -0.7).
    CHECK_THAT(derived.position.x, WithinAbs(0.6f, 1e-4f));
    CHECK_THAT(derived.position.y, WithinAbs(1.7f, 1e-4f));
    CHECK_THAT(derived.position.z, WithinAbs(-0.7f, 1e-4f));

    // Total yaw is +90 deg + 30 deg = +120 deg around +Y.
    const float expectedYaw = halfPi + localYaw;
    const XrQuaternionf expectedRot = {
        0.0f, std::sin(expectedYaw * 0.5f), 0.0f, std::cos(expectedYaw * 0.5f)};
    const float dot = std::fabs(
        derived.orientation.x * expectedRot.x + derived.orientation.y * expectedRot.y +
        derived.orientation.z * expectedRot.z + derived.orientation.w * expectedRot.w);
    CHECK_THAT(dot, WithinAbs(1.0f, 1e-4f));

    // Submitting a different frame's views immediately produces that frame's exact pose.
    XrPosef identitySpace = {{0.0f, 0.0f, 0.0f, 1.0f}, {0.0f, 0.0f, 0.0f}};
    XrCompositionLayerProjectionView canted[2] = {};
    canted[0].pose.position = {-0.03f, 1.5f, 0.25f};
    canted[0].pose.orientation = {0.0f, std::sin(-0.05f), 0.0f, std::cos(-0.05f)};
    canted[1].pose.position = {0.03f, 1.5f, 0.25f};
    canted[1].pose.orientation = {0.0f, std::sin(0.05f), 0.0f, std::cos(0.05f)};
    REQUIRE(Session::DeriveRenderHeadPose(identitySpace, canted, 2, derived));
    CHECK_THAT(derived.position.x, WithinAbs(0.0f, 1e-5f));
    CHECK_THAT(derived.position.y, WithinAbs(1.5f, 1e-5f));
    CHECK_THAT(derived.position.z, WithinAbs(0.25f, 1e-5f));
    CHECK_THAT(derived.orientation.y, WithinAbs(0.0f, 1e-5f));
    CHECK_THAT(std::fabs(derived.orientation.w), WithinAbs(1.0f, 1e-5f));

    // Invalid inputs fail closed.
    CHECK_FALSE(Session::DeriveRenderHeadPose(identitySpace, nullptr, 2, derived));
    CHECK_FALSE(Session::DeriveRenderHeadPose(identitySpace, views, 0, derived));
    XrCompositionLayerProjectionView badViews[2] = {canted[0], canted[1]};
    badViews[1].pose.position.x = std::numeric_limits<float>::quiet_NaN();
    CHECK_FALSE(Session::DeriveRenderHeadPose(identitySpace, badViews, 2, derived));
    badViews[1].pose.position.x = 0.0f;
    badViews[0].pose.orientation = {0.0f, 0.0f, 0.0f, 0.0f};
    CHECK_FALSE(Session::DeriveRenderHeadPose(identitySpace, badViews, 2, derived));
}

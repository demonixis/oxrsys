// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include <openxr/openxr.h>

#include <algorithm>
#include <cstring>
#include <string>
#include <vector>

namespace
{

constexpr const char* kVulkanEnableExtensionName = "XR_KHR_vulkan_enable";
constexpr const char* kVulkanEnable2ExtensionName = "XR_KHR_vulkan_enable2";
constexpr const char* kMetalEnableExtensionName = "XR_KHR_metal_enable";
constexpr const char* kOpenGLEnableExtensionName = "XR_KHR_opengl_enable";
constexpr const char* kD3D11EnableExtensionName = "XR_KHR_D3D11_enable";
constexpr const char* kD3D12EnableExtensionName = "XR_KHR_D3D12_enable";
constexpr const char* kMetalObjectsDeviceExtensionName = "VK_EXT_metal_objects";
using GetVulkanDeviceExtensions = XrResult (*)(
    XrInstance, XrSystemId, uint32_t, uint32_t*, char*);

using FakeVkVoidFunction = void (*)();
using FakeVkGetInstanceProcAddr = FakeVkVoidFunction (*)(void*, const char*);

struct TestVulkanInstanceCreateInfoKHR
{
    XrStructureType type;
    const void* next;
    XrSystemId systemId;
    XrFlags64 createFlags;
    FakeVkGetInstanceProcAddr pfnGetInstanceProcAddr;
    const void* vulkanCreateInfo;
    const void* vulkanAllocator;
};

struct TestVulkanDeviceCreateInfoKHR
{
    XrStructureType type;
    const void* next;
    XrSystemId systemId;
    XrFlags64 createFlags;
    FakeVkGetInstanceProcAddr pfnGetInstanceProcAddr;
    void* vulkanPhysicalDevice;
    const void* vulkanCreateInfo;
    const void* vulkanAllocator;
};

using CreateVulkanInstanceKHR = XrResult (*)(
    XrInstance, const TestVulkanInstanceCreateInfoKHR*, void**, int32_t*);
using CreateVulkanDeviceKHR = XrResult (*)(
    XrInstance, const TestVulkanDeviceCreateInfoKHR*, void**, int32_t*);

void DummyVkCreateInstance() {}

FakeVkVoidFunction StubVkGetInstanceProcAddr(void*, const char* name)
{
    if (name != nullptr && std::strcmp(name, "vkCreateInstance") == 0)
    {
        return &DummyVkCreateInstance;
    }
    return nullptr;
}

void CheckXr(XrResult result, const char* expression)
{
    INFO(expression);
    REQUIRE(result == XR_SUCCESS);
}

#define XR_CHECK(expr) CheckXr((expr), #expr)

std::vector<std::string> EnumerateRuntimeExtensions()
{
    uint32_t extensionCount = 0;
    XR_CHECK(xrEnumerateInstanceExtensionProperties(nullptr, 0, &extensionCount, nullptr));

    std::vector<XrExtensionProperties> properties(extensionCount, {XR_TYPE_EXTENSION_PROPERTIES});
    XR_CHECK(xrEnumerateInstanceExtensionProperties(nullptr, extensionCount, &extensionCount,
                                                    properties.data()));

    std::vector<std::string> names;
    names.reserve(properties.size());
    for (const auto& property : properties)
    {
        names.emplace_back(property.extensionName);
    }
    return names;
}

bool HasExtension(const std::vector<std::string>& extensions, const char* extensionName)
{
    return std::find(extensions.begin(), extensions.end(), extensionName) != extensions.end();
}

XrInstance CreateInstanceWithExtensions(const std::vector<const char*>& extensions)
{
    XrInstanceCreateInfo createInfo = {XR_TYPE_INSTANCE_CREATE_INFO};
    std::strncpy(createInfo.applicationInfo.applicationName,
                 "oxrsys_loader_extension_tests",
                 XR_MAX_APPLICATION_NAME_SIZE);
    createInfo.applicationInfo.apiVersion = XR_CURRENT_API_VERSION;
    createInfo.enabledExtensionCount = static_cast<uint32_t>(extensions.size());
    createInfo.enabledExtensionNames = extensions.empty() ? nullptr : extensions.data();

    XrInstance instance = XR_NULL_HANDLE;
    XR_CHECK(xrCreateInstance(&createInfo, &instance));
    return instance;
}

} // namespace

TEST_CASE("Runtime advertises only macOS graphics extensions",
          "[runtime][loader][graphics]")
{
    const std::vector<std::string> extensions = EnumerateRuntimeExtensions();

    CHECK(HasExtension(extensions, kMetalEnableExtensionName));
    CHECK(HasExtension(extensions, kVulkanEnableExtensionName));
    CHECK(HasExtension(extensions, kVulkanEnable2ExtensionName));
    CHECK_FALSE(HasExtension(extensions, kOpenGLEnableExtensionName));
    CHECK_FALSE(HasExtension(extensions, kD3D11EnableExtensionName));
    CHECK_FALSE(HasExtension(extensions, kD3D12EnableExtensionName));
}

TEST_CASE("Removed graphics entry points are unsupported",
          "[runtime][loader][graphics]")
{
    XrInstance instance = CreateInstanceWithExtensions({});
    PFN_xrVoidFunction function = nullptr;
    CHECK(xrGetInstanceProcAddr(instance, "xrGetOpenGLGraphicsRequirementsKHR", &function) ==
          XR_ERROR_FUNCTION_UNSUPPORTED);
    CHECK(function == nullptr);
    function = nullptr;
    CHECK(xrGetInstanceProcAddr(instance, "xrGetD3D11GraphicsRequirementsKHR", &function) ==
          XR_ERROR_FUNCTION_UNSUPPORTED);
    CHECK(function == nullptr);
    function = nullptr;
    CHECK(xrGetInstanceProcAddr(instance, "xrGetD3D12GraphicsRequirementsKHR", &function) ==
          XR_ERROR_FUNCTION_UNSUPPORTED);
    CHECK(function == nullptr);
    XR_CHECK(xrDestroyInstance(instance));
}

TEST_CASE("Vulkan v1 requires MoltenVK Metal interop",
          "[runtime][loader][graphics]")
{
    XrInstance instance = CreateInstanceWithExtensions({kVulkanEnableExtensionName});
    PFN_xrVoidFunction function = nullptr;
    XR_CHECK(xrGetInstanceProcAddr(instance, "xrGetVulkanDeviceExtensionsKHR", &function));
    auto getDeviceExtensions = reinterpret_cast<GetVulkanDeviceExtensions>(function);
    REQUIRE(getDeviceExtensions != nullptr);

    uint32_t size = 0;
    XR_CHECK(getDeviceExtensions(instance, 1, 0, &size, nullptr));
    REQUIRE(size > 1);
    std::vector<char> extensions(size);
    XR_CHECK(getDeviceExtensions(instance, 1, size, &size, extensions.data()));
    const std::string extensionList(extensions.data());
    CHECK(extensionList.find(kMetalObjectsDeviceExtensionName) != std::string::npos);
    CHECK(extensionList.find("VK_KHR_portability_subset") != std::string::npos);

    XR_CHECK(xrDestroyInstance(instance));
}

TEST_CASE("System properties and view limits advertise 8192 swapchain dimensions",
          "[runtime][loader][graphics]")
{
    XrInstance instance = CreateInstanceWithExtensions({});

    XrSystemGetInfo systemGetInfo = {XR_TYPE_SYSTEM_GET_INFO};
    systemGetInfo.formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY;
    XrSystemId systemId = XR_NULL_SYSTEM_ID;
    XR_CHECK(xrGetSystem(instance, &systemGetInfo, &systemId));

    XrSystemProperties systemProperties = {XR_TYPE_SYSTEM_PROPERTIES};
    XR_CHECK(xrGetSystemProperties(instance, systemId, &systemProperties));
    CHECK(systemProperties.graphicsProperties.maxSwapchainImageWidth >= 8192);
    CHECK(systemProperties.graphicsProperties.maxSwapchainImageHeight >= 8192);

    uint32_t viewCount = 0;
    XR_CHECK(xrEnumerateViewConfigurationViews(
        instance, systemId, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, 0, &viewCount, nullptr));
    REQUIRE(viewCount == 2);
    std::vector<XrViewConfigurationView> views(viewCount, {XR_TYPE_VIEW_CONFIGURATION_VIEW});
    XR_CHECK(xrEnumerateViewConfigurationViews(
        instance, systemId, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
        viewCount, &viewCount, views.data()));
    for (const auto& view : views)
    {
        CHECK(view.maxImageRectWidth >= 8192);
        CHECK(view.maxImageRectHeight >= 8192);
    }

    XR_CHECK(xrDestroyInstance(instance));
}

TEST_CASE("Vulkan v2 create functions reject null vulkanCreateInfo",
          "[runtime][loader][graphics][vulkan]")
{
    XrInstance instance = CreateInstanceWithExtensions({kVulkanEnable2ExtensionName});

    XrSystemGetInfo systemGetInfo = {XR_TYPE_SYSTEM_GET_INFO};
    systemGetInfo.formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY;
    XrSystemId systemId = XR_NULL_SYSTEM_ID;
    XR_CHECK(xrGetSystem(instance, &systemGetInfo, &systemId));

    PFN_xrVoidFunction createInstanceFn = nullptr;
    XR_CHECK(xrGetInstanceProcAddr(instance, "xrCreateVulkanInstanceKHR", &createInstanceFn));
    auto createVulkanInstance = reinterpret_cast<CreateVulkanInstanceKHR>(createInstanceFn);
    REQUIRE(createVulkanInstance != nullptr);

    PFN_xrVoidFunction createDeviceFn = nullptr;
    XR_CHECK(xrGetInstanceProcAddr(instance, "xrCreateVulkanDeviceKHR", &createDeviceFn));
    auto createVulkanDevice = reinterpret_cast<CreateVulkanDeviceKHR>(createDeviceFn);
    REQUIRE(createVulkanDevice != nullptr);

    TestVulkanInstanceCreateInfoKHR instanceCreateInfo = {};
    instanceCreateInfo.type = XR_TYPE_VULKAN_INSTANCE_CREATE_INFO_KHR;
    instanceCreateInfo.systemId = systemId;
    instanceCreateInfo.pfnGetInstanceProcAddr = &StubVkGetInstanceProcAddr;
    instanceCreateInfo.vulkanCreateInfo = nullptr;

    void* vkInstance = nullptr;
    int32_t vkResult = 0;
    CHECK(createVulkanInstance(instance, &instanceCreateInfo, &vkInstance, &vkResult) ==
          XR_ERROR_VALIDATION_FAILURE);
    CHECK(createVulkanInstance(instance, nullptr, &vkInstance, &vkResult) ==
          XR_ERROR_VALIDATION_FAILURE);

    TestVulkanDeviceCreateInfoKHR deviceCreateInfo = {};
    deviceCreateInfo.type = XR_TYPE_VULKAN_DEVICE_CREATE_INFO_KHR;
    deviceCreateInfo.systemId = systemId;
    deviceCreateInfo.pfnGetInstanceProcAddr = &StubVkGetInstanceProcAddr;
    deviceCreateInfo.vulkanCreateInfo = nullptr;

    void* vkDevice = nullptr;
    CHECK(createVulkanDevice(instance, &deviceCreateInfo, &vkDevice, &vkResult) ==
          XR_ERROR_VALIDATION_FAILURE);
    CHECK(createVulkanDevice(instance, nullptr, &vkDevice, &vkResult) ==
          XR_ERROR_VALIDATION_FAILURE);

    XR_CHECK(xrDestroyInstance(instance));
}

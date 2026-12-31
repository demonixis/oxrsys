# SPDX-License-Identifier: MPL-2.0

cmake_minimum_required(VERSION 3.24)

set(OXRSYS_VERSION_CONFIG_FILE "${CMAKE_CURRENT_SOURCE_DIR}/config/OXRSysVersion.xcconfig")
file(STRINGS "${OXRSYS_VERSION_CONFIG_FILE}" OXRSYS_VERSION_CONFIG_LINES)
foreach(oxrsys_version_config_line IN LISTS OXRSYS_VERSION_CONFIG_LINES)
    string(REGEX REPLACE "//.*$" "" oxrsys_version_config_line "${oxrsys_version_config_line}")
    string(STRIP "${oxrsys_version_config_line}" oxrsys_version_config_line)
    if(oxrsys_version_config_line MATCHES "^([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*(.*)$")
        set("${CMAKE_MATCH_1}" "${CMAKE_MATCH_2}")
    endif()
endforeach()

if(NOT "${OXRSYS_VERSION}" MATCHES "^([0-9]+)\\.([0-9]+)\\.([0-9]+)$")
    message(FATAL_ERROR "OXRSYS_VERSION must use MAJOR.MINOR.PATCH in ${OXRSYS_VERSION_CONFIG_FILE}")
endif()
set(OXRSYS_VERSION_MAJOR "${CMAKE_MATCH_1}")
set(OXRSYS_VERSION_MINOR "${CMAKE_MATCH_2}")
set(OXRSYS_VERSION_PATCH "${CMAKE_MATCH_3}")

if(NOT "${OXRSYS_BUILD}" MATCHES "^[0-9]+$")
    message(FATAL_ERROR "OXRSYS_BUILD must be an integer in ${OXRSYS_VERSION_CONFIG_FILE}")
endif()

if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin"
        AND (NOT CMAKE_SYSTEM_NAME OR CMAKE_SYSTEM_NAME STREQUAL "Darwin")
        AND NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0" CACHE STRING
        "Minimum supported macOS version" FORCE)
endif()

project(OXRSys VERSION "${OXRSYS_VERSION}" LANGUAGES C CXX)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    message(FATAL_ERROR "OXRSys is a macOS-only OpenXR runtime")
endif()

foreach(oxrsys_removed_option IN ITEMS
        OXRSYS_BUILD_QT_FRONTENDS
        OXRSYS_VIDEO_ENCODER
        OXRSYS_LIBVA_PROVIDER)
    if(DEFINED ${oxrsys_removed_option})
        message(FATAL_ERROR
            "${oxrsys_removed_option} was removed from the macOS-only runtime"
        )
    endif()
endforeach()

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
enable_language(OBJCXX)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
enable_testing()

execute_process(
    COMMAND ${CMAKE_COMMAND} -E create_symlink
        ${CMAKE_BINARY_DIR}/compile_commands.json
        ${CMAKE_SOURCE_DIR}/compile_commands.json
    RESULT_VARIABLE oxrsys_runtime_compile_commands_symlink_result
)

if(NOT oxrsys_runtime_compile_commands_symlink_result EQUAL 0)
    message(STATUS "Failed to create compile_commands.json symlink during configure. The build sync step will retry.")
endif()

# --- FetchContent dependencies ---
include(FetchContent)

# spdlog
FetchContent_Declare(
    spdlog
    GIT_REPOSITORY https://github.com/gabime/spdlog.git
    GIT_TAG v1.15.3
    GIT_SHALLOW ON
)
set(SPDLOG_BUILD_PIC ON CACHE BOOL "Build spdlog with position independent code" FORCE)

# glm
FetchContent_Declare(
    glm
    GIT_REPOSITORY https://github.com/g-truc/glm.git
    GIT_TAG 1.0.1
    GIT_SHALLOW ON
)

FetchContent_MakeAvailable(spdlog glm)

# Catch2 for tests
FetchContent_Declare(
    Catch2
    GIT_REPOSITORY https://github.com/catchorg/Catch2.git
    GIT_TAG v3.7.1
    GIT_SHALLOW ON
)
FetchContent_MakeAvailable(Catch2)

# OpenXR SDK (loader + headers)
FetchContent_Declare(
    OpenXR
    GIT_REPOSITORY https://github.com/KhronosGroup/OpenXR-SDK.git
    GIT_TAG release-1.1.65
    GIT_SHALLOW ON
)
FetchContent_MakeAvailable(OpenXR)

# Wired Link only. Build the protocol core without the Unity plugin, libusb
# or the upstream encoders. OXRSys supplies IOKit and VideoToolbox.
FetchContent_Declare(QuestBridge
    GIT_REPOSITORY https://github.com/ElasticSea/questbridge.git
    GIT_TAG 41efb61b59b99d8a0926e62ba8e9b5d06a2ace8e
    SOURCE_SUBDIR native/src
)
FetchContent_MakeAvailable(QuestBridge)
set(QUESTBRIDGE_SRC "${questbridge_SOURCE_DIR}/native/src")
add_library(oxrsys_xrsp STATIC
    ${QUESTBRIDGE_SRC}/audio.cpp
    ${QUESTBRIDGE_SRC}/capnp.cpp
    ${QUESTBRIDGE_SRC}/controllers.cpp
    ${QUESTBRIDGE_SRC}/frame.cpp
    ${QUESTBRIDGE_SRC}/hands.cpp
    ${QUESTBRIDGE_SRC}/pose.cpp
    ${QUESTBRIDGE_SRC}/session.cpp
    ${QUESTBRIDGE_SRC}/templates_data.cpp
    ${QUESTBRIDGE_SRC}/xrsp.cpp
    runtime/src/LinkProtocol.cpp
    runtime/src/LinkTracking.cpp
)
target_include_directories(oxrsys_xrsp PUBLIC ${QUESTBRIDGE_SRC} PRIVATE common)
set_target_properties(oxrsys_xrsp PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON)

# The runtime and manual probe use the same wired pre-stream handshake.
add_library(oxrsys_link_discovery STATIC
    runtime/src/LinkDiscovery.cpp
    runtime/src/LinkIdentity.cpp
    runtime/src/LinkIpc.cpp
    runtime/src/LinkUsbSession.cpp
)
set_target_properties(oxrsys_link_discovery PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON)
target_include_directories(oxrsys_link_discovery PUBLIC runtime/src)
target_compile_definitions(oxrsys_link_discovery PRIVATE OXRSYS_LINK_VERSION="${PROJECT_VERSION}")
target_link_libraries(oxrsys_link_discovery PRIVATE spdlog::spdlog "-framework Security" "-framework CoreFoundation")
add_executable(oxrsys_link_usb_probe
    tools/LinkUsbProbe.cpp
    runtime/src/LinkUsbTransport.cpp
)
target_link_libraries(oxrsys_link_usb_probe PRIVATE oxrsys_link_discovery "-framework IOKit")

# Manual, real-device rendering check. This is an OpenXR client of the
# selected loader runtime, so it exercises the same path as a game.
add_executable(oxrsys_link_video_test tools/LinkVideoTest.mm)
target_include_directories(oxrsys_link_video_test PRIVATE runtime/src common ${openxr_SOURCE_DIR}/include)
target_compile_definitions(oxrsys_link_video_test PRIVATE XR_USE_GRAPHICS_API_METAL)
target_link_libraries(oxrsys_link_video_test PRIVATE OpenXR::openxr_loader "-framework Foundation" "-framework Metal")
add_dependencies(oxrsys_link_video_test oxrsys_runtime)

# Header-only Vulkan discovery. OXRSys must use the application's Vulkan
# dispatch and therefore intentionally does not link a Vulkan loader.
find_path(OXRSYS_VULKAN_INCLUDE_DIR
    NAMES vulkan/vulkan.h
    HINTS
        "$ENV{VULKAN_SDK}"
        /opt/homebrew
        /usr/local
    PATH_SUFFIXES include Include
    REQUIRED
)
add_library(oxrsys_vulkan_headers INTERFACE)
target_include_directories(oxrsys_vulkan_headers INTERFACE
    "${OXRSYS_VULKAN_INCLUDE_DIR}"
)
add_library(OXRSYS::VulkanHeaders ALIAS oxrsys_vulkan_headers)

# --- Our runtime ---
add_subdirectory(runtime)

add_custom_target(oxrsys_runtime_sync_compile_commands ALL
    COMMAND ${CMAKE_COMMAND}
        -DINPUT_FILE=${CMAKE_BINARY_DIR}/compile_commands.json
        -DOUTPUT_FILE=${CMAKE_SOURCE_DIR}/compile_commands.json
        -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/SyncCompileCommands.cmake
    COMMENT "Syncing compile_commands.json to the project root"
)

# --- Tests ---
set(OXRSYS_TEST_ENV_ROOT "${CMAKE_BINARY_DIR}/test-env")
set(OXRSYS_TEST_HOME "${OXRSYS_TEST_ENV_ROOT}/home")
file(MAKE_DIRECTORY "${OXRSYS_TEST_HOME}")
set(OXRSYS_ISOLATED_TEST_ENV
    "HOME=${OXRSYS_TEST_HOME}"
)

set(OXRSYS_LOGCAT_TEST_HOME "${OXRSYS_TEST_ENV_ROOT}/home-logcat")
set(OXRSYS_LOGCAT_TEST_CONFIG_DIR
    "${OXRSYS_LOGCAT_TEST_HOME}/Library/Application Support/OXRSys"
)
set(OXRSYS_FAKE_ADB "${OXRSYS_TEST_ENV_ROOT}/fake-adb")
file(MAKE_DIRECTORY "${OXRSYS_LOGCAT_TEST_CONFIG_DIR}")
file(WRITE "${OXRSYS_LOGCAT_TEST_CONFIG_DIR}/oxrsys-runtime.toml"
    "[logging]\n"
    "file_logging = false\n"
    "quest_logcat = true\n"
)
file(WRITE "${OXRSYS_FAKE_ADB}"
    "#!/bin/sh\n"
    "exec sleep 30\n"
)
file(CHMOD "${OXRSYS_FAKE_ADB}"
    PERMISSIONS
        OWNER_READ OWNER_WRITE OWNER_EXECUTE
        GROUP_READ GROUP_EXECUTE
        WORLD_READ WORLD_EXECUTE
)
set(OXRSYS_LOGCAT_TEST_ENV
    "HOME=${OXRSYS_LOGCAT_TEST_HOME}"
    "OXRSYS_ADB_PATH=${OXRSYS_FAKE_ADB}"
)

add_executable(oxrsys_runtime_tests
    tests/TestBoundedDrain.cpp
    tests/TestClientAdmission.cpp
    tests/TestClientLiveness.cpp
    tests/TestConfig.cpp
    tests/TestControlReplies.cpp
    tests/TestEncodedFrameStats.cpp
    tests/TestEncoderHelperIpc.cpp
    tests/TestEncoderPathPolicy.cpp
    tests/TestInputManager.cpp
    tests/TestKeyframeRequestPolicy.cpp
    tests/TestLinkDiscovery.cpp
    tests/TestLinkIdentity.cpp
    tests/TestLinkIpc.cpp
    tests/TestLinkProtocol.cpp
    tests/TestLinkTracking.cpp
    tests/TestLinkUsbTransport.cpp
    ${QUESTBRIDGE_SRC}/json.cpp
    tests/TestNackRetransmitCache.cpp
    tests/TestTrackingReceiver.cpp
    tests/TestSpaceVelocity.cpp
    tests/TestRuntimePlatform.cpp
    tests/TestStreamingAbr.cpp
    tests/TestStreamingFrameQueue.cpp
    tests/TestPacingThreadPolicy.cpp
    tests/TestPacketPacer.cpp
    tests/TestPeerToPeerFraming.cpp
    tests/TestStreamingReconfigure.cpp
    tests/TestSnapshotLeasePool.cpp
    tests/TestSnapshotWaitPolicy.cpp
    tests/TestSwapchainCreateValidation.cpp
    tests/TestTimespecConversion.cpp
    tests/TestVideoCodecSelection.cpp
    tests/TestVideoTextureFormat.cpp
    tests/TestVulkanDispatch.cpp
    tests/TestCompositionLayerAlpha.cpp
    tests/TestCompositionOverlay.cpp
    tests/TestProtocolLayout.cpp
    tests/TestQuestAccessUnit.cpp
    tests/TestQuestDisplayRefresh.cpp
    tests/TestQuestPassthroughAlphaPolicy.cpp
    tests/TestQuestShellInteraction.cpp
    tests/TestQuestFoveation.cpp
    tests/TestQuestFrameReassembler.cpp
    tests/TestQuestStreamLink.cpp
    clients/android-vr/app/src/main/cpp/QuestFrameReassembler.cpp
    clients/android-vr/app/src/main/cpp/QuestPassthroughAlphaPolicy.cpp
    clients/android-vr/app/src/main/cpp/QuestShellInteraction.cpp
    runtime/src/InputManager.cpp
    runtime/src/TrackingReceiver.cpp
    runtime/src/Config.cpp
    runtime/src/RuntimePlatform.cpp
    runtime/src/RuntimeSockets.cpp
    runtime/src/StreamingFrameQueue.cpp
    runtime/src/PacketPacer.cpp
    runtime/src/VideoCodecSelection.cpp
    runtime/src/EncoderPathPolicy.cpp
    runtime/src/VulkanDispatch.cpp
)
target_include_directories(oxrsys_runtime_tests PRIVATE
    runtime/src
    runtime/encoder_helper
    clients/android-vr/app/src/main/cpp
    common
    ${openxr_SOURCE_DIR}/include
)
target_link_libraries(oxrsys_runtime_tests PRIVATE
    oxrsys_link_discovery
    oxrsys_xrsp
    Catch2::Catch2WithMain
    glm::glm
    spdlog::spdlog
    OXRSYS::VulkanHeaders
    ${CMAKE_DL_LIBS}
)
target_compile_definitions(oxrsys_runtime_tests PRIVATE
    OXRSYS_LINK_FIXTURES="${questbridge_SOURCE_DIR}/tests/fixtures"
    XR_USE_GRAPHICS_API_METAL
    XR_USE_GRAPHICS_API_VULKAN
)
add_test(NAME oxrsys_runtime_tests COMMAND oxrsys_runtime_tests)
set_tests_properties(oxrsys_runtime_tests PROPERTIES
    ENVIRONMENT "${OXRSYS_ISOLATED_TEST_ENV}"
    TIMEOUT 120
)
add_test(NAME oxrsys_runtime_logcat_timeout
    COMMAND oxrsys_runtime_tests "Config singleton initializes with bounded Quest logcat clear"
)
set_tests_properties(oxrsys_runtime_logcat_timeout PROPERTIES
    ENVIRONMENT "${OXRSYS_LOGCAT_TEST_ENV}"
    TIMEOUT 10
)

add_executable(oxrsys_runtime_status_tests
    tests/TestRuntimeStatus.cpp
    runtime/src/RuntimeStatus.cpp
    runtime/src/Config.cpp
    runtime/src/RuntimePlatform.cpp
)
target_include_directories(oxrsys_runtime_status_tests PRIVATE
    runtime/src
    common
)
target_link_libraries(oxrsys_runtime_status_tests PRIVATE
    Catch2::Catch2WithMain
    spdlog::spdlog
    ${CMAKE_DL_LIBS}
)
add_test(NAME oxrsys_runtime_status_tests COMMAND oxrsys_runtime_status_tests)
set_tests_properties(oxrsys_runtime_status_tests PROPERTIES
    ENVIRONMENT "${OXRSYS_ISOLATED_TEST_ENV}"
    TIMEOUT 120
)

add_executable(oxrsys_runtime_loader_extension_tests
    tests/TestRuntimeLoaderExtensions.cpp
)
target_include_directories(oxrsys_runtime_loader_extension_tests PRIVATE
    ${openxr_SOURCE_DIR}/include
)
target_link_libraries(oxrsys_runtime_loader_extension_tests PRIVATE
    Catch2::Catch2WithMain
    OpenXR::openxr_loader
)
add_dependencies(oxrsys_runtime_loader_extension_tests oxrsys_runtime)
add_test(NAME oxrsys_runtime_loader_extension_tests
    COMMAND oxrsys_runtime_loader_extension_tests
)
set_tests_properties(oxrsys_runtime_loader_extension_tests PROPERTIES
    ENVIRONMENT
        "HOME=${OXRSYS_TEST_HOME};XR_RUNTIME_JSON=$<TARGET_FILE_DIR:oxrsys_runtime>/oxrsys-runtime.json"
    TIMEOUT 120
)

set(OXRSYS_RUNTIME_TEST_TARGETS
    oxrsys_runtime
    oxrsys_runtime_tests
    oxrsys_runtime_status_tests
    oxrsys_runtime_loader_extension_tests
)

add_executable(oxrsys_runtime_api_tests
    tests/TestRuntimeApi.cpp
    tests/TestMetalSupport.mm
)
target_include_directories(oxrsys_runtime_api_tests PRIVATE
    runtime/src
    common
    ${openxr_SOURCE_DIR}/include
)
target_link_libraries(oxrsys_runtime_api_tests PRIVATE
    Catch2::Catch2WithMain
    OpenXR::openxr_loader
    "-framework IOKit"
    "-framework CoreFoundation"
    "-framework Metal"
    "-framework Foundation"
)
target_compile_definitions(oxrsys_runtime_api_tests PRIVATE
    XR_USE_GRAPHICS_API_METAL
    OXRSYS_VERSION_MAJOR=${OXRSYS_VERSION_MAJOR}
    OXRSYS_VERSION_MINOR=${OXRSYS_VERSION_MINOR}
    OXRSYS_VERSION_PATCH=${OXRSYS_VERSION_PATCH}
)
add_dependencies(oxrsys_runtime_api_tests oxrsys_runtime)
add_test(NAME oxrsys_runtime_api_tests COMMAND oxrsys_runtime_api_tests)
set_tests_properties(oxrsys_runtime_api_tests PROPERTIES
    ENVIRONMENT
        "HOME=${OXRSYS_TEST_HOME};XR_RUNTIME_JSON=$<TARGET_FILE_DIR:oxrsys_runtime>/oxrsys-runtime.json"
    TIMEOUT 120
)
list(APPEND OXRSYS_RUNTIME_TEST_TARGETS oxrsys_runtime_api_tests)

# The Link Home helper and the encoder tests use the same media stack.
# Tests supply their own recorded USB interface.
add_library(oxrsys_link_media STATIC
    runtime/src/LinkHomeBridge.cpp
    runtime/src/LinkServer.cpp
    runtime/src/RuntimeStatus.cpp
    runtime/src/StreamingFrameQueue.cpp
    runtime/src/TrackingReceiver.cpp
    runtime/src/RuntimeSockets.cpp
    runtime/src/VideoEncoder.mm
    runtime/src/OverlayCompositor.mm
    runtime/src/EncoderHelperClient.mm
    runtime/src/EncoderPathPolicy.cpp
    runtime/src/Config.cpp
    runtime/src/RuntimePlatform.cpp
    runtime/src/Runtime.cpp
    runtime/src/SwapchainCommon.cpp
    runtime/src/SwapchainMetal.mm
    runtime/src/SwapchainVulkan.cpp
)
target_include_directories(oxrsys_link_media PUBLIC
    runtime/src
    runtime/encoder_helper
    common
    ${openxr_SOURCE_DIR}/include
)
target_link_libraries(oxrsys_link_media PUBLIC
    oxrsys_xrsp
    oxrsys_link_discovery
    spdlog::spdlog
    glm::glm
    OXRSYS::VulkanHeaders
    "-framework Metal"
    "-framework MetalPerformanceShaders"
    "-framework Foundation"
    "-framework VideoToolbox"
    "-framework CoreMedia"
    "-framework CoreVideo"
    "-framework IOSurface"
)
target_compile_definitions(oxrsys_link_media PUBLIC
    XR_USE_GRAPHICS_API_METAL
    XR_USE_GRAPHICS_API_VULKAN
    OXRSYS_VERSION_MAJOR=${OXRSYS_VERSION_MAJOR}
    OXRSYS_VERSION_MINOR=${OXRSYS_VERSION_MINOR}
    OXRSYS_VERSION_PATCH=${OXRSYS_VERSION_PATCH}
)

set(OXRSYS_QUEST_SHELL clients/android-vr/app/src/main/cpp)
add_library(oxrsys_link_scene STATIC
    tools/LinkHomeScene.mm
    ${OXRSYS_QUEST_SHELL}/QuestShellInteraction.cpp
)
target_include_directories(oxrsys_link_scene PUBLIC tools ${OXRSYS_QUEST_SHELL} ${openxr_SOURCE_DIR}/include)
target_link_libraries(oxrsys_link_scene PUBLIC
    "-framework Foundation" "-framework Metal" "-framework CoreGraphics" "-framework CoreText")

add_executable(oxrsys-link-home
    tools/LinkHome.mm
    runtime/src/LinkUsbTransport.cpp
)
target_link_libraries(oxrsys-link-home PRIVATE oxrsys_link_media oxrsys_link_scene "-framework IOKit")
set_target_properties(oxrsys-link-home PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "$<TARGET_FILE_DIR:oxrsys_runtime>"
)
add_dependencies(oxrsys_runtime oxrsys-link-home)

add_executable(oxrsys_videotoolbox_encoder_tests
    tests/TestLinkHomeBridge.cpp
    tests/TestLinkHomeScene.mm
    tests/TestLinkServer.mm
    ${QUESTBRIDGE_SRC}/json.cpp
    tests/TestVideoToolboxEncoder.mm
    tests/TestEncoderHelperClient.mm
    tests/TestOverlayCompositor.mm
)
target_include_directories(oxrsys_videotoolbox_encoder_tests PRIVATE ${questbridge_SOURCE_DIR}/native/tests)
target_link_libraries(oxrsys_videotoolbox_encoder_tests PRIVATE oxrsys_link_media oxrsys_link_scene Catch2::Catch2WithMain)
target_compile_definitions(oxrsys_videotoolbox_encoder_tests PRIVATE
    OXRSYS_LINK_FIXTURES="${questbridge_SOURCE_DIR}/tests/fixtures"
)
add_test(NAME oxrsys_videotoolbox_encoder_tests
    COMMAND oxrsys_videotoolbox_encoder_tests
)
# The encoder tests drive the build's own native-arm64 helper, wherever the
# runtime dylib that would normally sit beside it is.
add_dependencies(oxrsys_videotoolbox_encoder_tests oxrsys-encoder-helper)
set_tests_properties(oxrsys_videotoolbox_encoder_tests PROPERTIES
    ENVIRONMENT
        "${OXRSYS_ISOLATED_TEST_ENV};OXRSYS_ENCODER_HELPER_PATH=$<TARGET_FILE:oxrsys-encoder-helper>"
    TIMEOUT 60
)
list(APPEND OXRSYS_RUNTIME_TEST_TARGETS oxrsys_videotoolbox_encoder_tests)

# Packet pacing probe (not a test): a synthetic 90 fps stream packetised like
# StreamingServer::SendNalUnit, paced by PacketPacer, sent to a receiver on
# 127.0.0.1 only. Prints burst length, packet spacing, peak 1 ms rate and the
# latency the pacing adds. See tools/PacingProbe.cpp.
add_executable(oxrsys_pacing_probe
    tools/PacingProbe.cpp
    runtime/src/PacketPacer.cpp
)
target_include_directories(oxrsys_pacing_probe PRIVATE
    runtime/src
    common
)

# Encoder latency bench (not a test): the runtime's own VideoEncoder, with its
# VideoToolbox session setup, Metal compose and colour conversion, fed a
# GPU-rendered moving pattern at a fixed rate. Prints submit->callback latency
# percentiles, bytes per frame and whether the session is hardware. Needs a Mac
# with a GPU and a media engine, so it is not run by ctest. See tools/EncoderBench.mm.
add_executable(oxrsys_encoder_bench
    tools/EncoderBench.mm
    runtime/src/VideoEncoder.mm
    runtime/src/OverlayCompositor.mm
    runtime/src/EncoderHelperClient.mm
    runtime/src/EncoderPathPolicy.cpp
    runtime/src/Config.cpp
    runtime/src/RuntimePlatform.cpp
    runtime/src/Runtime.cpp
    runtime/src/SwapchainCommon.cpp
    runtime/src/SwapchainMetal.mm
    runtime/src/SwapchainVulkan.cpp
)
target_include_directories(oxrsys_encoder_bench PRIVATE
    runtime/src
    runtime/encoder_helper
    common
    ${openxr_SOURCE_DIR}/include
)
target_link_libraries(oxrsys_encoder_bench PRIVATE
    spdlog::spdlog
    glm::glm
    OXRSYS::VulkanHeaders
    "-framework Metal"
    "-framework MetalPerformanceShaders"
    "-framework Foundation"
    "-framework VideoToolbox"
    "-framework CoreMedia"
    "-framework CoreVideo"
    "-framework IOSurface"
)
target_compile_definitions(oxrsys_encoder_bench PRIVATE
    XR_USE_GRAPHICS_API_METAL
    XR_USE_GRAPHICS_API_VULKAN
    OXRSYS_VERSION_MAJOR=${OXRSYS_VERSION_MAJOR}
    OXRSYS_VERSION_MINOR=${OXRSYS_VERSION_MINOR}
    OXRSYS_VERSION_PATCH=${OXRSYS_VERSION_PATCH}
    # The runtime looks for the helper beside its dylib, which this binary is
    # not; the bench falls back to the one this build produced.
    "OXRSYS_BENCH_HELPER_PATH=\"$<TARGET_FILE:oxrsys-encoder-helper>\""
)
add_dependencies(oxrsys_encoder_bench oxrsys-encoder-helper)

add_dependencies(oxrsys_runtime_sync_compile_commands
    ${OXRSYS_RUNTIME_TEST_TARGETS}
)

option(OXRSYS_ENABLE_CTS "Fetch and wire an opt-in OpenXR CTS lane" OFF)

add_custom_target(oxrsys_runtime_set_default_runtime
    COMMAND /bin/zsh ${CMAKE_CURRENT_SOURCE_DIR}/scripts/oxrsys_runtime_default.sh set $<TARGET_FILE_DIR:oxrsys_runtime>/oxrsys-runtime.json
    DEPENDS oxrsys_runtime
    USES_TERMINAL
    COMMENT "Registering the generated OpenXR manifest as the default runtime for this user"
)

if(OXRSYS_ENABLE_CTS)
    include(ExternalProject)

    set(OXRSYS_CTS_TAG "openxr-cts-1.1.57.0" CACHE STRING "Pinned OpenXR CTS tag")
    set(OXRSYS_CTS_GRAPHICS_PLUGIN "metal" CACHE STRING "Graphics plugin to use for the CTS baseline")
    set(OXRSYS_CTS_FILTER "exclude:[interactive]" CACHE STRING "Catch2 filter used for the CTS baseline")
    set(OXRSYS_CTS_PREFIX_DIR "${CMAKE_BINARY_DIR}/thirdparty/OpenXR-CTS")
    set(OXRSYS_CTS_SOURCE_DIR "${OXRSYS_CTS_PREFIX_DIR}/source")
    set(OXRSYS_CTS_BINARY_DIR "${OXRSYS_CTS_PREFIX_DIR}/build")
    set(OXRSYS_CTS_REPORT_DIR "${CMAKE_BINARY_DIR}/reports/openxr-cts")
    set(OXRSYS_CTS_CMAKE_ARGS
        -DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}
    )
    if(APPLE)
        execute_process(
            COMMAND xcrun --find metal
            RESULT_VARIABLE OXRSYS_CTS_METAL_RESULT
            OUTPUT_VARIABLE OXRSYS_CTS_METAL_EXECUTABLE
            OUTPUT_STRIP_TRAILING_WHITESPACE
            ERROR_QUIET
        )
        if(OXRSYS_CTS_METAL_RESULT EQUAL 0 AND OXRSYS_CTS_METAL_EXECUTABLE)
            set(MetalTools_METAL_EXECUTABLE "${OXRSYS_CTS_METAL_EXECUTABLE}" CACHE FILEPATH "Path to the Apple metal compiler" FORCE)
        endif()
        execute_process(
            COMMAND xcrun --find metallib
            RESULT_VARIABLE OXRSYS_CTS_METALLIB_RESULT
            OUTPUT_VARIABLE OXRSYS_CTS_METALLIB_EXECUTABLE
            OUTPUT_STRIP_TRAILING_WHITESPACE
            ERROR_QUIET
        )
        if(OXRSYS_CTS_METALLIB_RESULT EQUAL 0 AND OXRSYS_CTS_METALLIB_EXECUTABLE)
            set(MetalTools_METALLIB_EXECUTABLE "${OXRSYS_CTS_METALLIB_EXECUTABLE}" CACHE FILEPATH "Path to the Apple metallib compiler" FORCE)
        endif()
        if(MetalTools_METAL_EXECUTABLE AND MetalTools_METALLIB_EXECUTABLE)
            list(APPEND OXRSYS_CTS_CMAKE_ARGS
                -DMetalTools_METAL_EXECUTABLE=${MetalTools_METAL_EXECUTABLE}
                -DMetalTools_METALLIB_EXECUTABLE=${MetalTools_METALLIB_EXECUTABLE}
            )
        else()
            message(WARNING "Could not resolve metal and metallib with xcrun; install the Xcode Metal Toolchain before running the CTS Metal target.")
        endif()
    endif()

    ExternalProject_Add(openxr_cts
        GIT_REPOSITORY https://github.com/KhronosGroup/OpenXR-CTS.git
        GIT_TAG ${OXRSYS_CTS_TAG}
        GIT_SHALLOW ON
        PREFIX "${OXRSYS_CTS_PREFIX_DIR}"
        SOURCE_DIR "${OXRSYS_CTS_SOURCE_DIR}"
        BINARY_DIR "${OXRSYS_CTS_BINARY_DIR}"
        CMAKE_ARGS
            ${OXRSYS_CTS_CMAKE_ARGS}
        UPDATE_DISCONNECTED ON
        INSTALL_COMMAND ""
        EXCLUDE_FROM_ALL ON
    )

    add_custom_target(openxr_cts_run
        COMMAND ${CMAKE_COMMAND} -E make_directory "${OXRSYS_CTS_REPORT_DIR}"
        COMMAND ${CMAKE_COMMAND}
            -DCTS_BINARY_DIR=${OXRSYS_CTS_BINARY_DIR}
            -DREPORT_DIR=${OXRSYS_CTS_REPORT_DIR}
            -DRUNTIME_JSON=$<TARGET_FILE_DIR:oxrsys_runtime>/oxrsys-runtime.json
            -DCTS_GRAPHICS_PLUGIN=${OXRSYS_CTS_GRAPHICS_PLUGIN}
            -DCTS_FILTER=${OXRSYS_CTS_FILTER}
            -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/RunOpenXRCTS.cmake
        DEPENDS openxr_cts oxrsys_runtime
        USES_TERMINAL
        COMMENT "Running the pinned OpenXR CTS baseline against the OXRSys runtime"
    )
endif()

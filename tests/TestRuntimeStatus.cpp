// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "Config.h"
#include "RuntimeStatus.h"

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <limits>
#include <sstream>
#include <string>

namespace
{

std::string ReadFile(const std::filesystem::path& path)
{
    std::ifstream file(path);
    std::ostringstream output;
    output << file.rdbuf();
    return output.str();
}

bool Contains(const std::string& text, const std::string& needle)
{
    return text.find(needle) != std::string::npos;
}

std::filesystem::path RuntimeStatusPathForHome(const std::filesystem::path& home)
{
    return home / "Library/Application Support/OXRSys/runtime_status.json";
}

} // namespace

TEST_CASE("RuntimeStatus writes streaming stats only while streaming", "[runtime-status]")
{
    const auto suffix = std::chrono::steady_clock::now().time_since_epoch().count();
    const std::filesystem::path home =
        std::filesystem::temp_directory_path() /
        ("openxr-runtime-status-test-" + std::to_string(suffix));
    std::filesystem::create_directories(home);

    setenv("HOME", home.string().c_str(), 1);

    RuntimeStatus::SetApplicationName("Status Test");
    RuntimeStatus::SetStreaming("usb_adb", "Quest 3");

    RuntimeStatus::StreamingStats stats = {};
    stats.sampleUnixMilliseconds = 1800000000000;
    stats.refreshRateHz = 90;
    stats.currentBitrateMbps = 42;
    stats.maxBitrateMbps = 50;
    stats.configuredBitrateMbps = 80;
    stats.renderWidth = 3664;
    stats.renderHeight = 1920;
    stats.encodedWidth = 2752;
    stats.encodedHeight = 1440;
    stats.videoCodec = "h264";
    stats.encoderPreset = "quality";
    stats.encoder10BitActive = true;
    stats.foveatedEncodingPreset = "medium";
    stats.foveatedEncodingRequestedPreset = "medium";
    stats.foveatedEncodingStatus = "active";
    stats.foveatedEncodingActive = true;
    stats.clientFoveationPreset = "high";
    stats.clientUpscaling = true;
    stats.clientReprojectionMode = "pose_warp";
    stats.abrMode = "full";
    stats.abrState = "constrained";
    stats.abrProfile = "reduced";
    stats.resolutionScale = 0.68;
    stats.dynamicResolutionMinScale = 0.50;
    stats.streamReconfigure = true;
    stats.streamConfigSequence = 7;
    stats.passthroughEnabled = true;
    stats.passthroughSupported = false;
    stats.passthroughReady = false;
    stats.occlusionMode = "scene_mesh";
    stats.spatialEnabled = true;
    stats.headsetAudio = false;
    stats.serverPipelineLatencyMs = 12.5;
    stats.clientPipelineLatencyMs = 18.25;
    stats.clientReceiveToSubmitMs = 1.5;
    stats.clientDecodeMs = 6.75;
    stats.clientCompositorMs = 11.0;
    stats.predictionHorizonMs = 30.75;
    stats.displayedFrameAgeMs = 24.5;
    stats.encodeQueueAverageMs = 0.5;
    stats.encodeQueueP95Ms = 1.25;
    stats.encodeGpuAverageMs = 2.0;
    stats.encodeGpuP95Ms = 3.5;
    stats.encodeSubmitAverageMs = 0.1;
    stats.encodeSubmitP95Ms = 0.2;
    stats.encodeCallbackAverageMs = 4.0;
    stats.encodeCallbackP95Ms = 5.5;
    stats.encodeTotalAverageMs = 8.0;
    stats.encodeTotalP95Ms = 9.5;
    stats.encodedFramesTotal = 120;
    stats.encoderDroppedFramesTotal = 2;
    stats.replacedFramesDelta = 3;
    stats.keyframeRequestsDelta = 1;
    stats.pendingDepthMax = 1;
    stats.videoSendQueueDepthMax = 2;
    stats.videoSendDroppedFramesDelta = 4;
    stats.videoTcpSendFailuresDelta = 1;
    stats.videoUdpRetransmittedPacketsDelta = 7;
    stats.reprojectedFramesDelta = 5;
    stats.staleFrameReusesDelta = 6;
    stats.renderPoseFallbacksDelta = 2;
    RuntimeStatus::SetStreamingStats(stats);

    const auto statusPath = RuntimeStatusPathForHome(home);
    const std::string streamingStatus = ReadFile(statusPath);

    CHECK(Contains(streamingStatus, "\"state\": \"streaming\""));
    CHECK(Contains(streamingStatus, "\"transport\": \"usb_adb\""));
    CHECK(Contains(streamingStatus, "\"streaming_stats\""));
    CHECK(Contains(streamingStatus, "\"sample_unix_ms\": 1800000000000"));
    CHECK(Contains(streamingStatus, "\"refresh_rate_hz\": 90"));
    CHECK(Contains(streamingStatus, "\"current_bitrate_mbps\": 42"));
    CHECK(Contains(streamingStatus, "\"max_bitrate_mbps\": 50"));
    CHECK(Contains(streamingStatus, "\"configured_bitrate_mbps\": 80"));
    CHECK(Contains(streamingStatus, "\"video_codec\": \"h264\""));
    CHECK(Contains(streamingStatus, "\"encoder_preset\": \"quality\""));
    CHECK(Contains(streamingStatus, "\"encoder_10bit_active\": true"));
    CHECK(Contains(streamingStatus, "\"foveated_encoding_preset\": \"medium\""));
    CHECK(Contains(streamingStatus, "\"foveated_encoding_requested_preset\": \"medium\""));
    CHECK(Contains(streamingStatus, "\"foveated_encoding_status\": \"active\""));
    CHECK(Contains(streamingStatus, "\"foveated_encoding_active\": true"));
    CHECK(Contains(streamingStatus, "\"client_foveation_preset\": \"high\""));
    CHECK(Contains(streamingStatus, "\"client_upscaling\": true"));
    CHECK(Contains(streamingStatus, "\"client_reprojection_mode\": \"pose_warp\""));
    CHECK(Contains(streamingStatus, "\"abr_mode\": \"full\""));
    CHECK(Contains(streamingStatus, "\"abr_state\": \"constrained\""));
    CHECK(Contains(streamingStatus, "\"abr_profile\": \"reduced\""));
    CHECK(Contains(streamingStatus, "\"resolution_scale\": 0.68"));
    CHECK(Contains(streamingStatus, "\"dynamic_resolution_min_scale\": 0.5"));
    CHECK(Contains(streamingStatus, "\"stream_reconfigure\": true"));
    CHECK(Contains(streamingStatus, "\"stream_config_sequence\": 7"));
    CHECK(Contains(streamingStatus, "\"passthrough_enabled\": true"));
    CHECK(Contains(streamingStatus, "\"passthrough_supported\": false"));
    CHECK(Contains(streamingStatus, "\"passthrough_ready\": false"));
    CHECK(Contains(streamingStatus, "\"occlusion_mode\": \"scene_mesh\""));
    CHECK(Contains(streamingStatus, "\"spatial_enabled\": true"));
    CHECK(Contains(streamingStatus, "\"headset_audio\": false"));
    CHECK(Contains(streamingStatus, "\"server_pipeline\": 12.5"));
    CHECK(Contains(streamingStatus, "\"displayed_frame_age\": 24.5"));
    CHECK(Contains(streamingStatus, "\"total_p95\": 9.5"));
    CHECK(Contains(streamingStatus, "\"encoded_frames_total\": 120"));
    CHECK(Contains(streamingStatus, "\"keyframe_requests_delta\": 1"));
    CHECK(Contains(streamingStatus, "\"video_send_queue_depth_max\": 2"));
    CHECK(Contains(streamingStatus, "\"video_send_dropped_frames_delta\": 4"));
    CHECK(Contains(streamingStatus, "\"video_tcp_send_failures_delta\": 1"));
    CHECK(Contains(streamingStatus, "\"video_udp_retransmitted_packets_delta\": 7"));
    CHECK(Contains(streamingStatus, "\"reprojected_frames_delta\": 5"));
    CHECK(Contains(streamingStatus, "\"stale_frame_reuses_delta\": 6"));
    CHECK(Contains(streamingStatus, "\"render_pose_fallbacks_delta\": 2"));

    stats.encoder10BitActive = false;
    RuntimeStatus::SetStreamingStats(stats);
    CHECK(Contains(ReadFile(statusPath), "\"encoder_10bit_active\": false"));

    RuntimeStatus::SetStreaming("avp_usb", "OXRSys visionOS");
    const std::string avpUsbStatus = ReadFile(statusPath);
    CHECK(Contains(avpUsbStatus, "\"state\": \"streaming\""));
    CHECK(Contains(avpUsbStatus, "\"transport\": \"avp_usb\""));
    CHECK(Contains(avpUsbStatus, "\"device_type\": \"vision_pro\""));
    CHECK(Contains(avpUsbStatus, "\"client_name\": \"OXRSys visionOS\""));

    RuntimeStatus::SetIdle();
    const std::string idleStatus = ReadFile(statusPath);

    CHECK(Contains(idleStatus, "\"state\": \"idle\""));
    CHECK(!Contains(idleStatus, "\"streaming_stats\""));

    // A failed temporary-file open must preserve the last complete status.
    const auto tempPath = std::filesystem::path(statusPath.string() + ".tmp");
    REQUIRE(std::filesystem::create_directory(tempPath));
    RuntimeStatus::SetStreaming("wifi", "Quest 3");
    CHECK(ReadFile(statusPath) == idleStatus);
    REQUIRE(std::filesystem::remove(tempPath));

    // A failed replacement must leave the destination intact and remove the temporary file.
    REQUIRE(std::filesystem::remove(statusPath));
    REQUIRE(std::filesystem::create_directory(statusPath));
    {
        std::ofstream file(statusPath / "keep.txt");
        file << "existing data";
    }
    RuntimeStatus::SetIdle();
    CHECK(ReadFile(statusPath / "keep.txt") == "existing data");
    CHECK_FALSE(std::filesystem::exists(tempPath));
    std::filesystem::remove_all(statusPath);
    RuntimeStatus::SetStreaming("wifi", "Quest 3");
    CHECK(Contains(ReadFile(statusPath), "\"state\": \"streaming\""));

    // A file blocking the parent directory must not throw, and a later write must recover.
    std::filesystem::remove_all(home);
    {
        std::ofstream file(home);
        file << "blocked directory";
    }
    CHECK_NOTHROW(RuntimeStatus::SetIdle());
    CHECK(ReadFile(home) == "blocked directory");
    REQUIRE(std::filesystem::remove(home));
    RuntimeStatus::SetIdle();
    CHECK(Contains(ReadFile(statusPath), "\"state\": \"idle\""));

    std::error_code ec;
    std::filesystem::remove_all(home, ec);
}

TEST_CASE("RuntimeStatus writes connection diagnostics", "[runtime-status]")
{
    // The configuration resolves the status path once per process, from HOME at its first use:
    // a temporary home set here, or the one an earlier test case set. Never the user's home.
    const auto suffix = std::chrono::steady_clock::now().time_since_epoch().count();
    const std::filesystem::path home =
        std::filesystem::temp_directory_path() /
        ("openxr-runtime-status-diagnostics-test-" + std::to_string(suffix));
    std::filesystem::create_directories(home);
    setenv("HOME", home.string().c_str(), 1);
    const std::filesystem::path statusPath = Config::Get().runtimeStatusPath;
    REQUIRE(statusPath.string().rfind(std::filesystem::temp_directory_path().string(), 0) == 0);

    RuntimeStatus::SetApplicationName("Diagnostics Test");
    RuntimeStatus::SetLastRefusedClient("");
    RuntimeStatus::SetLastDisconnectReason("");
    RuntimeStatus::SetLastError("");
    std::string status = ReadFile(statusPath);
    CHECK(Contains(status, "\"waiting_for_client\": false"));
    CHECK(Contains(status, "\"last_refused_client\": \"\""));
    CHECK(Contains(status, "\"last_disconnect_reason\": \"\""));
    CHECK(Contains(status, "\"last_error\": \"\""));
    CHECK(Contains(status, "\"local_network_error\": \"\""));
    CHECK(Contains(status, "\"peer_to_peer_link\": \"off\""));

    // The server starts and waits for a headset.
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetWaitingForClient(true);
    CHECK(Contains(ReadFile(statusPath), "\"waiting_for_client\": true"));

    // Streaming means no longer waiting; the diagnostics survive the state change.
    RuntimeStatus::SetLastError("No graphics device is available to encode video");
    RuntimeStatus::SetStreaming("wifi", "Quest 3");
    RuntimeStatus::SetLastRefusedClient("192.0.2.20 (Pico 4)");
    status = ReadFile(statusPath);
    CHECK(Contains(status, "\"state\": \"streaming\""));
    CHECK(Contains(status, "\"waiting_for_client\": false"));
    CHECK(Contains(status, "\"last_refused_client\": \"192.0.2.20 (Pico 4)\""));
    CHECK(Contains(status, "\"last_error\": \"No graphics device is available to encode video\""));

    // The headset times out: back to waiting, with the reason.
    RuntimeStatus::SetIdle();
    RuntimeStatus::SetLastDisconnectReason("Headset stopped responding (3 s without tracking)");
    RuntimeStatus::SetLastRefusedClient("");
    RuntimeStatus::SetWaitingForClient(true);
    status = ReadFile(statusPath);
    CHECK(Contains(status, "\"state\": \"idle\""));
    CHECK(Contains(status, "\"waiting_for_client\": true"));
    CHECK(Contains(status, "\"last_refused_client\": \"\""));
    CHECK(Contains(status,
                   "\"last_disconnect_reason\": \"Headset stopped responding (3 s without tracking)\""));

    RuntimeStatus::SetLocalNetworkError("Discovery broadcasts to the local network fail");
    CHECK(Contains(ReadFile(statusPath),
                   "\"local_network_error\": \"Discovery broadcasts to the local network fail\""));
    RuntimeStatus::SetLocalNetworkError("");
    CHECK(Contains(ReadFile(statusPath), "\"local_network_error\": \"\""));

    // Values are JSON-escaped.
    RuntimeStatus::SetLastError("codec \"h265\" failed");
    CHECK(Contains(ReadFile(statusPath), "\"last_error\": \"codec \\\"h265\\\" failed\""));

    // An unchanged value does not rewrite the file.
    REQUIRE(std::filesystem::remove(statusPath));
    RuntimeStatus::SetWaitingForClient(true);
    RuntimeStatus::SetLastError("codec \"h265\" failed");
    CHECK_FALSE(std::filesystem::exists(statusPath));
    RuntimeStatus::SetWaitingForClient(false);
    CHECK(Contains(ReadFile(statusPath), "\"waiting_for_client\": false"));

    // The peer-to-peer link survives state changes until the bridge reports another state.
    RuntimeStatus::SetPeerToPeerLink("advertising");
    CHECK(Contains(ReadFile(statusPath), "\"peer_to_peer_link\": \"advertising\""));
    RuntimeStatus::SetPeerToPeerLink("connected:awdl0");
    RuntimeStatus::SetStreaming("wifi", "Apple Vision Pro");
    CHECK(Contains(ReadFile(statusPath), "\"peer_to_peer_link\": \"connected:awdl0\""));
    RuntimeStatus::SetIdle();
    CHECK(Contains(ReadFile(statusPath), "\"peer_to_peer_link\": \"connected:awdl0\""));
    RuntimeStatus::SetPeerToPeerLink("off");
    CHECK(Contains(ReadFile(statusPath), "\"peer_to_peer_link\": \"off\""));

    std::error_code ec;
    std::filesystem::remove(statusPath, ec);
    std::filesystem::remove_all(home, ec);
}

TEST_CASE("RuntimeStatus replaces non-finite streaming stats with finite JSON numbers",
          "[runtime-status]")
{
    const auto suffix = std::chrono::steady_clock::now().time_since_epoch().count();
    const std::filesystem::path home =
        std::filesystem::temp_directory_path() /
        ("openxr-runtime-status-finite-test-" + std::to_string(suffix));
    std::filesystem::create_directories(home);
    setenv("HOME", home.string().c_str(), 1);
    const std::filesystem::path statusPath = Config::Get().runtimeStatusPath;
    REQUIRE(statusPath.string().rfind(std::filesystem::temp_directory_path().string(), 0) == 0);

    const double nan = std::numeric_limits<double>::quiet_NaN();
    const double posInf = std::numeric_limits<double>::infinity();
    const double negInf = -std::numeric_limits<double>::infinity();

    RuntimeStatus::SetApplicationName("Finite JSON Test");
    RuntimeStatus::SetStreaming("wifi", "Quest 3");

    RuntimeStatus::StreamingStats stats = {};
    stats.sampleUnixMilliseconds = 1800000000123;
    stats.resolutionScale = nan;
    stats.dynamicResolutionMinScale = posInf;
    stats.serverPipelineLatencyMs = nan;
    stats.clientPipelineLatencyMs = posInf;
    stats.clientReceiveToSubmitMs = negInf;
    stats.clientDecodeMs = nan;
    stats.clientCompositorMs = posInf;
    stats.predictionHorizonMs = negInf;
    stats.displayedFrameAgeMs = nan;
    stats.encodeQueueAverageMs = nan;
    stats.encodeQueueP95Ms = posInf;
    stats.encodeGpuAverageMs = negInf;
    stats.encodeGpuP95Ms = 3.25;
    stats.encodeSubmitAverageMs = nan;
    stats.encodeSubmitP95Ms = posInf;
    stats.encodeCallbackAverageMs = negInf;
    stats.encodeCallbackP95Ms = nan;
    stats.encodeTotalAverageMs = posInf;
    stats.encodeTotalP95Ms = 8.5;
    RuntimeStatus::SetStreamingStats(stats);

    const std::string json = ReadFile(statusPath);
    CHECK(Contains(json, "\"resolution_scale\": 0"));
    CHECK(Contains(json, "\"dynamic_resolution_min_scale\": 0"));
    CHECK(Contains(json, "\"server_pipeline\": 0"));
    CHECK(Contains(json, "\"client_pipeline\": 0"));
    CHECK(Contains(json, "\"client_receive_to_submit\": 0"));
    CHECK(Contains(json, "\"client_decode\": 0"));
    CHECK(Contains(json, "\"client_compositor\": 0"));
    CHECK(Contains(json, "\"prediction_horizon\": 0"));
    CHECK(Contains(json, "\"displayed_frame_age\": 0"));
    CHECK(Contains(json, "\"queue_avg\": 0"));
    CHECK(Contains(json, "\"queue_p95\": 0"));
    CHECK(Contains(json, "\"gpu_avg\": 0"));
    CHECK(Contains(json, "\"gpu_p95\": 3.25"));
    CHECK(Contains(json, "\"submit_avg\": 0"));
    CHECK(Contains(json, "\"submit_p95\": 0"));
    CHECK(Contains(json, "\"callback_avg\": 0"));
    CHECK(Contains(json, "\"callback_p95\": 0"));
    CHECK(Contains(json, "\"total_avg\": 0"));
    CHECK(Contains(json, "\"total_p95\": 8.5"));

    std::string lowered = json;
    std::transform(lowered.begin(), lowered.end(), lowered.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    CHECK_FALSE(Contains(lowered, ": nan"));
    CHECK_FALSE(Contains(lowered, ": -nan"));
    CHECK_FALSE(Contains(lowered, ": inf"));
    CHECK_FALSE(Contains(lowered, ": -inf"));

    RuntimeStatus::SetIdle();
    std::error_code ec;
    std::filesystem::remove(statusPath, ec);
    std::filesystem::remove_all(home, ec);
}

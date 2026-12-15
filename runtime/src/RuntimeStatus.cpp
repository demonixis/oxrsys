// SPDX-License-Identifier: MPL-2.0

#include "RuntimeStatus.h"
#include "Config.h"
#include "RuntimePlatform.h"

#include <algorithm>
#include <chrono>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <sstream>

namespace
{

std::mutex& StatusMutex()
{
    static auto* mutex = new std::mutex();
    return *mutex;
}

std::string& ApplicationName()
{
    static auto* name = new std::string();
    return *name;
}

std::string& CurrentState()
{
    static auto* state = new std::string("idle");
    return *state;
}

std::string& CurrentTransport()
{
    static auto* transport = new std::string();
    return *transport;
}

std::string& CurrentClientName()
{
    static auto* clientName = new std::string();
    return *clientName;
}

RuntimeStatus::StreamingStats& CurrentStreamingStats()
{
    static auto* stats = new RuntimeStatus::StreamingStats();
    return *stats;
}

bool& HasStreamingStats()
{
    static auto* hasStats = new bool(false);
    return *hasStats;
}

struct ConnectionDiagnostics
{
    bool waitingForClient = false;
    std::string linkPhase;
    std::string lastRefusedClient;
    std::string lastDisconnectReason;
    std::string lastError;
    std::string localNetworkError;
    std::string peerToPeerLink = "off";
};

ConnectionDiagnostics& CurrentDiagnostics()
{
    static auto* diagnostics = new ConnectionDiagnostics();
    return *diagnostics;
}

std::string JsonEscape(const std::string& value)
{
    std::ostringstream output;
    for (unsigned char character : value)
    {
        switch (character)
        {
            case '"':
                output << "\\\"";
                break;
            case '\\':
                output << "\\\\";
                break;
            case '\b':
                output << "\\b";
                break;
            case '\f':
                output << "\\f";
                break;
            case '\n':
                output << "\\n";
                break;
            case '\r':
                output << "\\r";
                break;
            case '\t':
                output << "\\t";
                break;
            default:
                if (character < 0x20)
                {
                    output << "\\u";
                    output << "00";
                    const char* hex = "0123456789abcdef";
                    output << hex[(character >> 4) & 0x0f];
                    output << hex[character & 0x0f];
                }
                else
                {
                    output << static_cast<char>(character);
                }
                break;
        }
    }
    return output.str();
}

std::string DeviceTypeForClientName(std::string clientName)
{
    std::transform(clientName.begin(), clientName.end(), clientName.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });

    if (clientName.find("quest") != std::string::npos)
    {
        return "quest";
    }
    if (clientName.find("pico") != std::string::npos)
    {
        return "pico";
    }
    if (clientName.find("vision") != std::string::npos)
    {
        return "vision_pro";
    }
    if (clientName.find("simulator") != std::string::npos ||
        clientName.find("viewer") != std::string::npos)
    {
        return "simulator";
    }
    if (!clientName.empty())
    {
        return "unknown";
    }
    return "";
}

int64_t UnixTimeMilliseconds()
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}

double JsonFiniteDouble(double value)
{
    return std::isfinite(value) ? value : 0.0;
}

void WriteStreamingStats(std::ofstream& file, const RuntimeStatus::StreamingStats& stats)
{
    file << "  \"streaming_stats\": {\n";
    file << "    \"sample_unix_ms\": " << static_cast<long long>(stats.sampleUnixMilliseconds) << ",\n";
    file << "    \"refresh_rate_hz\": " << stats.refreshRateHz << ",\n";
    file << "    \"current_bitrate_mbps\": " << stats.currentBitrateMbps << ",\n";
    file << "    \"max_bitrate_mbps\": " << stats.maxBitrateMbps << ",\n";
    file << "    \"configured_bitrate_mbps\": " << stats.configuredBitrateMbps << ",\n";
    file << "    \"render_width\": " << stats.renderWidth << ",\n";
    file << "    \"render_height\": " << stats.renderHeight << ",\n";
    file << "    \"encoded_width\": " << stats.encodedWidth << ",\n";
    file << "    \"encoded_height\": " << stats.encodedHeight << ",\n";
    file << "    \"video_codec\": \"" << JsonEscape(stats.videoCodec) << "\",\n";
    file << "    \"encoder_preset\": \"" << JsonEscape(stats.encoderPreset) << "\",\n";
    file << "    \"encoder_10bit_active\": " << (stats.encoder10BitActive ? "true" : "false") << ",\n";
    file << "    \"foveated_encoding_preset\": \"" << JsonEscape(stats.foveatedEncodingPreset) << "\",\n";
    file << "    \"foveated_encoding_requested_preset\": \"" << JsonEscape(stats.foveatedEncodingRequestedPreset) << "\",\n";
    file << "    \"foveated_encoding_status\": \"" << JsonEscape(stats.foveatedEncodingStatus) << "\",\n";
    file << "    \"foveated_encoding_active\": " << (stats.foveatedEncodingActive ? "true" : "false") << ",\n";
    file << "    \"client_foveation_preset\": \"" << JsonEscape(stats.clientFoveationPreset) << "\",\n";
    file << "    \"client_upscaling\": " << (stats.clientUpscaling ? "true" : "false") << ",\n";
    file << "    \"client_reprojection_mode\": \"" << JsonEscape(stats.clientReprojectionMode) << "\",\n";
    file << "    \"abr_mode\": \"" << JsonEscape(stats.abrMode) << "\",\n";
    file << "    \"abr_state\": \"" << JsonEscape(stats.abrState) << "\",\n";
    file << "    \"abr_profile\": \"" << JsonEscape(stats.abrProfile) << "\",\n";
    file << "    \"resolution_scale\": " << JsonFiniteDouble(stats.resolutionScale) << ",\n";
    file << "    \"dynamic_resolution_min_scale\": " << JsonFiniteDouble(stats.dynamicResolutionMinScale) << ",\n";
    file << "    \"stream_reconfigure\": " << (stats.streamReconfigure ? "true" : "false") << ",\n";
    file << "    \"stream_config_sequence\": " << stats.streamConfigSequence << ",\n";
    file << "    \"passthrough_enabled\": " << (stats.passthroughEnabled ? "true" : "false") << ",\n";
    file << "    \"passthrough_supported\": " << (stats.passthroughSupported ? "true" : "false") << ",\n";
    file << "    \"passthrough_ready\": " << (stats.passthroughReady ? "true" : "false") << ",\n";
    file << "    \"occlusion_mode\": \"" << JsonEscape(stats.occlusionMode) << "\",\n";
    file << "    \"spatial_enabled\": " << (stats.spatialEnabled ? "true" : "false") << ",\n";
    file << "    \"headset_audio\": " << (stats.headsetAudio ? "true" : "false") << ",\n";
    file << "    \"latency_ms\": {\n";
    file << "      \"server_pipeline\": " << JsonFiniteDouble(stats.serverPipelineLatencyMs) << ",\n";
    file << "      \"client_pipeline\": " << JsonFiniteDouble(stats.clientPipelineLatencyMs) << ",\n";
    file << "      \"client_receive_to_submit\": " << JsonFiniteDouble(stats.clientReceiveToSubmitMs) << ",\n";
    file << "      \"client_decode\": " << JsonFiniteDouble(stats.clientDecodeMs) << ",\n";
    file << "      \"client_compositor\": " << JsonFiniteDouble(stats.clientCompositorMs) << ",\n";
    file << "      \"prediction_horizon\": " << JsonFiniteDouble(stats.predictionHorizonMs) << ",\n";
    file << "      \"displayed_frame_age\": " << JsonFiniteDouble(stats.displayedFrameAgeMs) << "\n";
    file << "    },\n";
    file << "    \"encode_ms\": {\n";
    file << "      \"queue_avg\": " << JsonFiniteDouble(stats.encodeQueueAverageMs) << ",\n";
    file << "      \"queue_p95\": " << JsonFiniteDouble(stats.encodeQueueP95Ms) << ",\n";
    file << "      \"gpu_avg\": " << JsonFiniteDouble(stats.encodeGpuAverageMs) << ",\n";
    file << "      \"gpu_p95\": " << JsonFiniteDouble(stats.encodeGpuP95Ms) << ",\n";
    file << "      \"submit_avg\": " << JsonFiniteDouble(stats.encodeSubmitAverageMs) << ",\n";
    file << "      \"submit_p95\": " << JsonFiniteDouble(stats.encodeSubmitP95Ms) << ",\n";
    file << "      \"callback_avg\": " << JsonFiniteDouble(stats.encodeCallbackAverageMs) << ",\n";
    file << "      \"callback_p95\": " << JsonFiniteDouble(stats.encodeCallbackP95Ms) << ",\n";
    file << "      \"total_avg\": " << JsonFiniteDouble(stats.encodeTotalAverageMs) << ",\n";
    file << "      \"total_p95\": " << JsonFiniteDouble(stats.encodeTotalP95Ms) << "\n";
    file << "    },\n";
    file << "    \"counters\": {\n";
    file << "      \"encoded_frames_total\": " << stats.encodedFramesTotal << ",\n";
    file << "      \"encoder_dropped_frames_total\": " << stats.encoderDroppedFramesTotal << ",\n";
    file << "      \"replaced_frames_delta\": " << stats.replacedFramesDelta << ",\n";
    file << "      \"keyframe_requests_delta\": " << stats.keyframeRequestsDelta << ",\n";
    file << "      \"pending_depth_max\": " << stats.pendingDepthMax << ",\n";
    file << "      \"video_send_queue_depth_max\": " << stats.videoSendQueueDepthMax << ",\n";
    file << "      \"video_send_dropped_frames_delta\": "
         << stats.videoSendDroppedFramesDelta << ",\n";
    file << "      \"video_tcp_send_failures_delta\": "
         << stats.videoTcpSendFailuresDelta << ",\n";
    file << "      \"video_udp_retransmitted_packets_delta\": "
         << stats.videoUdpRetransmittedPacketsDelta << ",\n";
    file << "      \"reprojected_frames_delta\": " << stats.reprojectedFramesDelta << ",\n";
    file << "      \"stale_frame_reuses_delta\": " << stats.staleFrameReusesDelta << ",\n";
    file << "      \"render_pose_fallbacks_delta\": " << stats.renderPoseFallbacksDelta << "\n";
    file << "    }\n";
    file << "  }\n";
}

void WriteStatusLocked(const std::string& state,
                       const std::string& transport,
                       const std::string& clientName)
{
    const Config& config = Config::Get();
    // The persistent Link Home process owns the headset and status file,
    // including while a launched game is shutting its OpenXR instance down.
    if (std::getenv("OXRSYS_LINK_HOME_CLIENT"))
        return;
    std::error_code ec;
    std::filesystem::create_directories(config.appSupportDir, ec);
    if (ec)
    {
        return;
    }

    const std::string deviceType = DeviceTypeForClientName(clientName);
    const std::string tempPath = config.runtimeStatusPath + ".tmp";

    std::ofstream file(tempPath, std::ios::trunc);
    if (!file.is_open())
    {
        return;
    }

    file << "{\n";
    file << "  \"state\": \"" << JsonEscape(state) << "\",\n";
    file << "  \"transport\": \"" << JsonEscape(transport) << "\",\n";
    file << "  \"device_type\": \"" << JsonEscape(deviceType) << "\",\n";
    file << "  \"client_name\": \"" << JsonEscape(clientName) << "\",\n";
    file << "  \"application_name\": \"" << JsonEscape(ApplicationName()) << "\",\n";
    file << "  \"process_id\": "
         << static_cast<long long>(oxrsys::runtime_platform::ProcessId()) << ",\n";
    const ConnectionDiagnostics& diagnostics = CurrentDiagnostics();
    if (!diagnostics.linkPhase.empty())
        file << "  \"link_phase\": \"" << JsonEscape(diagnostics.linkPhase) << "\",\n";
    file << "  \"waiting_for_client\": " << (diagnostics.waitingForClient ? "true" : "false")
         << ",\n";
    file << "  \"last_refused_client\": \"" << JsonEscape(diagnostics.lastRefusedClient) << "\",\n";
    file << "  \"last_disconnect_reason\": \"" << JsonEscape(diagnostics.lastDisconnectReason)
         << "\",\n";
    file << "  \"last_error\": \"" << JsonEscape(diagnostics.lastError) << "\",\n";
    file << "  \"local_network_error\": \"" << JsonEscape(diagnostics.localNetworkError)
         << "\",\n";
    file << "  \"peer_to_peer_link\": \"" << JsonEscape(diagnostics.peerToPeerLink) << "\",\n";
    file << "  \"updated_at_unix_ms\": " << UnixTimeMilliseconds();
    if (state == "streaming" && HasStreamingStats())
    {
        file << ",\n";
        WriteStreamingStats(file, CurrentStreamingStats());
    }
    else
    {
        file << "\n";
    }
    file << "}\n";
    file.close();

    if (file.fail())
    {
        std::filesystem::remove(tempPath, ec);
        return;
    }

    std::filesystem::rename(tempPath, config.runtimeStatusPath, ec);
    if (ec)
    {
        std::filesystem::remove(tempPath, ec);
    }
}

void WriteCurrentStatusLocked()
{
    WriteStatusLocked(CurrentState(), CurrentTransport(), CurrentClientName());
}

} // namespace

void RuntimeStatus::SetApplicationName(const std::string& applicationName)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    CurrentDiagnostics().linkPhase.clear();
    CurrentDiagnostics().waitingForClient = false;
    ApplicationName() = applicationName;
    CurrentState() = "idle";
    CurrentTransport().clear();
    CurrentClientName().clear();
    HasStreamingStats() = false;
    WriteStatusLocked("idle", "", "");
}

void RuntimeStatus::ClearApplicationName()
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    CurrentDiagnostics().linkPhase.clear();
    CurrentDiagnostics().waitingForClient = false;
    ApplicationName().clear();
    CurrentState() = "idle";
    CurrentTransport().clear();
    CurrentClientName().clear();
    HasStreamingStats() = false;
    WriteStatusLocked("idle", "", "");
}

void RuntimeStatus::SetIdle()
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    CurrentDiagnostics().linkPhase.clear();
    CurrentState() = "idle";
    CurrentTransport().clear();
    CurrentClientName().clear();
    HasStreamingStats() = false;
    WriteStatusLocked("idle", "", "");
}

void RuntimeStatus::SetStreaming(const std::string& transport, const std::string& clientName)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (transport != "link_usb")
        CurrentDiagnostics().linkPhase.clear();
    CurrentDiagnostics().waitingForClient = false;
    CurrentState() = "streaming";
    CurrentTransport() = transport;
    CurrentClientName() = clientName;
    HasStreamingStats() = false;
    WriteStatusLocked("streaming", transport, clientName);
}

void RuntimeStatus::SetStreamingStats(const StreamingStats& stats)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentState() != "streaming")
    {
        return;
    }

    CurrentStreamingStats() = stats;
    if (CurrentStreamingStats().sampleUnixMilliseconds == 0)
    {
        CurrentStreamingStats().sampleUnixMilliseconds = UnixTimeMilliseconds();
    }
    HasStreamingStats() = true;
    WriteStatusLocked("streaming", CurrentTransport(), CurrentClientName());
}

void RuntimeStatus::SetWaitingForClient(bool waiting)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().waitingForClient == waiting)
    {
        return;
    }
    CurrentDiagnostics().waitingForClient = waiting;
    WriteCurrentStatusLocked();
}

void RuntimeStatus::SetLinkPhase(const std::string& phase)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().linkPhase == phase)
        return;
    CurrentDiagnostics().linkPhase = phase;
    WriteCurrentStatusLocked();
}

void RuntimeStatus::SetLastRefusedClient(const std::string& client)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().lastRefusedClient == client)
    {
        return;
    }
    CurrentDiagnostics().lastRefusedClient = client;
    WriteCurrentStatusLocked();
}

void RuntimeStatus::SetLastDisconnectReason(const std::string& reason)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().lastDisconnectReason == reason)
    {
        return;
    }
    CurrentDiagnostics().lastDisconnectReason = reason;
    WriteCurrentStatusLocked();
}

void RuntimeStatus::SetLastError(const std::string& error)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().lastError == error)
    {
        return;
    }
    CurrentDiagnostics().lastError = error;
    WriteCurrentStatusLocked();
}

void RuntimeStatus::SetLocalNetworkError(const std::string& error)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().localNetworkError == error)
    {
        return;
    }
    CurrentDiagnostics().localNetworkError = error;
    WriteCurrentStatusLocked();
}

void RuntimeStatus::SetPeerToPeerLink(const std::string& link)
{
    std::lock_guard<std::mutex> lock(StatusMutex());
    if (CurrentDiagnostics().peerToPeerLink == link)
    {
        return;
    }
    CurrentDiagnostics().peerToPeerLink = link;
    WriteCurrentStatusLocked();
}

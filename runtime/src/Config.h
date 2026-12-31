// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <chrono>
#include <atomic>
#include <cstdio>
#include <filesystem>
#include <istream>
#include <mutex>
#include <string>
#include <thread>

struct ConfigValues
{
    bool runtimeEnabled = true;     // Allow this runtime to accept xrCreateInstance
    uint32_t bitrateMbps = 50;      // H.265 encoding bitrate in Mbps
    uint32_t fovDegrees = 100;      // Legacy fallback FOV when a client omits eyeFov
    uint32_t refreshRateHz = 72;    // Preferred headset refresh rate
    float resolutionScale = 0.75f;  // Encode resolution multiplier (0.25-1.0)
    float dynamicResolutionMinScale = 0.50f; // Lowest ABR full-mode encode scale (0.25-resolutionScale)
    std::string renderDevice = "quest3"; // Per-eye render resolution target: "quest1", "quest2", "quest3", "quest3s", "quest_pro", "pico4", "avp", "custom"
    uint32_t customRenderWidth = 1512;   // Custom per-eye render width when render_device = "custom" (512-4096, 8-px aligned)
    uint32_t customRenderHeight = 1680;  // Custom per-eye render height when render_device = "custom" (512-4096, 8-px aligned)
    uint32_t keyframeIntervalSec = 2; // Seconds between forced keyframes
    std::string videoCodec = "h265"; // "h265", "h264", "auto"
    std::string encoderPreset = "balanced"; // "quality", "balanced", "speed"
    bool encoder10Bit = false;      // Encode HEVC Main10 for capable H.265 clients
    // send_pacing_ms: spread each encoded frame's UDP packets evenly over this many ms instead
    // of handing them to the socket as one burst (an AP queue under contention drops a burst's
    // tail, and the XOR FEC cannot repair consecutive losses). Capped at 0.8 of the frame period;
    // the rest of a frame goes at once if a newer frame is waiting. 0 = burst (the old behaviour).
    float sendPacingMs = 0.0f;
    // send_pacing_keyframe_ms: the window for frames that carry a keyframe (up to ~300 kB).
    // 0 = twice send_pacing_ms. Same cap.
    float sendPacingKeyframeMs = 0.0f;
    // pacing_thread: "default" | "realtime". realtime gives each thread that calls xrWaitFrame a
    // Mach time-constraint policy (period = one frame, computation = a third of it, constraint =
    // half of it), so its sleep to the frame deadline wakes on time instead of up to several ms
    // late. Set again when the frame period changes; the thread's previous policy comes back when
    // the session ends or the key is switched off. Anything else reads as "default".
    std::string pacingThread = "default";

    // Out-of-process native-arm64 hardware encoder helper. When the runtime
    // dylib is loaded by an x86_64/Rosetta host it cannot reach VideoToolbox's
    // hardware HEVC encoder; the runtime then spawns a native-arm64 helper that
    // can, sharing the compose IOSurfaces zero-copy, and falls back to the
    // in-process encoder if anything about that fails.
    //   "auto"  (default) use the helper only when this process is refused a
    //           hardware encoder for the negotiated codec
    //   "true"  always use the helper (debugging)
    //   "false" never use the helper (debugging)
    std::string encoderHelperMode = "auto";
    std::string encoderHelperPath; // empty = sibling of the runtime dylib
    bool linkEmulation = false; // Wired Quest Link uses its own USB interface.
    std::string streamingTransport = "wifi"; // "wifi", "usb_adb", "usb_ncm"
    // wifi_peer_to_peer: with transport "wifi", advertise a Bonjour
    // _oxrsys-p2p._udp service that accepts a direct Wi-Fi peer-to-peer (AWDL) link and relays it
    // to the Wi-Fi server over loopback (see PeerToPeerBridge.h).
    bool wifiPeerToPeer = false;
    std::string foveatedEncodingPreset = "off"; // "off", "light", "medium", "medium_plus", "high"
    std::string clientFoveationPreset = "auto"; // "auto", "off", "light", "medium", "high"
    bool clientUpscaling = false;    // Enable Quest shader upscaling
    float clientSharpening = 0.0f;   // Headset contrast-adaptive sharpen strength (0.0-1.0); 0 = off
    std::string clientReprojectionMode = "pose"; // "off", "pose", "pose_warp"
    std::string abrMode = "bitrate"; // "off", "bitrate", "full"
    bool passthroughEnabled = true;  // Keep headset passthrough available for streaming
    bool appAlphaBlendPassthrough = true; // Expose OpenXR alpha-blend environment modes when passthrough is enabled
    std::string occlusionMode = "off"; // "off", "scene_mesh", "environment_depth"
    bool headsetAudio = false;       // Stream server audio to the headset

    bool spatialEnabled = false;
    bool spatialAnchors = false;
    bool spatialScene = false;
    bool spatialPersistence = false;

    // Manual calibration for the STAGE (standing/roomscale) floor. Added to the
    // head height a game sees in STAGE and LOCAL_FLOOR spaces. 0 = trust the
    // client's floor-relative pose unchanged. Positive raises the player (taller);
    // negative lowers them (shorter). Use this when the headset's guardian floor
    // is miscalibrated so a standing player stands at the wrong height in-game.
    float stageHeightOffsetM = 0.0f;

    bool fileLogging = true;        // Write logs to oxrsys-runtime.log
    bool questLogcat = false;       // Capture Quest logcat to oxrsys-headset.log
};

ConfigValues ParseConfigToml(std::istream& input, const ConfigValues& defaults = {});

// Per-eye render resolution for the configured `render_device`, advertised to the app.
void RenderBaseEyeResolution(const ConfigValues& values, uint32_t& width, uint32_t& height);
void RenderBaseEyeResolution(uint32_t& width, uint32_t& height);

/**
 * Runtime configuration loaded from
 * ~/Library/Application Support/OXRSys on macOS
 * with a fallback to the library-local config file.
 *
 * Singleton initialized once on first access. Configures spdlog sinks
 * (console + optional rotating file) and optionally captures Quest logcat.
 *
 * Dynamic fields are reloaded opportunistically when the config file changes.
 * Logging sink changes still require a restart.
 */
class Config
{
public:
    static Config& Get();

    ConfigValues GetValues();
    void RefreshIfNeeded();

    // Resolved paths
    std::string appSupportDir;      // Platform config directory
    std::string dylibDir;           // Directory containing the runtime library
    std::string configFilePath;     // Resolved config file path
    std::string logFilePath;        // Full path to oxrsys-runtime.log
    std::string questLogFilePath;   // Full path to oxrsys-headset.log
    std::string runtimeStatusPath;  // Full path to runtime_status.json

    void Shutdown();

private:
    Config();
    ~Config();

    Config(const Config&) = delete;
    Config& operator=(const Config&) = delete;

    void DetectDylibDir();
    void LoadConfigFile();
    void SetupLogging();
    bool ResolveConfigFilePath(std::string& resolvedPath, bool& fileExists) const;
    bool ReloadIfChangedLocked(bool force);
    void StartLogcatCapture();
    void StopLogcatCapture();

    mutable std::mutex mutex_;
    ConfigValues values_;
    std::filesystem::file_time_type lastConfigWriteTime_ = {};
    bool hasConfigFile_ = false;
    bool hasKnownWriteTime_ = false;
    std::chrono::steady_clock::time_point lastReloadCheck_ = std::chrono::steady_clock::time_point::min();
    FILE* logcatPipe_ = nullptr;
    FILE* logcatFile_ = nullptr;
    std::atomic_bool logcatRunning_{false};
    std::thread logcatThread_;
    int logcatPid_ = -1;
};

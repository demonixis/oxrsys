// SPDX-License-Identifier: MPL-2.0

#include "Config.h"
#include "RuntimePlatform.h"

#include <Protocol.h>

#include <spdlog/spdlog.h>
#include <spdlog/sinks/stdout_color_sinks.h>
#include <spdlog/sinks/rotating_file_sink.h>
#include <chrono>
#include <fstream>
#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <limits>
#include <thread>

#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

namespace
{

std::string ResolveAdbExecutable()
{
    auto executableFile = [](const std::string& path) {
        return !path.empty() && access(path.c_str(), X_OK) == 0;
    };

    if (const char* overridePath = std::getenv("OXRSYS_ADB_PATH");
        overridePath != nullptr && executableFile(overridePath))
    {
        return overridePath;
    }

    for (const char* envName : {"ANDROID_HOME", "ANDROID_SDK_ROOT"})
    {
        const char* sdkRoot = std::getenv(envName);
        if (sdkRoot == nullptr || *sdkRoot == '\0')
        {
            continue;
        }
        std::filesystem::path adbPath = std::filesystem::path(sdkRoot) / "platform-tools" / "adb";
        if (executableFile(adbPath.string()))
        {
            return adbPath.string();
        }
    }

    for (const char* adbPath : {
             "/opt/homebrew/bin/adb",
             "/usr/local/bin/adb",
             "/Applications/Android Studio.app/Contents/platform-tools/adb",
         })
    {
        if (executableFile(adbPath))
        {
            return adbPath;
        }
    }

    if (const char* pathEnv = std::getenv("PATH"))
    {
        std::string pathList = pathEnv;
        size_t start = 0;
        while (start <= pathList.size())
        {
            size_t end = pathList.find(':', start);
            if (end == std::string::npos)
            {
                end = pathList.size();
            }
            std::filesystem::path adbPath =
                std::filesystem::path(pathList.substr(start, end - start)) / "adb";
            if (executableFile(adbPath.string()))
            {
                return adbPath.string();
            }
            start = end + 1;
        }
    }

    return "";
}

void WaitForLogcatProcessExit(int pid)
{
    if (pid <= 0)
    {
        return;
    }

    for (int attempt = 0; attempt < 20; ++attempt)
    {
        int status = 0;
        const pid_t result = waitpid(static_cast<pid_t>(pid), &status, WNOHANG);
        if (result == static_cast<pid_t>(pid) || result == -1)
        {
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }

    kill(static_cast<pid_t>(pid), SIGKILL);
    int status = 0;
    waitpid(static_cast<pid_t>(pid), &status, 0);
}

bool WaitForProcessExit(pid_t pid, std::chrono::milliseconds timeout, int* status)
{
    const auto deadline = std::chrono::steady_clock::now() + timeout;
    while (std::chrono::steady_clock::now() < deadline)
    {
        const pid_t result = waitpid(pid, status, WNOHANG);
        if (result == pid)
        {
            return true;
        }
        if (result == -1)
        {
            return false;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }
    return false;
}

void TerminateProcessGroup(pid_t pid)
{
    if (pid <= 0)
    {
        return;
    }
    kill(-pid, SIGTERM);
    kill(pid, SIGTERM);
    int status = 0;
    if (!WaitForProcessExit(pid, std::chrono::milliseconds(500), &status))
    {
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
        waitpid(pid, &status, 0);
    }
}

// fork() for a child that only execs. Every signal stays blocked across the fork, and the child puts each caught signal
// back to its default action before unblocking, so a signal that lands between fork and exec cannot run the parent's
// handlers (a test runner's, an engine's crash reporter) in a child whose fork-time state is not yet safe to use.
// Ignored signals stay ignored, as exec would leave them.
pid_t ForkForExec()
{
    sigset_t all;
    sigset_t old;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &old);
    const pid_t pid = fork();
    if (pid == 0)
    {
        struct sigaction dfl = {};
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        for (int sig = 1; sig < NSIG; ++sig)
        {
            struct sigaction current = {};
            if (sig == SIGKILL || sig == SIGSTOP || sigaction(sig, nullptr, &current) != 0)
            {
                continue;
            }
            const bool caught = (current.sa_flags & SA_SIGINFO) != 0 ||
                                (current.sa_handler != SIG_DFL && current.sa_handler != SIG_IGN);
            if (caught)
            {
                sigaction(sig, &dfl, nullptr);
            }
        }
    }
    pthread_sigmask(SIG_SETMASK, &old, nullptr);
    return pid;
}

bool RunAdbLogcatClear(const std::string& adbPath, std::chrono::milliseconds timeout)
{
    const pid_t pid = ForkForExec();
    if (pid < 0)
    {
        return false;
    }

    if (pid == 0)
    {
        setpgid(0, 0);

        const int nullFd = open("/dev/null", O_RDWR);
        if (nullFd >= 0)
        {
            dup2(nullFd, STDIN_FILENO);
            dup2(nullFd, STDOUT_FILENO);
            dup2(nullFd, STDERR_FILENO);
            close(nullFd);
        }

        execl(adbPath.c_str(),
              adbPath.c_str(),
              "logcat",
              "-c",
              static_cast<char*>(nullptr));
        _exit(127);
    }

    setpgid(pid, pid);
    int status = 0;
    if (!WaitForProcessExit(pid, timeout, &status))
    {
        TerminateProcessGroup(pid);
        return false;
    }

    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

} // namespace

Config& Config::Get()
{
    static Config instance;
    return instance;
}

Config::Config()
{
    DetectDylibDir();
    LoadConfigFile();
    SetupLogging();

    if (values_.questLogcat)
    {
        StartLogcatCapture();
    }
}

Config::~Config()
{
    Shutdown();
}

void Config::Shutdown()
{
    StopLogcatCapture();
}

// ─── Dylib directory detection ───────────────────────────────────────────────

void Config::DetectDylibDir()
{
    dylibDir = oxrsys::runtime_platform::ModuleDirectory(
        reinterpret_cast<const void*>(&Config::Get));
    appSupportDir = oxrsys::runtime_platform::ConfigRoot();
    std::string stateDir = oxrsys::runtime_platform::StateRoot();
    if (appSupportDir.empty())
    {
        appSupportDir = dylibDir;
    }
    if (stateDir.empty())
    {
        stateDir = appSupportDir;
    }

    configFilePath = appSupportDir + "/oxrsys-runtime.toml";
    logFilePath = stateDir + "/oxrsys-runtime.log";
    questLogFilePath = stateDir + "/oxrsys-headset.log";
    runtimeStatusPath = stateDir + "/runtime_status.json";
}

// ─── Config file parsing ─────────────────────────────────────────────────────

static std::string Trim(const std::string& s)
{
    auto start = s.find_first_not_of(" \t\r\n");
    if (start == std::string::npos)
    {
        return "";
    }
    auto end = s.find_last_not_of(" \t\r\n");
    return s.substr(start, end - start + 1);
}

static bool ParseBool(const std::string& value)
{
    std::string lower = value;
    std::transform(lower.begin(), lower.end(), lower.begin(), ::tolower);
    return lower == "true" || lower == "1" || lower == "yes";
}

static bool ParseInteger(const std::string& value, int& val)
{
    const std::string number = Trim(value.substr(0, value.find('#')));
    char* end = nullptr;
    errno = 0;
    const long parsed = std::strtol(number.c_str(), &end, 10);
    if (errno != 0 || end == number.c_str() || end != number.c_str() + number.size() ||
        parsed < std::numeric_limits<int>::min() || parsed > std::numeric_limits<int>::max())
    {
        return false;
    }
    val = static_cast<int>(parsed);
    return true;
}

static bool ParseFloat(const std::string& value, float& val)
{
    const std::string number = Trim(value.substr(0, value.find('#')));
    char* end = nullptr;
    errno = 0;
    const float parsed = std::strtof(number.c_str(), &end);
    if (errno != 0 || end == number.c_str() || end != number.c_str() + number.size() ||
        !std::isfinite(parsed))
    {
        return false;
    }
    val = parsed;
    return true;
}

static bool IsSupportedRefreshRate(uint32_t value)
{
    return value == 60 || value == 72 || value == 80 || value == 90 || value == 120;
}

static constexpr int kMinCustomRenderDimension = 512;
static constexpr int kMaxCustomRenderDimension = 4096;

static uint32_t NormalizeCustomRenderDimension(int value)
{
    const int clamped = std::clamp(value, kMinCustomRenderDimension, kMaxCustomRenderDimension);
    return static_cast<uint32_t>(((clamped + 4) / 8) * 8);
}

static uint32_t NormalizeCustomRenderDimension(uint32_t value)
{
    const uint32_t clamped = std::clamp<uint32_t>(
        value,
        static_cast<uint32_t>(kMinCustomRenderDimension),
        static_cast<uint32_t>(kMaxCustomRenderDimension));
    return ((clamped + 4u) / 8u) * 8u;
}

static bool IsValidRenderDevice(const std::string& value)
{
    return value == "quest1" || value == "quest2" || value == "quest3" ||
           value == "quest3s" || value == "quest_pro" || value == "pico4" ||
           value == "avp" || value == "custom";
}

static bool IsValidStreamingTransport(const std::string& value)
{
    return value == "wifi" || value == "usb_adb" || value == "usb_ncm";
}

static std::string ParseString(std::string value)
{
    value = Trim(value);
    if (value.size() >= 2 && value.front() == '"' && value.back() == '"')
    {
        return value.substr(1, value.size() - 2);
    }
    return value;
}

ConfigValues ParseConfigToml(std::istream& input, const ConfigValues& defaults)
{
    ConfigValues values = defaults;
    std::string line;
    bool hasExplicitPassthroughEnabled = false;
    bool hasExplicitAppAlphaBlendPassthrough = false;
    bool hasLegacyMixedRealityMode = false;
    bool legacyPassthroughEnabled = false;
    bool legacyAppAlphaBlendPassthrough = false;
    bool inStreaming = false;
    while (std::getline(input, line))
    {
        line = Trim(line);

        if (line.empty() || line[0] == '#')
        {
            continue;
        }
        if (line[0] == '[')
        {
            inStreaming = Trim(line.substr(0, line.find('#'))) == "[streaming]";
            continue;
        }

        auto eq = line.find('=');
        if (eq == std::string::npos)
        {
            continue;
        }

        std::string key = Trim(line.substr(0, eq));
        std::string value = Trim(line.substr(eq + 1));

        if (key == "runtime_enabled")
        {
            values.runtimeEnabled = ParseBool(value);
        }
        else if (key == "file_logging")
        {
            values.fileLogging = ParseBool(value);
        }
        else if (key == "quest_logcat")
        {
            values.questLogcat = ParseBool(value);
        }
        else if (key == "bitrate_mbps")
        {
            int val;
            if (ParseInteger(value, val) && val >= static_cast<int>(oxr::protocol::STREAMING_MIN_BITRATE_MBPS) &&
                val <= static_cast<int>(oxr::protocol::STREAMING_MAX_BITRATE_MBPS))
            {
                values.bitrateMbps = val;
            }
        }
        else if (key == "fov_degrees")
        {
            int val;
            if (ParseInteger(value, val) && val >= 60 && val <= 150)
            {
                values.fovDegrees = val;
            }
        }
        else if (key == "refresh_rate_hz")
        {
            int val;
            if (ParseInteger(value, val) && val > 0 && IsSupportedRefreshRate(static_cast<uint32_t>(val)))
            {
                values.refreshRateHz = static_cast<uint32_t>(val);
            }
        }
        else if (key == "resolution_scale")
        {
            float val;
            if (ParseFloat(value, val) && val >= 0.25f && val <= 1.0f)
            {
                values.resolutionScale = val;
            }
        }
        else if (key == "dynamic_resolution_min_scale")
        {
            float val;
            if (ParseFloat(value, val) && val >= 0.25f && val <= 1.0f)
            {
                values.dynamicResolutionMinScale = val;
            }
        }
        else if (key == "render_device")
        {
            value = ParseString(value);
            if (IsValidRenderDevice(value))
            {
                values.renderDevice = value;
            }
        }
        else if (key == "custom_render_width")
        {
            int val;
            if (ParseInteger(value, val))
            {
                values.customRenderWidth = NormalizeCustomRenderDimension(val);
            }
        }
        else if (key == "custom_render_height")
        {
            int val;
            if (ParseInteger(value, val))
            {
                values.customRenderHeight = NormalizeCustomRenderDimension(val);
            }
        }
        else if (key == "stage_height_offset_m")
        {
            float val;
            if (ParseFloat(value, val) && val >= -1.0f && val <= 1.0f)
            {
                values.stageHeightOffsetM = val;
            }
        }
        else if (key == "keyframe_interval_sec")
        {
            int val;
            if (ParseInteger(value, val) && val >= 1 && val <= 10)
            {
                values.keyframeIntervalSec = val;
            }
        }
        else if (key == "video_codec")
        {
            value = ParseString(value);
            if (value == "h265" || value == "h264" || value == "auto")
            {
                values.videoCodec = value;
            }
        }
        else if (key == "encoder_preset")
        {
            value = ParseString(value);
            if (value == "quality" || value == "balanced" || value == "speed")
            {
                values.encoderPreset = value;
            }
        }
        else if (key == "encoder_10bit")
        {
            values.encoder10Bit = ParseBool(value);
        }
        else if (key == "send_pacing_ms")
        {
            float val;
            if (ParseFloat(value, val))
            {
                values.sendPacingMs = std::clamp(val, 0.0f, 10.0f);
            }
        }
        else if (key == "send_pacing_keyframe_ms")
        {
            float val;
            if (ParseFloat(value, val))
            {
                values.sendPacingKeyframeMs = std::clamp(val, 0.0f, 20.0f);
            }
        }
        else if (key == "pacing_thread")
        {
            value = ParseString(value);
            values.pacingThread = value == "realtime" ? value : "default";
        }
        else if (key == "encoder_helper")
        {
            // Tri-state: "auto" (decide from the measured hardware-encoder
            // availability), or an explicit true/false override. Anything
            // unrecognised keeps the current value rather than silently
            // flipping the policy on a typo.
            value = ParseString(value);
            std::string lowered = value;
            std::transform(lowered.begin(), lowered.end(), lowered.begin(), ::tolower);
            if (lowered == "auto" || lowered == "true" || lowered == "false" ||
                lowered == "yes" || lowered == "no" || lowered == "on" || lowered == "off" ||
                lowered == "1" || lowered == "0")
            {
                values.encoderHelperMode = lowered;
            }
        }
        else if (key == "encoder_helper_path")
        {
            values.encoderHelperPath = ParseString(value);
        }
        else if (inStreaming && key == "protocol")
        {
            values.linkEmulation = ParseString(value.substr(0, value.find('#'))) == "link_emulation";
        }
        else if (key == "transport")
        {
            value = ParseString(value);
            if (IsValidStreamingTransport(value))
            {
                values.streamingTransport = value;
            }
        }
        else if (key == "wifi_peer_to_peer")
        {
            values.wifiPeerToPeer = ParseBool(value);
        }
        else if (key == "foveated_encoding_preset")
        {
            value = ParseString(value);
            if (value == "off" || value == "light" || value == "medium" ||
                value == "medium_plus" || value == "high")
            {
                values.foveatedEncodingPreset = value;
            }
        }
        else if (key == "client_foveation_preset")
        {
            value = ParseString(value);
            if (value == "auto" || value == "off" || value == "light" ||
                value == "medium" || value == "high")
            {
                values.clientFoveationPreset = value;
            }
        }
        else if (key == "client_upscaling")
        {
            values.clientUpscaling = ParseBool(value);
        }
        else if (key == "client_sharpening")
        {
            float val;
            if (ParseFloat(value, val) && val >= 0.0f && val <= 1.0f)
            {
                values.clientSharpening = val;
            }
        }
        else if (key == "client_reprojection")
        {
            value = ParseString(value);
            if (value == "off" || value == "pose" || value == "pose_warp")
            {
                values.clientReprojectionMode = value;
            }
        }
        else if (key == "abr_mode")
        {
            value = ParseString(value);
            if (value == "off" || value == "bitrate" || value == "full")
            {
                values.abrMode = value;
            }
        }
        else if (key == "passthrough_enabled")
        {
            values.passthroughEnabled = ParseBool(value);
            hasExplicitPassthroughEnabled = true;
        }
        else if (key == "app_alpha_blend_passthrough")
        {
            values.appAlphaBlendPassthrough = ParseBool(value);
            hasExplicitAppAlphaBlendPassthrough = true;
        }
        else if (key == "mixed_reality_mode")
        {
            value = ParseString(value);
            if (value == "off" || value == "passthrough" || value == "alpha")
            {
                hasLegacyMixedRealityMode = true;
                legacyPassthroughEnabled = value != "off";
                legacyAppAlphaBlendPassthrough = value == "alpha";
            }
        }
        else if (key == "occlusion_mode")
        {
            value = ParseString(value);
            if (value == "off" || value == "scene_mesh" || value == "environment_depth")
            {
                values.occlusionMode = value;
            }
        }
        else if (key == "headset_audio")
        {
            values.headsetAudio = ParseBool(value);
        }
        else if (key == "enabled")
        {
            values.spatialEnabled = ParseBool(value);
        }
        else if (key == "anchors")
        {
            values.spatialAnchors = ParseBool(value);
        }
        else if (key == "scene")
        {
            values.spatialScene = ParseBool(value);
        }
        else if (key == "persistence")
        {
            values.spatialPersistence = ParseBool(value);
        }
    }

    if (hasLegacyMixedRealityMode && !hasExplicitPassthroughEnabled)
    {
        values.passthroughEnabled = legacyPassthroughEnabled;
    }
    if (hasLegacyMixedRealityMode && !hasExplicitAppAlphaBlendPassthrough)
    {
        values.appAlphaBlendPassthrough = legacyAppAlphaBlendPassthrough;
    }

    if (!IsValidRenderDevice(values.renderDevice))
    {
        values.renderDevice = "quest3";
    }
    if (!IsValidStreamingTransport(values.streamingTransport))
    {
        values.streamingTransport = "wifi";
    }
    if (values.linkEmulation)
    {
        // Keep the user's OXRSys settings on disk. A Link session never uses
        // ADB or the Android client's packed-alpha compositor.
        values.questLogcat = false;
        values.passthroughEnabled = false;
        values.appAlphaBlendPassthrough = false;
    }
    values.customRenderWidth = NormalizeCustomRenderDimension(values.customRenderWidth);
    values.customRenderHeight = NormalizeCustomRenderDimension(values.customRenderHeight);
    values.resolutionScale = std::clamp(values.resolutionScale, 0.25f, 1.0f);
    values.dynamicResolutionMinScale =
        std::clamp(values.dynamicResolutionMinScale, 0.25f, values.resolutionScale);

    return values;
}

bool Config::ResolveConfigFilePath(std::string& resolvedPath, bool& fileExists) const
{
    if (const char* configFile = std::getenv("OXRSYS_CONFIG_FILE"); configFile != nullptr && configFile[0] != '\0')
    {
        resolvedPath = configFile;
        fileExists = std::filesystem::exists(resolvedPath);
        return true;
    }
    const std::string preferredConfigPath = appSupportDir + "/oxrsys-runtime.toml";
    const std::string legacyConfigPath = dylibDir + "/oxrsys-runtime.toml";
    std::error_code ec;
    if (std::filesystem::exists(preferredConfigPath, ec) && !ec)
    {
        resolvedPath = preferredConfigPath;
        fileExists = true;
        return true;
    }
    ec.clear();
    if (std::filesystem::exists(legacyConfigPath, ec) && !ec)
    {
        resolvedPath = legacyConfigPath;
        fileExists = true;
        return true;
    }

    resolvedPath = preferredConfigPath;
    fileExists = false;
    return true;
}

void Config::LoadConfigFile()
{
    std::lock_guard<std::mutex> lock(mutex_);
    ReloadIfChangedLocked(true);
}

bool Config::ReloadIfChangedLocked(bool force)
{
    std::string resolvedPath;
    bool fileExists = false;
    ResolveConfigFilePath(resolvedPath, fileExists);

    std::filesystem::file_time_type writeTime = {};
    bool hasWriteTime = false;
    if (fileExists)
    {
        std::error_code ec;
        writeTime = std::filesystem::last_write_time(resolvedPath, ec);
        hasWriteTime = !ec;
    }

    const bool pathChanged = resolvedPath != configFilePath;
    const bool existenceChanged = fileExists != hasConfigFile_;
    const bool writeTimeChanged = fileExists &&
        (!hasKnownWriteTime_ || !hasWriteTime || writeTime != lastConfigWriteTime_);
    if (!force && !pathChanged && !existenceChanged && !writeTimeChanged)
    {
        return false;
    }

    ConfigValues oldValues = values_;
    ConfigValues newValues;
    if (fileExists)
    {
        std::ifstream file(resolvedPath);
        if (file.is_open())
        {
            newValues = ParseConfigToml(file);
        }
    }

    values_ = newValues;
    configFilePath = resolvedPath;
    hasConfigFile_ = fileExists;
    hasKnownWriteTime_ = fileExists && hasWriteTime;
    if (hasKnownWriteTime_)
    {
        lastConfigWriteTime_ = writeTime;
    }

    if (!force && oldValues.questLogcat != newValues.questLogcat)
    {
        if (newValues.questLogcat)
        {
            StartLogcatCapture();
        }
        else
        {
            StopLogcatCapture();
        }
    }

    if (!force)
    {
        uint32_t baseEyeWidth = 0;
        uint32_t baseEyeHeight = 0;
        RenderBaseEyeResolution(newValues, baseEyeWidth, baseEyeHeight);
        spdlog::info(
            "OXRSys: Reloaded config from {} (runtime_enabled={} bitrate={}Mbps fov={} refresh={}Hz res_scale={:.2f} render_device={} base_eye={}x{} dyn_min={:.2f} keyframe={}s codec={} preset={} transport={} wifi_peer_to_peer={} ffe={} client_ffr={} upscaling={} sharpen={:.2f} reprojection={} abr={} passthrough={} app_alpha_blend={} occlusion={} spatial={}/{}/{}/{} audio={} quest_logcat={})",
            configFilePath,
            newValues.runtimeEnabled,
            newValues.bitrateMbps,
            newValues.fovDegrees,
            newValues.refreshRateHz,
            newValues.resolutionScale,
            newValues.renderDevice,
            baseEyeWidth,
            baseEyeHeight,
            newValues.dynamicResolutionMinScale,
            newValues.keyframeIntervalSec,
            newValues.videoCodec,
            newValues.encoderPreset,
            newValues.streamingTransport,
            newValues.wifiPeerToPeer,
            newValues.foveatedEncodingPreset,
            newValues.clientFoveationPreset,
            newValues.clientUpscaling,
            newValues.clientSharpening,
            newValues.clientReprojectionMode,
            newValues.abrMode,
            newValues.passthroughEnabled,
            newValues.appAlphaBlendPassthrough,
            newValues.occlusionMode,
            newValues.spatialEnabled,
            newValues.spatialAnchors,
            newValues.spatialScene,
            newValues.spatialPersistence,
            newValues.headsetAudio,
            newValues.questLogcat);
    }

    return true;
}

void Config::RefreshIfNeeded()
{
    std::lock_guard<std::mutex> lock(mutex_);
    auto now = std::chrono::steady_clock::now();
    if (lastReloadCheck_ != std::chrono::steady_clock::time_point::min() &&
        now - lastReloadCheck_ < std::chrono::milliseconds(250))
    {
        return;
    }
    lastReloadCheck_ = now;
    ReloadIfChangedLocked(false);
}

namespace
{
struct EyeResolution
{
    uint32_t width;
    uint32_t height;
};

// Per-eye base render resolution for each supported target headset. The render scale is applied
// on top of this; the device choice sets the resolution, the scale sets how much of it we stream.
EyeResolution DeviceBaseEyeResolution(const ConfigValues& values)
{
    const std::string& device = values.renderDevice;
    if (device == "quest1")
    {
        return {1440, 1600};
    }
    if (device == "quest2" || device == "quest3s")
    {
        return {1440, 1584};
    }
    if (device == "quest_pro")
    {
        return {1800, 1920};
    }
    if (device == "pico4")
    {
        return {1512, 1512};
    }
    if (device == "avp")
    {
        return {3024, 3360};
    }
    if (device == "custom")
    {
        return {
            NormalizeCustomRenderDimension(values.customRenderWidth),
            NormalizeCustomRenderDimension(values.customRenderHeight),
        };
    }
    // "quest3" and any unknown value fall back to the default base.
    return {1512, 1680};
}
} // namespace

void RenderBaseEyeResolution(const ConfigValues& values, uint32_t& width, uint32_t& height)
{
    const EyeResolution base = DeviceBaseEyeResolution(values);
    width = base.width;
    height = base.height;
}

void RenderBaseEyeResolution(uint32_t& width, uint32_t& height)
{
    RenderBaseEyeResolution(Config::Get().GetValues(), width, height);
}

ConfigValues Config::GetValues()
{
    RefreshIfNeeded();
    std::lock_guard<std::mutex> lock(mutex_);
    return values_;
}

// ─── Logging setup ───────────────────────────────────────────────────────────

void Config::SetupLogging()
{
    std::vector<spdlog::sink_ptr> sinks;

    // Console sink (stderr) — always active
    auto consoleSink = std::make_shared<spdlog::sinks::stderr_color_sink_mt>();
    consoleSink->set_level(spdlog::level::info);
    sinks.push_back(consoleSink);

    // File sink — optional, rotating 5MB with 2 backups
    if (values_.fileLogging)
    {
        std::error_code ec;
        const std::filesystem::path logDir = std::filesystem::path(logFilePath).parent_path();
        if (!logDir.empty())
        {
            std::filesystem::create_directories(logDir, ec);
        }
        if (ec)
        {
            fprintf(stderr, "OXRSys: Failed to create log directory %s: %s\n",
                    logDir.c_str(), ec.message().c_str());
        }
        else
        {
            try
            {
                auto fileSink = std::make_shared<spdlog::sinks::rotating_file_sink_mt>(
                    logFilePath, 5 * 1024 * 1024, 2);
                fileSink->set_level(spdlog::level::debug);
                sinks.push_back(fileSink);
            }
            catch (const spdlog::spdlog_ex& ex)
            {
                // Can't log yet, just skip file logging
                fprintf(stderr, "OXRSys: Failed to create log file %s: %s\n",
                        logFilePath.c_str(), ex.what());
            }
        }
    }

    // Create the default logger with all sinks
    auto logger = std::make_shared<spdlog::logger>("", sinks.begin(), sinks.end());
    logger->set_level(spdlog::level::debug);
    logger->set_pattern("[%Y-%m-%d %H:%M:%S.%e] [%l] %v");
    spdlog::set_default_logger(logger);
    spdlog::flush_every(std::chrono::seconds(1));

    uint32_t baseEyeWidth = 0;
    uint32_t baseEyeHeight = 0;
    RenderBaseEyeResolution(values_, baseEyeWidth, baseEyeHeight);
    spdlog::info("OXRSys Runtime starting (config from {})", configFilePath);
    spdlog::info("  runtime_enabled={} file_logging={} quest_logcat={}",
                  values_.runtimeEnabled, values_.fileLogging, values_.questLogcat);
    spdlog::info("  render_device={} base_eye={}x{} bitrate={}Mbps fov={}° refresh={}Hz res_scale={:.2f} dyn_min={:.2f} keyframe={}s preset={} transport={} wifi_peer_to_peer={} ffe={} client_ffr={} upscaling={} sharpen={:.2f} reprojection={} abr={} passthrough={} app_alpha_blend={} occlusion={} spatial={}/{}/{}/{} audio={}",
                  values_.renderDevice, baseEyeWidth, baseEyeHeight,
                  values_.bitrateMbps, values_.fovDegrees, values_.refreshRateHz,
                  values_.resolutionScale, values_.dynamicResolutionMinScale,
                  values_.keyframeIntervalSec,
                  values_.encoderPreset, values_.streamingTransport,
                  values_.wifiPeerToPeer,
                  values_.foveatedEncodingPreset, values_.clientFoveationPreset,
                  values_.clientUpscaling, values_.clientSharpening, values_.clientReprojectionMode,
                  values_.abrMode, values_.passthroughEnabled,
                  values_.appAlphaBlendPassthrough, values_.occlusionMode,
                  values_.spatialEnabled, values_.spatialAnchors, values_.spatialScene,
                  values_.spatialPersistence, values_.headsetAudio);
}

// ─── Quest logcat capture ────────────────────────────────────────────────────

void Config::StartLogcatCapture()
{
    if (logcatRunning_.load() || logcatPipe_ != nullptr || logcatPid_ > 0)
    {
        return;
    }

    const std::string adbPath = ResolveAdbExecutable();
    if (adbPath.empty())
    {
        spdlog::warn("Quest logcat capture requested but adb was not found");
        return;
    }

    if (!RunAdbLogcatClear(adbPath, std::chrono::milliseconds(750)))
    {
        spdlog::warn("Quest logcat clear timed out or failed; continuing capture without clearing");
    }

    int pipeFds[2] = {-1, -1};
    if (pipe(pipeFds) != 0)
    {
        spdlog::warn("Failed to create pipe for adb logcat capture");
        return;
    }

    const pid_t pid = ForkForExec();
    if (pid < 0)
    {
        spdlog::warn("Failed to fork adb logcat capture");
        close(pipeFds[0]);
        close(pipeFds[1]);
        return;
    }

    if (pid == 0)
    {
        close(pipeFds[0]);
        dup2(pipeFds[1], STDOUT_FILENO);
        close(pipeFds[1]);

        const int nullFd = open("/dev/null", O_WRONLY);
        if (nullFd >= 0)
        {
            dup2(nullFd, STDERR_FILENO);
            close(nullFd);
        }

        execl(adbPath.c_str(),
              adbPath.c_str(),
              "logcat",
              "-s",
              "OXRSys-Android:*",
              "OXRSys-Network:*",
              "OXRSys-Decoder:*",
              static_cast<char*>(nullptr));
        _exit(127);
    }

    close(pipeFds[1]);
    logcatPipe_ = fdopen(pipeFds[0], "r");
    if (logcatPipe_ == nullptr)
    {
        spdlog::warn("Failed to open adb logcat capture pipe");
        close(pipeFds[0]);
        kill(pid, SIGTERM);
        WaitForLogcatProcessExit(static_cast<int>(pid));
        return;
    }

    std::error_code ec;
    const std::filesystem::path questLogDir =
        std::filesystem::path(questLogFilePath).parent_path();
    if (!questLogDir.empty())
    {
        std::filesystem::create_directories(questLogDir, ec);
    }
    if (ec)
    {
        spdlog::warn("Failed to create directory {} for quest log: {}",
                     questLogDir.string(), ec.message());
        fclose(logcatPipe_);
        logcatPipe_ = nullptr;
        kill(pid, SIGTERM);
        WaitForLogcatProcessExit(static_cast<int>(pid));
        return;
    }
    logcatFile_ = fopen(questLogFilePath.c_str(), "w");
    if (logcatFile_ == nullptr)
    {
        spdlog::warn("Failed to open {} for writing", questLogFilePath);
        fclose(logcatPipe_);
        logcatPipe_ = nullptr;
        kill(pid, SIGTERM);
        WaitForLogcatProcessExit(static_cast<int>(pid));
        return;
    }

    logcatPid_ = static_cast<int>(pid);
    logcatRunning_.store(true);

    // Background thread to pipe logcat → file
    logcatThread_ = std::thread([this]()
    {
        char buf[4096];
        while (logcatRunning_.load() && logcatPipe_ != nullptr)
        {
            if (fgets(buf, sizeof(buf), logcatPipe_) != nullptr)
            {
                if (logcatFile_ != nullptr)
                {
                    fputs(buf, logcatFile_);
                    fflush(logcatFile_);
                }
            }
            else
            {
                break;  // EOF or error
            }
        }
    });

    spdlog::info("Quest logcat capture started via {} → {}", adbPath, questLogFilePath);
}

void Config::StopLogcatCapture()
{
    logcatRunning_.store(false);

    if (logcatPid_ > 0)
    {
        kill(static_cast<pid_t>(logcatPid_), SIGTERM);
        WaitForLogcatProcessExit(logcatPid_);
        logcatPid_ = -1;
    }

    if (logcatThread_.joinable())
    {
        logcatThread_.join();
    }

    if (logcatPipe_ != nullptr)
    {
        fclose(logcatPipe_);
        logcatPipe_ = nullptr;
    }

    if (logcatFile_ != nullptr)
    {
        fclose(logcatFile_);
        logcatFile_ = nullptr;
    }
}

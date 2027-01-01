// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "Config.h"

#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <thread>

TEST_CASE("Wired Link is opt-in and preserves the OXRSys transport", "[config][link]")
{
    for (const char* text : {"", "[streaming]\nprotocol = \"oxrsys\"",
                             "[streaming]\nprotocol = \"other\"",
                             "[general]\nprotocol = \"link_emulation\""})
    {
        std::istringstream input(text);
        CHECK_FALSE(ParseConfigToml(input).linkEmulation);
    }
    std::istringstream input(R"(
[streaming]
protocol = "link_emulation" # Wired Link
transport = "usb_ncm"
passthrough_enabled = true
app_alpha_blend_passthrough = true
[logging]
quest_logcat = true
)");
    const auto config = ParseConfigToml(input);
    CHECK(config.linkEmulation);
    CHECK(config.streamingTransport == "usb_ncm");
    CHECK_FALSE(config.questLogcat);
    CHECK_FALSE(config.passthroughEnabled);
    CHECK_FALSE(config.appAlphaBlendPassthrough);
}

TEST_CASE("Config parser accepts quoted presets and keeps defaults for invalid values", "[config]")
{
    std::istringstream input(R"TOML(
[general]
runtime_enabled = false

[streaming]
bitrate_mbps = 85
fov_degrees = 30
resolution_scale = 0.8
dynamic_resolution_min_scale = 0.55
refresh_rate_hz = 120
keyframe_interval_sec = 4
video_codec = "h264"
encoder_preset = "quality"
encoder_10bit = true
encoder_helper = true
encoder_helper_path = "/opt/oxrsys/oxrsys-encoder-helper"
foveated_encoding_preset = "medium"
client_foveation_preset = "high"
client_upscaling = true
client_reprojection = "pose_warp"
abr_mode = "full"
passthrough_enabled = true
app_alpha_blend_passthrough = true
occlusion_mode = "environment_depth"
headset_audio = true
wifi_peer_to_peer = true

[spatial]
enabled = true
anchors = true
scene = true
persistence = true

[logging]
file_logging = false
quest_logcat = yes
)TOML");

    const ConfigValues values = ParseConfigToml(input);

    CHECK(values.runtimeEnabled == false);
    CHECK(values.bitrateMbps == 85);
    CHECK(values.fovDegrees == 100);
    CHECK(values.resolutionScale == 0.8f);
    CHECK(values.dynamicResolutionMinScale == 0.55f);
    CHECK(values.refreshRateHz == 120);
    CHECK(values.keyframeIntervalSec == 4);
    CHECK(values.videoCodec == "h264");
    CHECK(values.encoderPreset == "quality");
    CHECK(values.encoder10Bit == true);
    CHECK(values.encoderHelperMode == "true");
    CHECK(values.encoderHelperPath == "/opt/oxrsys/oxrsys-encoder-helper");
    CHECK(values.foveatedEncodingPreset == "medium");
    CHECK(values.clientFoveationPreset == "high");
    CHECK(values.clientUpscaling == true);
    CHECK(values.clientReprojectionMode == "pose_warp");
    CHECK(values.abrMode == "full");
    CHECK(values.passthroughEnabled == true);
    CHECK(values.appAlphaBlendPassthrough == true);
    CHECK(values.occlusionMode == "environment_depth");
    CHECK(values.headsetAudio == true);
    CHECK(values.wifiPeerToPeer == true);
    CHECK(values.spatialEnabled == true);
    CHECK(values.spatialAnchors == true);
    CHECK(values.spatialScene == true);
    CHECK(values.spatialPersistence == true);
    CHECK(values.streamingTransport == "wifi");
    CHECK(values.fileLogging == false);
    CHECK(values.questLogcat == true);
}

TEST_CASE("Config parser preserves provided defaults when values are malformed", "[config]")
{
    std::istringstream input(R"TOML(
[streaming]
bitrate_mbps = nope
resolution_scale = 2.0
dynamic_resolution_min_scale = 0.1
refresh_rate_hz = 144
keyframe_interval_sec = 0
video_codec = "vp9"
encoder_preset = "turbo"
foveated_encoding_preset = "extreme"
client_foveation_preset = "ultra"
client_reprojection = "warp_all_the_time"
abr_mode = "turbo"
mixed_reality_mode = "portal"
occlusion_mode = "magic"
)TOML");

    ConfigValues defaults;
    defaults.runtimeEnabled = false;
    defaults.bitrateMbps = 64;
    defaults.resolutionScale = 0.5f;
    defaults.dynamicResolutionMinScale = 0.45f;
    defaults.refreshRateHz = 80;
    defaults.keyframeIntervalSec = 3;
    defaults.videoCodec = "h265";
    defaults.encoderPreset = "speed";
    defaults.foveatedEncodingPreset = "light";
    defaults.clientFoveationPreset = "medium";
    defaults.clientUpscaling = true;
    defaults.clientReprojectionMode = "pose";
    defaults.abrMode = "bitrate";
    defaults.passthroughEnabled = false;
    defaults.appAlphaBlendPassthrough = false;
    defaults.occlusionMode = "scene_mesh";
    defaults.encoderHelperMode = "true";
    defaults.encoderHelperPath = "/opt/oxrsys/oxrsys-encoder-helper";

    const ConfigValues values = ParseConfigToml(input, defaults);

    CHECK(values.runtimeEnabled == false);
    CHECK(values.bitrateMbps == 64);
    CHECK(values.resolutionScale == 0.5f);
    CHECK(values.dynamicResolutionMinScale == 0.45f);
    CHECK(values.refreshRateHz == 80);
    CHECK(values.keyframeIntervalSec == 3);
    CHECK(values.videoCodec == "h265");
    CHECK(values.encoderPreset == "speed");
    CHECK(values.foveatedEncodingPreset == "light");
    CHECK(values.clientFoveationPreset == "medium");
    CHECK(values.clientUpscaling == true);
    CHECK(values.clientReprojectionMode == "pose");
    CHECK(values.abrMode == "bitrate");
    CHECK(values.passthroughEnabled == false);
    CHECK(values.appAlphaBlendPassthrough == false);
    CHECK(values.occlusionMode == "scene_mesh");
    CHECK(values.encoderHelperMode == "true");
    CHECK(values.encoderHelperPath == "/opt/oxrsys/oxrsys-encoder-helper");
}

TEST_CASE("Config parser accepts render presets alongside floor calibration", "[config]")
{
    std::istringstream input(R"TOML(
[streaming]
render_device = "avp"
stage_height_offset_m = -0.25
keyframe_interval_sec = 4
)TOML");

    const ConfigValues values = ParseConfigToml(input);
    CHECK(values.renderDevice == "avp");
    CHECK(values.stageHeightOffsetM == -0.25f);
    CHECK(values.keyframeIntervalSec == 4);

    std::istringstream invalid(R"TOML(
[streaming]
render_device = "unknown"
stage_height_offset_m = 1.5
)TOML");

    const ConfigValues preserved = ParseConfigToml(invalid, values);
    CHECK(preserved.renderDevice == "avp");
    CHECK(preserved.stageHeightOffsetM == -0.25f);
}

TEST_CASE("Config parser accepts signed numbers exponents and inline numeric comments", "[config]")
{
    std::istringstream input(R"TOML(
bitrate_mbps = +85 # Mbps
fov_degrees = +110
refresh_rate_hz = +90# Hz
resolution_scale = +8e-1 # scale
dynamic_resolution_min_scale = 5.5E-1
keyframe_interval_sec = +4
client_sharpening = -0.0 # off
)TOML");

    const ConfigValues values = ParseConfigToml(input);

    CHECK(values.bitrateMbps == 85);
    CHECK(values.fovDegrees == 110);
    CHECK(values.refreshRateHz == 90);
    CHECK(values.resolutionScale == 0.8f);
    CHECK(values.dynamicResolutionMinScale == 0.55f);
    CHECK(values.keyframeIntervalSec == 4);
    CHECK(values.clientSharpening == 0.0f);
}

TEST_CASE("Floor calibration uses strict numeric parsing", "[config]")
{
    for (const char* value : {"-1", "+1", "-2.5e-1 # floor offset"})
    {
        CAPTURE(value);
        std::istringstream input(std::string("stage_height_offset_m = ") + value);
        const float expected = std::string(value) == "-1" ? -1.0f :
                               std::string(value) == "+1" ? 1.0f : -0.25f;
        CHECK(ParseConfigToml(input).stageHeightOffsetM == expected);
    }

    for (const char* value : {"", "nope", "0.5meters", "0.5 0.6", "nan", "inf",
                             "1e40", "1e-50", "-1.01", "1.01"})
    {
        CAPTURE(value);
        std::istringstream input(std::string("stage_height_offset_m = -0.25\n"
                                            "stage_height_offset_m = ") + value);
        CHECK(ParseConfigToml(input).stageHeightOffsetM == -0.25f);
    }
}

TEST_CASE("Config parser preserves defaults for malformed numeric input", "[config]")
{
    ConfigValues defaults;
    defaults.bitrateMbps = 64;
    defaults.clientSharpening = 0.25f;

    for (const char* value : {"", "nope", "+", "--85", "85Mbps", "85 90", "85.0", "85e0",
                             "2147483648", "-2147483649", "999999999999999999999999",
                             "-999999999999999999999999"})
    {
        CAPTURE(value);
        std::istringstream input(std::string("bitrate_mbps = ") + value);
        CHECK(ParseConfigToml(input, defaults).bitrateMbps == defaults.bitrateMbps);
    }

    for (const char* value : {"", "nope", ".", "+", "0.8junk", "0.8 0.9", "0.8e", "0.8f",
                             "nan", "NAN(123)", "inf", "+inf", "-inf", "1e40", "1e-50"})
    {
        CAPTURE(value);
        std::istringstream input(std::string("client_sharpening = ") + value);
        CHECK(ParseConfigToml(input, defaults).clientSharpening == defaults.clientSharpening);
    }
}

TEST_CASE("Config parser preserves the last valid number after malformed values", "[config]")
{
    std::istringstream input(R"TOML(
bitrate_mbps = 64
bitrate_mbps = 85Mbps
fov_degrees = 110
fov_degrees = 120degrees
refresh_rate_hz = 80
refresh_rate_hz = 90Hz
resolution_scale = 0.6
resolution_scale = 0.8suffix
dynamic_resolution_min_scale = 0.45
dynamic_resolution_min_scale = 0.55suffix
keyframe_interval_sec = 3
keyframe_interval_sec = 4seconds
client_sharpening = 0.25
client_sharpening = 0.8suffix
)TOML");

    const ConfigValues values = ParseConfigToml(input);

    CHECK(values.bitrateMbps == 64);
    CHECK(values.fovDegrees == 110);
    CHECK(values.refreshRateHz == 80);
    CHECK(values.resolutionScale == 0.6f);
    CHECK(values.dynamicResolutionMinScale == 0.45f);
    CHECK(values.keyframeIntervalSec == 3);
    CHECK(values.clientSharpening == 0.25f);
}

TEST_CASE("Config parser supports all 8 render_device presets and resolves base eye resolutions", "[config]")
{
    struct PresetExpectation
    {
        const char* name;
        uint32_t width;
        uint32_t height;
    };

    const PresetExpectation expectations[] = {
        {"quest1", 1440, 1600},
        {"quest2", 1440, 1584},
        {"quest3", 1512, 1680},
        {"quest3s", 1440, 1584},
        {"quest_pro", 1800, 1920},
        {"pico4", 1512, 1512},
        {"avp", 3024, 3360},
        {"custom", 1512, 1680},
    };

    for (const PresetExpectation& expectation : expectations)
    {
        CAPTURE(expectation.name);
        std::istringstream input(std::string("[streaming]\nrender_device = \"") +
                                 expectation.name + "\"\n");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.renderDevice == expectation.name);

        uint32_t width = 0;
        uint32_t height = 0;
        RenderBaseEyeResolution(values, width, height);
        CHECK(width == expectation.width);
        CHECK(height == expectation.height);
    }

    // Legacy quest3_native and unknown presets fall back safely to quest3.
    for (const char* invalidName : {"quest3_native", "quest4", "unknown", ""})
    {
        CAPTURE(invalidName);
        std::istringstream input(std::string("[streaming]\nrender_device = \"") +
                                 invalidName + "\"\n");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.renderDevice == "quest3");

        uint32_t width = 0;
        uint32_t height = 0;
        RenderBaseEyeResolution(values, width, height);
        CHECK(width == 1512);
        CHECK(height == 1680);
    }

    // An invalid default renderDevice is normalized to quest3.
    ConfigValues invalidDefaults;
    invalidDefaults.renderDevice = "quest3_native";
    std::istringstream emptyInput("");
    const ConfigValues normalized = ParseConfigToml(emptyInput, invalidDefaults);
    CHECK(normalized.renderDevice == "quest3");
}

TEST_CASE("Config parser clamps and 8-px aligns custom render dimensions", "[config]")
{
    CHECK(ConfigValues{}.customRenderWidth == 1512);
    CHECK(ConfigValues{}.customRenderHeight == 1680);

    {
        std::istringstream input(R"TOML(
[streaming]
render_device = "custom"
custom_render_width = 2160 # exact multiple of 8
custom_render_height = 2064
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.renderDevice == "custom");
        CHECK(values.customRenderWidth == 2160);
        CHECK(values.customRenderHeight == 2064);

        uint32_t width = 0;
        uint32_t height = 0;
        RenderBaseEyeResolution(values, width, height);
        CHECK(width == 2160);
        CHECK(height == 2064);
    }

    {
        // Nearest multiple of 8: 1003 -> 1000, 1004 -> 1008.
        std::istringstream input(R"TOML(
[streaming]
render_device = "custom"
custom_render_width = 1003
custom_render_height = 1004
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.customRenderWidth == 1000);
        CHECK(values.customRenderHeight == 1008);
    }

    {
        // Upper rounding boundary stays within 4096; exact 1512/1800 remain unchanged.
        std::istringstream input(R"TOML(
[streaming]
custom_render_width = 4095
custom_render_height = 4091
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.customRenderWidth == 4096);
        CHECK(values.customRenderHeight == 4088);
    }

    {
        // Values below 512 or above 4096 clamp to [512, 4096].
        std::istringstream low(R"TOML(
[streaming]
custom_render_width = 200
custom_render_height = -100
)TOML");
        const ConfigValues lowValues = ParseConfigToml(low);
        CHECK(lowValues.customRenderWidth == 512);
        CHECK(lowValues.customRenderHeight == 512);

        std::istringstream high(R"TOML(
[streaming]
custom_render_width = 8192
custom_render_height = 4097
)TOML");
        const ConfigValues highValues = ParseConfigToml(high);
        CHECK(highValues.customRenderWidth == 4096);
        CHECK(highValues.customRenderHeight == 4096);
    }

    {
        // Malformed custom dimensions preserve the last valid value.
        std::istringstream malformed(R"TOML(
[streaming]
custom_render_width = 1800
custom_render_width = 1800px
custom_render_height = 1920
custom_render_height = nope
)TOML");
        const ConfigValues values = ParseConfigToml(malformed);
        CHECK(values.customRenderWidth == 1800);
        CHECK(values.customRenderHeight == 1920);
    }

    {
        // Non-custom presets ignore custom dimensions; direct custom resolution still normalizes.
        ConfigValues values;
        values.renderDevice = "pico4";
        values.customRenderWidth = 300;
        values.customRenderHeight = 5000;
        uint32_t width = 0;
        uint32_t height = 0;
        RenderBaseEyeResolution(values, width, height);
        CHECK(width == 1512);
        CHECK(height == 1512);

        values.renderDevice = "custom";
        RenderBaseEyeResolution(values, width, height);
        CHECK(width == 512);
        CHECK(height == 4096);
    }
}

TEST_CASE("Config parser accepts the medium_plus foveated encoding preset", "[config]")
{
    std::istringstream plus(R"TOML(
[streaming]
foveated_encoding_preset = "medium_plus"
)TOML");
    CHECK(ParseConfigToml(plus).foveatedEncodingPreset == "medium_plus");
    std::istringstream unknown(R"TOML(
[streaming]
foveated_encoding_preset = "medium_minus"
)TOML");
    CHECK(ParseConfigToml(unknown).foveatedEncodingPreset == "off");
}

TEST_CASE("Config parser keeps encoder_helper tri-state with an automatic default", "[config]")
{
    // Default: the runtime decides from the measured hardware-encoder
    // availability. The explicit values stay available as debugging overrides.
    CHECK(ConfigValues{}.encoderHelperMode == "auto");

    std::istringstream automatic(R"TOML(
[streaming]
encoder_helper = "auto"
)TOML");
    CHECK(ParseConfigToml(automatic).encoderHelperMode == "auto");

    std::istringstream forcedOff(R"TOML(
[streaming]
encoder_helper = false
)TOML");
    CHECK(ParseConfigToml(forcedOff).encoderHelperMode == "false");

    // A typo must not silently flip the policy - the previous value stands.
    std::istringstream typo(R"TOML(
[streaming]
encoder_helper = "sometimes"
)TOML");
    ConfigValues defaults;
    defaults.encoderHelperMode = "true";
    CHECK(ParseConfigToml(typo, defaults).encoderHelperMode == "true");
}

TEST_CASE("Config defaults enable passthrough and app alpha blend", "[config]")
{
    const ConfigValues defaults;
    CHECK(defaults.passthroughEnabled == true);
    CHECK(defaults.appAlphaBlendPassthrough == true);

    std::istringstream emptyInput("");
    const ConfigValues parsed = ParseConfigToml(emptyInput);
    CHECK(parsed.passthroughEnabled == true);
    CHECK(parsed.appAlphaBlendPassthrough == true);

    std::istringstream disabledInput(R"TOML(
[streaming]
passthrough_enabled = false
app_alpha_blend_passthrough = false
)TOML");
    const ConfigValues disabled = ParseConfigToml(disabledInput);
    CHECK(disabled.passthroughEnabled == false);
    CHECK(disabled.appAlphaBlendPassthrough == false);
}

TEST_CASE("Config parser migrates legacy mixed reality mode to passthrough", "[config]")
{
    {
        ConfigValues offDefaults;
        offDefaults.passthroughEnabled = false;
        offDefaults.appAlphaBlendPassthrough = false;
        std::istringstream input(R"TOML(
[streaming]
mixed_reality_mode = "alpha"
)TOML");
        const ConfigValues values = ParseConfigToml(input, offDefaults);
        CHECK(values.passthroughEnabled == true);
        CHECK(values.appAlphaBlendPassthrough == true);
    }
    {
        std::istringstream input(R"TOML(
[streaming]
mixed_reality_mode = "passthrough"
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.passthroughEnabled == true);
        CHECK(values.appAlphaBlendPassthrough == false);
    }
    {
        std::istringstream input(R"TOML(
[streaming]
mixed_reality_mode = "off"
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.passthroughEnabled == false);
        CHECK(values.appAlphaBlendPassthrough == false);
    }
}

TEST_CASE("Config parser lets explicit passthrough keys override legacy mixed reality mode", "[config]")
{
    std::istringstream input(R"TOML(
[streaming]
passthrough_enabled = false
app_alpha_blend_passthrough = false
mixed_reality_mode = "alpha"
)TOML");

    const ConfigValues values = ParseConfigToml(input);
    CHECK(values.passthroughEnabled == false);
    CHECK(values.appAlphaBlendPassthrough == false);
}

TEST_CASE("Config parser accepts the 3 streaming transport modes and falls back safely to wifi", "[config]")
{
    CHECK(ConfigValues{}.streamingTransport == "wifi");
    CHECK(ConfigValues{}.wifiPeerToPeer == false);

    for (const char* validTransport : {"wifi", "usb_adb", "usb_ncm"})
    {
        CAPTURE(validTransport);
        std::istringstream input(std::string("[streaming]\ntransport = \"") +
                                 validTransport + "\"\nclient_foveation_preset = \"auto\"\n");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.streamingTransport == validTransport);
        CHECK(values.clientFoveationPreset == "auto");
        CHECK(values.wifiPeerToPeer == false);
    }

    for (const char* invalidTransport : {"auto", "avp_usb", "unknown", ""})
    {
        CAPTURE(invalidTransport);
        std::istringstream input(std::string("[streaming]\ntransport = \"") +
                                 invalidTransport + "\"\n");
        CHECK(ParseConfigToml(input).streamingTransport == "wifi");
    }

    // An invalid default streamingTransport is normalized to wifi.
    ConfigValues invalidDefaults;
    invalidDefaults.streamingTransport = "auto";
    std::istringstream emptyInput("");
    CHECK(ParseConfigToml(emptyInput, invalidDefaults).streamingTransport == "wifi");

    // A valid provided default is preserved when the TOML value is invalid.
    ConfigValues usbDefaults;
    usbDefaults.streamingTransport = "usb_adb";
    std::istringstream malformedInput("[streaming]\ntransport = \"auto\"\n");
    CHECK(ParseConfigToml(malformedInput, usbDefaults).streamingTransport == "usb_adb");
}

TEST_CASE("Config parser enables Quest logcat capture from TOML", "[config]")
{
    std::istringstream input(R"TOML(
[logging]
quest_logcat = true
)TOML");

    const ConfigValues values = ParseConfigToml(input);

    CHECK(values.questLogcat == true);
}

TEST_CASE("Config reads the file named by OXRSYS_CONFIG_FILE", "[config]")
{
    const std::filesystem::path configFile =
        std::filesystem::temp_directory_path() / "oxrsys-config-file-env-test.toml";
    {
        std::ofstream file(configFile);
        file << "[streaming]\nbitrate_mbps = 37\n";
    }

    auto refresh = []() {
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
        Config::Get().RefreshIfNeeded();
    };

    Config::Get().GetValues();
    setenv("OXRSYS_CONFIG_FILE", configFile.c_str(), 1);
    refresh();
    CHECK(Config::Get().configFilePath == configFile.string());
    CHECK(Config::Get().GetValues().bitrateMbps == 37);

    unsetenv("OXRSYS_CONFIG_FILE");
    refresh();
    CHECK(Config::Get().configFilePath != configFile.string());
    std::filesystem::remove(configFile);
}

TEST_CASE("Config singleton initializes with bounded Quest logcat clear", "[config][logcat]")
{
    const auto start = std::chrono::steady_clock::now();
    ConfigValues values = Config::Get().GetValues();
    const auto elapsed = std::chrono::steady_clock::now() - start;

    CHECK(elapsed < std::chrono::seconds(5));
    CHECK(values.bitrateMbps >= 1);

    Config::Get().Shutdown();
}

TEST_CASE("Config parser reads pacing_thread and falls back to default", "[config][pacing]")
{
    {
        std::istringstream input("[streaming]\npacing_thread = \"realtime\"\n");
        CHECK(ParseConfigToml(input).pacingThread == "realtime");
    }
    {
        std::istringstream input("[streaming]\npacing_thread = \"fastest\"\n");
        CHECK(ParseConfigToml(input).pacingThread == "default");
    }
    {
        std::istringstream input("[streaming]\nbitrate_mbps = 50\n");
        CHECK(ParseConfigToml(input).pacingThread == "default");
    }
}

TEST_CASE("Config parser reads send pacing windows and clamps them", "[config][pacing]")
{
    {
        std::istringstream input("[streaming]\nsend_pacing_ms = 3.5\nsend_pacing_keyframe_ms = 8\n");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.sendPacingMs == 3.5f);
        CHECK(values.sendPacingKeyframeMs == 8.0f);
    }
    {
        std::istringstream input("[streaming]\nsend_pacing_ms = 99\nsend_pacing_keyframe_ms = -4\n");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.sendPacingMs == 10.0f);
        CHECK(values.sendPacingKeyframeMs == 0.0f);
    }
    {
        std::istringstream input("[streaming]\nbitrate_mbps = 50\n");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.sendPacingMs == 0.0f); // default: burst, as before
        CHECK(values.sendPacingKeyframeMs == 0.0f);
    }
}

TEST_CASE("Send pacing preserves valid settings after malformed numbers", "[config][pacing]")
{
    for (const char* value : {"", "nope", "3.5ms", "3.5 4", "nan", "inf", "1e40"})
    {
        CAPTURE(value);
        std::istringstream input(std::string(
            "send_pacing_ms = +3.5e0 # window\n"
            "send_pacing_keyframe_ms = 8 # keyframe window\n"
            "send_pacing_ms = ") + value + "\nsend_pacing_keyframe_ms = " + value);
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.sendPacingMs == 3.5f);
        CHECK(values.sendPacingKeyframeMs == 8.0f);
    }
}

TEST_CASE("Config parser clamps dynamic_resolution_min_scale to resolution_scale", "[config]")
{
    {
        std::istringstream input(R"TOML(
[streaming]
resolution_scale = 0.50
dynamic_resolution_min_scale = 0.85
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.resolutionScale == 0.50f);
        CHECK(values.dynamicResolutionMinScale == 0.50f);
    }
    {
        // Order independent: min scale appearing before resolution_scale still clamps.
        std::istringstream input(R"TOML(
[streaming]
dynamic_resolution_min_scale = 0.90
resolution_scale = 0.45
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.resolutionScale == 0.45f);
        CHECK(values.dynamicResolutionMinScale == 0.45f);
    }
    {
        // Omitting dynamic_resolution_min_scale clamps default 0.50 down to resolution_scale.
        std::istringstream input(R"TOML(
[streaming]
resolution_scale = 0.40
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.resolutionScale == 0.40f);
        CHECK(values.dynamicResolutionMinScale == 0.40f);
    }
    {
        // Valid pair where min <= scale is preserved unchanged.
        std::istringstream input(R"TOML(
[streaming]
resolution_scale = 0.75
dynamic_resolution_min_scale = 0.50
)TOML");
        const ConfigValues values = ParseConfigToml(input);
        CHECK(values.resolutionScale == 0.75f);
        CHECK(values.dynamicResolutionMinScale == 0.50f);
    }
}

// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "StreamingAbr.h"

using namespace oxrsys::streaming_abr;
using Catch::Matchers::WithinAbs;

TEST_CASE("Streaming ABR lowers bitrate quickly under constrained client health", "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Bitrate, 80, 100);

    Sample sample = {};
    sample.totalClientLatencyMs = 52.0f;
    sample.displayedFrameAgeMs = 62.0f;
    sample.reprojectedFramesDelta = 6;

    Decision decision = controller.Update(sample);

    CHECK(decision.state == State::Constrained);
    CHECK(decision.bitrateChanged);
    CHECK(decision.targetBitrateMbps == 72);
    CHECK(decision.profile == "bitrate");
}

TEST_CASE("Streaming ABR enters recovery on loss and avoids oscillating upward immediately", "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Bitrate, 80, 100);

    Sample loss = {};
    loss.totalClientLatencyMs = 28.0f;
    loss.keyframeRequestsDelta = 1;

    Decision recovery = controller.Update(loss);
    CHECK(recovery.state == State::Recovery);
    CHECK(recovery.targetBitrateMbps == 64);

    Sample stable = {};
    stable.totalClientLatencyMs = 20.0f;
    stable.displayedFrameAgeMs = 20.0f;

    uint32_t bitrate = recovery.targetBitrateMbps;
    for (int i = 0; i < 4; ++i)
    {
        Decision decision = controller.Update(stable);
        CHECK(decision.targetBitrateMbps == bitrate);
        CHECK(!decision.bitrateChanged);
    }

    Decision increase = controller.Update(stable);
    CHECK(increase.state == State::Stable);
    CHECK(increase.bitrateChanged);
    CHECK(increase.targetBitrateMbps > bitrate);
}

TEST_CASE("Streaming ABR off mode does not change bitrate", "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Off, 80, 100);

    Sample sample = {};
    sample.totalClientLatencyMs = 90.0f;
    sample.displayedFrameAgeMs = 100.0f;
    sample.keyframeRequestsDelta = 1;
    sample.staleFrameReusesDelta = 20;

    Decision decision = controller.Update(sample);

    CHECK(decision.state == State::Stable);
    CHECK(!decision.bitrateChanged);
    CHECK(decision.targetBitrateMbps == 80);
}

TEST_CASE("Streaming ABR full mode selects smooth profiles from reprojection pressure", "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Full, 80, 100, 0.8f, 0.5f);

    Sample constrained = {};
    constrained.totalClientLatencyMs = 30.0f;
    constrained.displayedFrameAgeMs = 60.0f;
    constrained.reprojectedFramesDelta = 5;

    Decision smooth = controller.Update(constrained);
    CHECK(smooth.state == State::Constrained);
    CHECK(smooth.profile == "smooth");
    CHECK_THAT(smooth.targetResolutionScale, WithinAbs(0.68f, 0.001f));

    Sample recovery = {};
    recovery.displayedFrameAgeMs = 90.0f;

    Decision wifiSmooth = controller.Update(recovery);
    CHECK(wifiSmooth.state == State::Recovery);
    CHECK(wifiSmooth.profile == "wifi_smooth");
    CHECK_THAT(wifiSmooth.targetResolutionScale, WithinAbs(0.56f, 0.001f));
}

TEST_CASE("Streaming ABR does not crush lossless USB bitrate during app GPU-bound reprojection",
          "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Bitrate, 100, 100);

    Sample gpuBoundUsb = {};
    gpuBoundUsb.totalClientLatencyMs = 22.0f;
    gpuBoundUsb.displayedFrameAgeMs = 48.0f;
    gpuBoundUsb.reprojectedFramesDelta = 30;
    gpuBoundUsb.staleFrameReusesDelta = 40;
    gpuBoundUsb.appSubmittedFps = 44.0f;
    gpuBoundUsb.targetRefreshRateHz = 72;
    gpuBoundUsb.reportIntervalSeconds = 1.0f;
    gpuBoundUsb.isUsbTransport = true;

    for (int i = 0; i < 10; ++i)
    {
        Decision decision = controller.Update(gpuBoundUsb);
        CHECK(decision.state == State::Stable);
        CHECK(!decision.bitrateChanged);
        CHECK(decision.targetBitrateMbps == 100);
    }
}

TEST_CASE("Streaming ABR keeps USB bitrate above floor even under encoder drops", "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Bitrate, 100, 100);

    Sample usbDrop = {};
    usbDrop.totalClientLatencyMs = 25.0f;
    usbDrop.encoderDroppedFramesDelta = 2;
    usbDrop.isUsbTransport = true;

    uint32_t lastBitrate = 100;
    for (int i = 0; i < 20; ++i)
    {
        Decision decision = controller.Update(usbDrop);
        CHECK(decision.state == State::Recovery);
        lastBitrate = decision.targetBitrateMbps;
    }
    CHECK(lastBitrate == 50);
}

TEST_CASE("Streaming ABR separates app GPU starvation from WiFi UDP transport congestion",
          "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Bitrate, 80, 100);

    // App running at 44 fps on a 72 Hz headset (~28 reprojections/s) with zero transport loss.
    Sample gpuBoundWifi = {};
    gpuBoundWifi.totalClientLatencyMs = 24.0f;
    gpuBoundWifi.displayedFrameAgeMs = 45.0f;
    gpuBoundWifi.reprojectedFramesDelta = 28;
    gpuBoundWifi.staleFrameReusesDelta = 28;
    gpuBoundWifi.appSubmittedFps = 44.0f;
    gpuBoundWifi.targetRefreshRateHz = 72;
    gpuBoundWifi.reportIntervalSeconds = 1.0f;
    gpuBoundWifi.isUsbTransport = false;

    Decision stable = controller.Update(gpuBoundWifi);
    CHECK(stable.state == State::Stable);
    CHECK(!stable.bitrateChanged);
    CHECK(stable.targetBitrateMbps == 80);

    // Real UDP retransmissions trigger Constrained and Recovery promptly.
    Sample mildLoss = gpuBoundWifi;
    mildLoss.udpRetransmitsDelta = 2;
    Decision constrained = controller.Update(mildLoss);
    CHECK(constrained.state == State::Constrained);
    CHECK(constrained.targetBitrateMbps == 72);

    Sample heavyLoss = gpuBoundWifi;
    heavyLoss.udpRetransmitsDelta = 10;
    Decision recovery = controller.Update(heavyLoss);
    CHECK(recovery.state == State::Recovery);
    CHECK(recovery.targetBitrateMbps < constrained.targetBitrateMbps);
}

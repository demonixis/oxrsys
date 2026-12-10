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
    CHECK(decision.profile == "bitrate_only");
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

TEST_CASE("Streaming ABR full mode reaches dynamic_resolution_min_scale proportionally",
          "[streaming][abr]")
{
    {
        // Default pair (0.75, 0.50): reduced = 0.625, minimum = 0.50 (reachable).
        Controller controller;
        controller.Reset(Mode::Full, 80, 100, 0.75f, 0.50f, /*liveReconfigureSupported=*/true);
        CHECK(controller.CurrentProfile() == "full");

        Sample constrained = {};
        constrained.totalClientLatencyMs = 30.0f;
        constrained.displayedFrameAgeMs = 60.0f;
        constrained.reprojectedFramesDelta = 5;

        Decision reduced = controller.Update(constrained);
        CHECK(reduced.state == State::Constrained);
        CHECK(reduced.profile == "reduced");
        CHECK_THAT(reduced.targetResolutionScale, WithinAbs(0.625f, 0.001f));

        Sample recovery = {};
        recovery.displayedFrameAgeMs = 90.0f;

        Decision minimum = controller.Update(recovery);
        CHECK(minimum.state == State::Recovery);
        CHECK(minimum.profile == "minimum");
        CHECK_THAT(minimum.targetResolutionScale, WithinAbs(0.50f, 0.001f));
    }

    {
        // Full-scale pair (1.0, 0.50): reduced = 0.75, minimum = 0.50 (reachable).
        Controller controller;
        controller.Reset(Mode::Full, 80, 100, 1.0f, 0.50f, /*liveReconfigureSupported=*/true);

        Sample constrained = {};
        constrained.displayedFrameAgeMs = 60.0f;
        constrained.reprojectedFramesDelta = 5;

        Decision reduced = controller.Update(constrained);
        CHECK(reduced.state == State::Constrained);
        CHECK(reduced.profile == "reduced");
        CHECK_THAT(reduced.targetResolutionScale, WithinAbs(0.75f, 0.001f));

        Sample recovery = {};
        recovery.keyframeRequestsDelta = 1;

        Decision minimum = controller.Update(recovery);
        CHECK(minimum.state == State::Recovery);
        CHECK(minimum.profile == "minimum");
        CHECK_THAT(minimum.targetResolutionScale, WithinAbs(0.50f, 0.001f));
    }
}

TEST_CASE("Streaming ABR holds lowered resolution profiles across hold windows without snapping back",
          "[streaming][abr]")
{
    Controller controller;
    controller.Reset(Mode::Full, 80, 100, 0.75f, 0.50f, /*liveReconfigureSupported=*/true);

    Sample loss = {};
    loss.totalClientLatencyMs = 20.0f;
    loss.displayedFrameAgeMs = 20.0f;
    loss.keyframeRequestsDelta = 1;

    Decision minimum = controller.Update(loss);
    CHECK(minimum.state == State::Recovery);
    CHECK(minimum.profile == "minimum");
    CHECK_THAT(minimum.targetResolutionScale, WithinAbs(0.50f, 0.001f));

    // A constrained window while already at minimum must stay at minimum.
    Sample constrained = {};
    constrained.totalClientLatencyMs = 20.0f;
    constrained.displayedFrameAgeMs = 20.0f;
    constrained.udpRetransmitsDelta = 2;
    Decision stillMinimumUnderPressure = controller.Update(constrained);
    CHECK(stillMinimumUnderPressure.state == State::Constrained);
    CHECK(stillMinimumUnderPressure.profile == "minimum");
    CHECK_THAT(stillMinimumUnderPressure.targetResolutionScale, WithinAbs(0.50f, 0.001f));

    // Clean stable windows must hold minimum for all 4 hold windows (no 1-window snap-back).
    Sample stable = {};
    stable.totalClientLatencyMs = 15.0f;
    stable.displayedFrameAgeMs = 18.0f;

    for (int i = 0; i < 4; ++i)
    {
        Decision held = controller.Update(stable);
        CHECK(held.state == State::Stable);
        CHECK(held.profile == "minimum");
        CHECK_THAT(held.targetResolutionScale, WithinAbs(0.50f, 0.001f));
    }

    // On the 5th stable window, step up one tier from minimum -> reduced.
    Decision steppedUpToReduced = controller.Update(stable);
    CHECK(steppedUpToReduced.state == State::Stable);
    CHECK(steppedUpToReduced.profile == "reduced");
    CHECK_THAT(steppedUpToReduced.targetResolutionScale, WithinAbs(0.625f, 0.001f));

    // Hold reduced for 4 more stable windows before returning to full.
    for (int i = 0; i < 4; ++i)
    {
        Decision heldReduced = controller.Update(stable);
        CHECK(heldReduced.state == State::Stable);
        CHECK(heldReduced.profile == "reduced");
        CHECK_THAT(heldReduced.targetResolutionScale, WithinAbs(0.625f, 0.001f));
    }

    Decision backToFull = controller.Update(stable);
    CHECK(backToFull.state == State::Stable);
    CHECK(backToFull.profile == "full");
    CHECK_THAT(backToFull.targetResolutionScale, WithinAbs(0.75f, 0.001f));
}

TEST_CASE("Streaming ABR enforces min <= scale and reports bitrate_only without live reconfigure",
          "[streaming][abr]")
{
    {
        Controller controller;
        controller.Reset(Mode::Full, 80, 100, 0.50f, 0.85f, /*liveReconfigureSupported=*/true);
        CHECK_THAT(controller.ConfiguredResolutionScale(), WithinAbs(0.50f, 0.001f));
        CHECK_THAT(controller.MinimumResolutionScale(), WithinAbs(0.50f, 0.001f));

        Sample recovery = {};
        recovery.keyframeRequestsDelta = 1;
        Decision decision = controller.Update(recovery);
        CHECK(decision.profile == "full");
        CHECK_THAT(decision.targetResolutionScale, WithinAbs(0.50f, 0.001f));
    }

    {
        // Mode::Full on WiFi / FFE (liveReconfigureSupported == false) keeps scale fixed and
        // reports bitrate_only while still adapting bitrate.
        Controller controller;
        controller.Reset(Mode::Full, 80, 100, 0.75f, 0.50f, /*liveReconfigureSupported=*/false);
        CHECK(controller.CurrentProfile() == "bitrate_only");

        Sample recovery = {};
        recovery.keyframeRequestsDelta = 1;
        Decision decision = controller.Update(recovery);
        CHECK(decision.state == State::Recovery);
        CHECK(decision.bitrateChanged);
        CHECK(decision.targetBitrateMbps == 64);
        CHECK(decision.profile == "bitrate_only");
        CHECK_THAT(decision.targetResolutionScale, WithinAbs(0.75f, 0.001f));
    }
}

TEST_CASE("Streaming ABR does not clamp configured bitrates below 10 Mbps upward",
          "[streaming][abr]")
{
    {
        Controller controller;
        controller.Reset(Mode::Bitrate, 6, 6);

        Sample stable = {};
        stable.totalClientLatencyMs = 20.0f;
        stable.displayedFrameAgeMs = 20.0f;
        Decision initial = controller.Update(stable);
        CHECK(initial.targetBitrateMbps == 6);
        CHECK_FALSE(initial.bitrateChanged);

        // Congestion steps down cleanly below 6 Mbps instead of jumping up to 10 Mbps.
        Sample loss = {};
        loss.keyframeRequestsDelta = 1;
        Decision dropped = controller.Update(loss);
        CHECK(dropped.state == State::Recovery);
        CHECK(dropped.targetBitrateMbps < 6);
        CHECK(dropped.targetBitrateMbps >= 3);

        uint32_t floorBitrate = dropped.targetBitrateMbps;
        for (int i = 0; i < 10; ++i)
        {
            floorBitrate = controller.Update(loss).targetBitrateMbps;
        }
        CHECK(floorBitrate == 3);
    }

    {
        Controller controller;
        controller.Reset(Mode::Off, 5, 5);
        Sample stable = {};
        CHECK(controller.Update(stable).targetBitrateMbps == 5);
    }

    {
        Controller controller;
        controller.Reset(Mode::Bitrate, 1, 1);
        Sample loss = {};
        loss.keyframeRequestsDelta = 1;
        CHECK(controller.Update(loss).targetBitrateMbps == 1);
    }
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

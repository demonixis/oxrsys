// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "ClientAdmission.h"

#include <cstdint>

using oxrsys::ClientAdmissionState;
using oxrsys::EvaluateClientAdmission;
using oxrsys::ShouldHonorWifiDisconnect;

namespace
{
constexpr int64_t kLogIntervalNs = 5'000'000'000; // 5s, matching kClientAdmissionLogIntervalNs
constexpr int64_t kMs = 1'000'000;
} // namespace

TEST_CASE("Client admission: nothing connected accepts anyone", "[client-admission]")
{
    ClientAdmissionState state;
    const auto decision = EvaluateClientAdmission(state, /*clientConnected=*/false, "",
                                                  "192.0.2.20", 0, kLogIntervalNs);
    CHECK(decision.accept);
    CHECK_FALSE(decision.log);
}

TEST_CASE("Client admission: the connected address may reconnect (resend, restart)",
          "[client-admission]")
{
    ClientAdmissionState state;
    // A resent ClientConnect, or a restarted client on a new port, comes from the
    // same host. The port is not part of the identity.
    const auto decision = EvaluateClientAdmission(state, /*clientConnected=*/true,
                                                  "192.0.2.10", "192.0.2.10",
                                                  1'000 * kMs, kLogIntervalNs);
    CHECK(decision.accept);
    CHECK_FALSE(decision.log);
}

TEST_CASE("Client admission: a second address is refused and logged once", "[client-admission]")
{
    ClientAdmissionState state;
    const auto first = EvaluateClientAdmission(state, true, "192.0.2.10", "127.0.0.1",
                                               1'000 * kMs, kLogIntervalNs);
    CHECK_FALSE(first.accept);
    CHECK(first.log);
    // The simulator's auto-connect retries every second: refused again, not logged.
    const auto second = EvaluateClientAdmission(state, true, "192.0.2.10", "127.0.0.1",
                                                2'000 * kMs, kLogIntervalNs);
    CHECK_FALSE(second.accept);
    CHECK_FALSE(second.log);
    // Past the interval it is logged again, so a long-running refusal stays visible.
    const auto later = EvaluateClientAdmission(state, true, "192.0.2.10", "127.0.0.1",
                                               6'500 * kMs, kLogIntervalNs);
    CHECK_FALSE(later.accept);
    CHECK(later.log);
}

TEST_CASE("Client admission: a different refused address is logged immediately",
          "[client-admission]")
{
    ClientAdmissionState state;
    (void)EvaluateClientAdmission(state, true, "192.0.2.10", "127.0.0.1", 1'000 * kMs,
                                  kLogIntervalNs);
    const auto other = EvaluateClientAdmission(state, true, "192.0.2.10", "198.51.100.7",
                                               1'100 * kMs, kLogIntervalNs);
    CHECK_FALSE(other.accept);
    CHECK(other.log);
}

TEST_CASE("Client admission: a connected state with no address recorded accepts",
          "[client-admission]")
{
    // Defensive: state_ says Connected but the address was already cleared by a
    // disconnect in flight. Refusing here could strand the next client.
    ClientAdmissionState state;
    const auto decision = EvaluateClientAdmission(state, true, "", "127.0.0.1", 1'000 * kMs,
                                                  kLogIntervalNs);
    CHECK(decision.accept);
}

TEST_CASE("Client disconnect: a refused address cannot end the connected session",
          "[client-admission]")
{
    // A second headset is refused, gets no video, times out and sends ServerDisconnect.
    ClientAdmissionState state;
    const auto refused = EvaluateClientAdmission(state, true, "192.0.2.10", "192.0.2.20",
                                                 1'000 * kMs, kLogIntervalNs);
    REQUIRE_FALSE(refused.accept);
    CHECK_FALSE(ShouldHonorWifiDisconnect(/*clientConnected=*/true, /*clientUsesUsbAdb=*/false,
                                          "192.0.2.10", "192.0.2.20"));
    // The admitted client itself may still disconnect.
    CHECK(ShouldHonorWifiDisconnect(true, false, "192.0.2.10", "192.0.2.10"));
}

TEST_CASE("Client disconnect: a WiFi ServerDisconnect cannot end a USB ADB session",
          "[client-admission]")
{
    // The USB session records a loopback placeholder address; a loopback WiFi peer
    // must not match it.
    CHECK_FALSE(ShouldHonorWifiDisconnect(true, /*clientUsesUsbAdb=*/true, "127.0.0.1",
                                          "127.0.0.1"));
}

TEST_CASE("Client disconnect: nothing connected ignores ServerDisconnect", "[client-admission]")
{
    CHECK_FALSE(ShouldHonorWifiDisconnect(/*clientConnected=*/false, false, "", "192.0.2.10"));
    CHECK_FALSE(ShouldHonorWifiDisconnect(true, false, "", "192.0.2.10"));
}

TEST_CASE("Client admission: a loopback WiFi client cannot take over a USB ADB session",
          "[client-admission]")
{
    // A USB ADB session records the placeholder address 127.0.0.1. The desktop simulator
    // connects over loopback from the same address, but over WiFi/UDP.
    ClientAdmissionState state;
    const auto first = EvaluateClientAdmission(state, true, "127.0.0.1", "127.0.0.1",
                                               1'000 * kMs, kLogIntervalNs,
                                               /*connectedUsesUsbAdb=*/true,
                                               /*candidateUsesUsbAdb=*/false);
    CHECK_FALSE(first.accept);
    CHECK(first.log);
    const auto retry = EvaluateClientAdmission(state, true, "127.0.0.1", "127.0.0.1",
                                               2'000 * kMs, kLogIntervalNs, true, false);
    CHECK_FALSE(retry.accept);
    CHECK_FALSE(retry.log);
}

TEST_CASE("Client admission: a USB ADB client cannot take over a WiFi session",
          "[client-admission]")
{
    ClientAdmissionState state;
    const auto decision = EvaluateClientAdmission(state, true, "192.0.2.10", "USB ADB",
                                                  1'000 * kMs, kLogIntervalNs,
                                                  /*connectedUsesUsbAdb=*/false,
                                                  /*candidateUsesUsbAdb=*/true);
    CHECK_FALSE(decision.accept);
    CHECK(decision.log);
}

TEST_CASE("Client admission: the USB ADB owner may reconnect", "[client-admission]")
{
    ClientAdmissionState state;
    const auto decision = EvaluateClientAdmission(state, true, "127.0.0.1", "USB ADB",
                                                  1'000 * kMs, kLogIntervalNs,
                                                  /*connectedUsesUsbAdb=*/true,
                                                  /*candidateUsesUsbAdb=*/true);
    CHECK(decision.accept);
}

namespace
{
oxr::protocol::ClientConnect QuestConnect()
{
    oxr::protocol::ClientConnect connect = {};
    connect.preferredCodec = static_cast<uint32_t>(oxr::protocol::VideoCodec::H265);
    connect.maxBitrateMbps = 0;
    connect.refreshRateHz = 90;
    std::strncpy(connect.deviceName, "Quest 3", sizeof(connect.deviceName) - 1);
    connect.clientCapabilities = 0x5;
    connect.supportedCodecs = 0x3;
    return connect;
}
} // namespace

TEST_CASE("Client reconnect: an unchanged resend keeps the stream", "[client-admission]")
{
    CHECK(oxrsys::IsSameClientConnect(QuestConnect(), QuestConnect()));

    // The reserved fields carry nothing the encoder is built from.
    oxr::protocol::ClientConnect resend = QuestConnect();
    resend.reserved = 7;
    resend.reserved3 = 9;
    CHECK(oxrsys::IsSameClientConnect(QuestConnect(), resend));
}

TEST_CASE("Client reconnect: changed parameters rebuild the stream", "[client-admission]")
{
    const oxr::protocol::ClientConnect connected = QuestConnect();
    auto changed = [&](auto mutate) {
        oxr::protocol::ClientConnect candidate = connected;
        mutate(candidate);
        return !oxrsys::IsSameClientConnect(connected, candidate);
    };
    CHECK(changed([](auto& c) { c.versionMinor = 1; }));
    CHECK(changed([](auto& c) { c.preferredCodec = 1; }));
    CHECK(changed([](auto& c) { c.maxBitrateMbps = 80; }));
    CHECK(changed([](auto& c) { c.refreshRateHz = 120; }));
    CHECK(changed([](auto& c) { std::strncpy(c.deviceName, "Quest Pro", sizeof(c.deviceName)); }));
    CHECK(changed([](auto& c) { c.clientCapabilities = 0x7; }));
    CHECK(changed([](auto& c) { c.audioSampleRateHz = 44100; }));
    CHECK(changed([](auto& c) { c.supportedCodecs = 0x1; }));
}

TEST_CASE("UDP control payloads are accepted only from the admitted non-USB-ADB client",
          "[client-admission]")
{
    using oxrsys::ShouldAcceptWifiControlPayload;

    CHECK(ShouldAcceptWifiControlPayload(/*clientConnected=*/true, /*clientUsesUsbAdb=*/false,
                                         "192.0.2.10", "192.0.2.10"));
    CHECK_FALSE(ShouldAcceptWifiControlPayload(false, false, "192.0.2.10", "192.0.2.10"));
    CHECK_FALSE(ShouldAcceptWifiControlPayload(true, false, "", "192.0.2.10"));
    CHECK_FALSE(ShouldAcceptWifiControlPayload(true, false, "192.0.2.10", "192.0.2.20"));
    // While USB ADB owns the session, stray UDP control packets (including loopback) are ignored.
    CHECK_FALSE(ShouldAcceptWifiControlPayload(true, /*clientUsesUsbAdb=*/true, "127.0.0.1",
                                               "127.0.0.1"));
    CHECK_FALSE(ShouldAcceptWifiControlPayload(true, /*clientUsesUsbAdb=*/true, "127.0.0.1",
                                               "192.0.2.10"));
}

TEST_CASE("Peer-to-peer loopback bridge is isolated from other 127.0.0.1 UDP clients",
          "[client-admission][peer-to-peer]")
{
    using oxrsys::IsPeerToPeerControlSource;
    using oxrsys::ShouldAcceptWifiControlPayload;

    constexpr uint32_t kLoopback = 0x7F000001u;
    constexpr uint32_t kLanPeer = 0xC0A8010Au;

    CHECK(IsPeerToPeerControlSource(true, 54321, kLoopback, 54321));
    CHECK_FALSE(IsPeerToPeerControlSource(false, 54321, kLoopback, 54321));
    CHECK_FALSE(IsPeerToPeerControlSource(true, 0, kLoopback, 0));
    CHECK_FALSE(IsPeerToPeerControlSource(true, 54321, kLoopback, 54322));
    CHECK_FALSE(IsPeerToPeerControlSource(true, 54321, kLanPeer, 54321));

    // A local loopback simulator on 127.0.0.1 cannot hijack, control, or disconnect a P2P headset.
    ClientAdmissionState state;
    const auto simConnect = EvaluateClientAdmission(
        state, true, "127.0.0.1", "127.0.0.1", 1'000 * kMs, kLogIntervalNs,
        /*connectedUsesUsbAdb=*/false, /*candidateUsesUsbAdb=*/false,
        /*connectedUsesPeerToPeer=*/true, /*candidateUsesPeerToPeer=*/false);
    CHECK_FALSE(simConnect.accept);
    CHECK(simConnect.log);
    CHECK_FALSE(ShouldHonorWifiDisconnect(true, false, "127.0.0.1", "127.0.0.1",
                                          /*connectedUsesPeerToPeer=*/true,
                                          /*sourceUsesPeerToPeer=*/false));
    CHECK_FALSE(ShouldAcceptWifiControlPayload(true, false, "127.0.0.1", "127.0.0.1",
                                               /*connectedUsesPeerToPeer=*/true,
                                               /*sourceUsesPeerToPeer=*/false));

    // Conversely, a P2P headset cannot hijack a local loopback simulator session.
    const auto p2pConnect = EvaluateClientAdmission(
        state, true, "127.0.0.1", "127.0.0.1", 2'000 * kMs, kLogIntervalNs,
        /*connectedUsesUsbAdb=*/false, /*candidateUsesUsbAdb=*/false,
        /*connectedUsesPeerToPeer=*/false, /*candidateUsesPeerToPeer=*/true);
    CHECK_FALSE(p2pConnect.accept);

    // The active P2P owner may reconnect, send control payloads, and disconnect.
    const auto p2pReconnect = EvaluateClientAdmission(
        state, true, "127.0.0.1", "127.0.0.1", 3'000 * kMs, kLogIntervalNs,
        /*connectedUsesUsbAdb=*/false, /*candidateUsesUsbAdb=*/false,
        /*connectedUsesPeerToPeer=*/true, /*candidateUsesPeerToPeer=*/true);
    CHECK(p2pReconnect.accept);
    CHECK(ShouldAcceptWifiControlPayload(true, false, "127.0.0.1", "127.0.0.1",
                                         /*connectedUsesPeerToPeer=*/true,
                                         /*sourceUsesPeerToPeer=*/true));
    CHECK(ShouldHonorWifiDisconnect(true, false, "127.0.0.1", "127.0.0.1",
                                    /*connectedUsesPeerToPeer=*/true,
                                    /*sourceUsesPeerToPeer=*/true));
}

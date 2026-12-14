// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "StreamingFoveationSnapshot.h"
#include "StreamingReconfigure.h"
#include "StreamingServer.h"
#include "StreamingTransportPolicy.h"

#include <cmath>
#include <limits>

using namespace oxrsys::streaming_reconfigure;
using Catch::Matchers::WithinAbs;

TEST_CASE("Stream reconfiguration is allowed only on reliable control transport", "[streaming][reconfigure]")
{
    CHECK(AllowsLiveReconfigure(true, true));
    CHECK_FALSE(AllowsLiveReconfigure(false, true));
    CHECK_FALSE(AllowsLiveReconfigure(true, false));
    CHECK_FALSE(AllowsLiveReconfigure(false, false));
}

TEST_CASE("Eye-centred foveation needs the announce bit and the client capability",
          "[streaming][reconfigure][foveation]")
{
    CHECK(UsesFoveationEyeCenter(true, true));
    // An announce without a foveated layout, followed by a StreamConfigUpdate that turns
    // foveation on: the client uses the update's centre shift, so the encoder must too.
    CHECK_FALSE(UsesFoveationEyeCenter(false, true));
    CHECK_FALSE(UsesFoveationEyeCenter(true, false));
    CHECK_FALSE(UsesFoveationEyeCenter(false, false));
}

TEST_CASE("Pending stream reconfiguration retries and times out", "[streaming][reconfigure]")
{
    PendingState pending;
    pending.Begin(7, 1000);

    CHECK(pending.state() == State::Pending);
    CHECK(pending.sequence() == 7);
    CHECK(pending.Tick(1200, 500, 2) == TickAction::None);
    CHECK(pending.Tick(1500, 500, 2) == TickAction::Retry);
    CHECK(pending.retryCount() == 1);
    CHECK(pending.Tick(2000, 500, 2) == TickAction::Retry);
    CHECK(pending.retryCount() == 2);
    CHECK(pending.Tick(2500, 500, 2) == TickAction::Timeout);
    CHECK(pending.state() == State::TimedOut);
    CHECK(pending.sequence() == 0);
}

TEST_CASE("Pending stream reconfiguration accepts only the matching ack", "[streaming][reconfigure]")
{
    PendingState pending;
    pending.Begin(3, 1000);

    CHECK_FALSE(pending.AcceptAck(2, true));
    CHECK(pending.state() == State::Pending);
    CHECK_FALSE(pending.AcceptAck(3, false));
    CHECK(pending.state() == State::Idle);

    pending.Begin(4, 2000);
    CHECK(pending.AcceptAck(4, true));
    CHECK(pending.state() == State::Acked);
    pending.CompleteAcked();
    CHECK(pending.state() == State::Idle);
}

TEST_CASE("Streaming transport listener policy enables failover listeners for USB modes",
          "[streaming][transport]")
{
    using oxrsys::streaming_transport::ResolveTransportListeners;
    using oxrsys::streaming_transport::TransportListenerPolicy;

    const TransportListenerPolicy wifi = ResolveTransportListeners("wifi");
    CHECK(wifi.wifiEnabled);
    CHECK_FALSE(wifi.usbAdbEnabled);

    const TransportListenerPolicy usbAdb = ResolveTransportListeners("usb_adb");
    CHECK(usbAdb.wifiEnabled);
    CHECK(usbAdb.usbAdbEnabled);

    const TransportListenerPolicy usbNcm = ResolveTransportListeners("usb_ncm");
    CHECK(usbNcm.wifiEnabled);
    CHECK(usbNcm.usbAdbEnabled);

    for (const char* fallback : {"auto", "unknown", ""})
    {
        CAPTURE(fallback);
        const TransportListenerPolicy policy = ResolveTransportListeners(fallback);
        CHECK(policy.wifiEnabled);
        CHECK_FALSE(policy.usbAdbEnabled);
    }
}

TEST_CASE("Reserved spatial TCP listener is optional without a spatial backend", "[streaming][transport]")
{
    using oxrsys::streaming_transport::UsbAdbTcpListenersReady;

    CHECK(UsbAdbTcpListenersReady(true, true, true, false, false));
    CHECK(UsbAdbTcpListenersReady(true, true, true, true, false));
    CHECK_FALSE(UsbAdbTcpListenersReady(false, true, true, true, false));
    CHECK_FALSE(UsbAdbTcpListenersReady(true, false, true, true, false));
    CHECK_FALSE(UsbAdbTcpListenersReady(true, true, false, true, false));
    CHECK_FALSE(UsbAdbTcpListenersReady(true, true, true, false, true));
}

TEST_CASE("USB network clients are recognized by the link subnet", "[streaming][transport]")
{
    using oxrsys::streaming_transport::IsUsbNetworkClientAddress;

    CHECK(IsUsbNetworkClientAddress("192.168.42.2"));
    CHECK(IsUsbNetworkClientAddress("192.168.42.254"));
    CHECK_FALSE(IsUsbNetworkClientAddress("192.168.43.2"));
    CHECK_FALSE(IsUsbNetworkClientAddress("192.168.1.42"));
    CHECK_FALSE(IsUsbNetworkClientAddress("127.0.0.1"));
    CHECK_FALSE(IsUsbNetworkClientAddress(""));
    CHECK_FALSE(IsUsbNetworkClientAddress("not-an-ip"));
}

TEST_CASE("Wired USB Ethernet subnets and UDP transport classification distinguish wifi, usb_ncm, and avp_usb",
          "[streaming][transport]")
{
    using namespace oxrsys::streaming_transport;

    auto ipv4 = [](const char* text) {
        uint32_t addr = 0;
        REQUIRE(ParseIpv4HostOrder(text, addr));
        return addr;
    };

    const std::vector<Ipv4Subnet> wiredUsbSubnets = {
        {ipv4("169.254.0.0"), 0xFFFF0000u},   // Vision Pro Developer Strap link-local /16
        {ipv4("192.168.55.1"), 0xFFFFFF00u},  // USB Ethernet adapter /24 (host bits set in network)
        {ipv4("192.168.42.0"), 0xFFFFFF00u},  // Quest CDC-NCM /24
        {ipv4("0.0.0.0"), 0x00000000u},       // Invalid zero mask must be ignored
    };

    CHECK(IsPeerInSubnets(ipv4("169.254.12.34"), wiredUsbSubnets));
    CHECK(IsPeerInSubnets(ipv4("192.168.55.20"), wiredUsbSubnets));
    CHECK_FALSE(IsPeerInSubnets(ipv4("192.168.1.42"), wiredUsbSubnets));
    CHECK_FALSE(IsPeerInSubnets(ipv4("127.0.0.1"), wiredUsbSubnets));
    CHECK_FALSE(IsPeerInSubnets(0, wiredUsbSubnets));
    CHECK_FALSE(IsPeerInSubnets(ipv4("169.254.12.34"), {}));

    // Quest CDC-NCM on 192.168.42.0/24 always classifies as usb_ncm.
    CHECK(ClassifyUdpTransport(ipv4("192.168.42.2"), wiredUsbSubnets, false) == UdpTransport::UsbNcm);
    CHECK(ClassifyUdpTransport(ipv4("192.168.42.2"), wiredUsbSubnets, true) == UdpTransport::UsbNcm);
    CHECK(ClassifyUdpTransport(ipv4("192.168.42.2"), {}, false) == UdpTransport::UsbNcm);

    // Vision Pro on a local wired USB Ethernet subnet outside 192.168.42.0/24 classifies as avp_usb.
    CHECK(ClassifyUdpTransport(ipv4("169.254.12.34"), wiredUsbSubnets, true) == UdpTransport::AvpUsb);
    CHECK(ClassifyUdpTransport(ipv4("192.168.55.20"), wiredUsbSubnets, true) == UdpTransport::AvpUsb);

    // Vision Pro outside USB Ethernet subnets classifies as wifi.
    CHECK(ClassifyUdpTransport(ipv4("192.168.1.42"), wiredUsbSubnets, true) == UdpTransport::Wifi);
    CHECK(ClassifyUdpTransport(ipv4("169.254.12.34"), {}, true) == UdpTransport::Wifi);

    // Non-Vision-Pro clients on another USB Ethernet subnet (e.g. a Mac dock NIC) stay wifi.
    CHECK(ClassifyUdpTransport(ipv4("192.168.55.20"), wiredUsbSubnets, false) == UdpTransport::Wifi);
    CHECK(ClassifyUdpTransport(ipv4("169.254.12.34"), wiredUsbSubnets, false) == UdpTransport::Wifi);

    // Vision Pro relayed over loopback (127.0.0.1) via PeerToPeerBridge classifies as avp_usb
    // when the bridge's active interface is a wired USB Ethernet interface, and wifi on AWDL/Wi-Fi.
    CHECK(ClassifyUdpTransport(ipv4("127.0.0.1"), {}, true,
                               /*peerToPeerOnWiredUsbInterface=*/true) == UdpTransport::AvpUsb);
    CHECK(ClassifyUdpTransport(ipv4("127.0.0.1"), {}, true,
                               /*peerToPeerOnWiredUsbInterface=*/false) == UdpTransport::Wifi);
    CHECK(ClassifyUdpTransport(ipv4("127.0.0.1"), {}, false,
                               /*peerToPeerOnWiredUsbInterface=*/true) == UdpTransport::Wifi);

    CHECK(std::string(UdpTransportName(UdpTransport::Wifi)) == "wifi");
    CHECK(std::string(UdpTransportName(UdpTransport::UsbNcm)) == "usb_ncm");
    CHECK(std::string(UdpTransportName(UdpTransport::AvpUsb)) == "avp_usb");
    CHECK_FALSE(IsWiredUsbTransport(UdpTransport::Wifi));
    CHECK(IsWiredUsbTransport(UdpTransport::UsbNcm));
    CHECK(IsWiredUsbTransport(UdpTransport::AvpUsb));

    CHECK(IsVisionProClientName("OXRSys visionOS"));
    CHECK(IsVisionProClientName("Apple Vision Pro"));
    CHECK_FALSE(IsVisionProClientName("Quest 3"));
    CHECK_FALSE(IsVisionProClientName("Pico 4"));
    CHECK_FALSE(IsVisionProClientName("OXRSys Simulator"));
    CHECK_FALSE(IsVisionProClientName(""));
}

TEST_CASE("Wi-Fi peer-to-peer is available only in Wi-Fi transport mode", "[streaming][transport]")
{
    using oxrsys::streaming_transport::AllowsPeerToPeer;

    CHECK(AllowsPeerToPeer("wifi"));
    CHECK_FALSE(AllowsPeerToPeer("auto"));
    CHECK_FALSE(AllowsPeerToPeer("usb_adb"));
    CHECK_FALSE(AllowsPeerToPeer("usb_ncm"));
    CHECK_FALSE(AllowsPeerToPeer(""));
}

namespace
{

struct FakeInterface
{
    ifaddrs entry = {};
    sockaddr_in address = {};
    sockaddr_in broadcast = {};
};

void MakeInterface(FakeInterface& fake, const char* name, unsigned int flags,
                   const char* address, const char* broadcast, FakeInterface* next)
{
    fake.entry.ifa_name = const_cast<char*>(name);
    fake.entry.ifa_flags = flags;
    fake.address.sin_family = AF_INET;
    inet_pton(AF_INET, address, &fake.address.sin_addr);
    fake.entry.ifa_addr = reinterpret_cast<sockaddr*>(&fake.address);
    if (broadcast != nullptr)
    {
        fake.broadcast.sin_family = AF_INET;
        inet_pton(AF_INET, broadcast, &fake.broadcast.sin_addr);
        fake.entry.ifa_broadaddr = reinterpret_cast<sockaddr*>(&fake.broadcast);
    }
    fake.entry.ifa_next = next != nullptr ? &next->entry : nullptr;
}

uint32_t Ipv4(const char* address)
{
    in_addr value = {};
    inet_pton(AF_INET, address, &value);
    return value.s_addr;
}

} // namespace

TEST_CASE("Discovery beacons every up broadcast-capable IPv4 interface", "[streaming][transport]")
{
    using oxrsys::streaming_transport::SubnetBroadcastAddresses;

    FakeInterface loopback, wifi, ncm, down, pointToPoint, duplicate, limited;
    MakeInterface(limited, "en9", IFF_UP | IFF_BROADCAST, "10.0.0.2", "255.255.255.255", nullptr);
    MakeInterface(duplicate, "en5", IFF_UP | IFF_BROADCAST, "192.168.1.30", "192.168.1.255",
                  &limited);
    MakeInterface(pointToPoint, "utun3", IFF_UP | IFF_POINTOPOINT, "10.8.0.2", nullptr,
                  &duplicate);
    MakeInterface(down, "en7", IFF_BROADCAST, "172.16.0.5", "172.16.0.255", &pointToPoint);
    MakeInterface(ncm, "en8", IFF_UP | IFF_BROADCAST, "192.168.42.1", "192.168.42.255", &down);
    MakeInterface(wifi, "en0", IFF_UP | IFF_BROADCAST, "192.168.1.20", "192.168.1.255", &ncm);
    MakeInterface(loopback, "lo0", IFF_UP | IFF_LOOPBACK, "127.0.0.1", nullptr, &wifi);

    const std::vector<uint32_t> addresses = SubnetBroadcastAddresses(&loopback.entry);
    REQUIRE(addresses.size() == 2);
    CHECK(addresses[0] == Ipv4("192.168.1.255"));
    CHECK(addresses[1] == Ipv4("192.168.42.255"));
    CHECK(SubnetBroadcastAddresses(nullptr).empty());
}

TEST_CASE("Only host-unreachable and permission errors suggest Local Network denial",
          "[streaming][transport]")
{
    using oxrsys::streaming_transport::SuggestsLocalNetworkDenied;
    CHECK(SuggestsLocalNetworkDenied(EHOSTUNREACH));
    CHECK(SuggestsLocalNetworkDenied(EPERM));
    CHECK_FALSE(SuggestsLocalNetworkDenied(ENETUNREACH));
    CHECK_FALSE(SuggestsLocalNetworkDenied(ENOBUFS));
    CHECK_FALSE(SuggestsLocalNetworkDenied(0));
}

TEST_CASE("Stream foveation snapshot keeps the preset its encoded size was built for", "[streaming][foveation]")
{
    using namespace oxr::protocol;
    using oxrsys::streaming_foveation::TakeSnapshot;

    // Quest 3 eyes at Start with medium_plus: it travels as Medium with its own
    // parameters, and the encoded size comes from those parameters.
    const FoveationLayout mediumPlus =
        CalculateFoveationLayout(1512, 1680, FoveationPreset::Medium, MediumPlusParameters());
    const auto snapshot = TakeSnapshot(true, FoveationPreset::Medium, mediumPlus);
    CHECK(snapshot.preset == FoveationPreset::Medium);
    CHECK(snapshot.layout.optimizedEyeWidth == mediumPlus.optimizedEyeWidth);
    CHECK(snapshot.layout.optimizedEyeHeight == mediumPlus.optimizedEyeHeight);
    CHECK(snapshot.layout.eyeWidthRatio == mediumPlus.eyeWidthRatio);
    CHECK(snapshot.layout.eyeHeightRatio == mediumPlus.eyeHeightRatio);
    CHECK(snapshot.layout.parameters.centerSizeX == mediumPlus.parameters.centerSizeX);
    CHECK(snapshot.layout.parameters.centerSizeY == mediumPlus.parameters.centerSizeY);
    CHECK(snapshot.layout.parameters.edgeRatioX == mediumPlus.parameters.edgeRatioX);
    CHECK(snapshot.layout.parameters.edgeRatioY == mediumPlus.parameters.edgeRatioY);

    // Re-deriving from the preset enum would announce medium's parameters
    // against medium_plus dimensions.
    const FoveationLayout medium = CalculateFoveationLayout(1512, 1680, FoveationPreset::Medium);
    CHECK(medium.optimizedEyeHeight != snapshot.layout.optimizedEyeHeight);

    // An inactive stream announces and encodes Off at the target eye size, so
    // the encoder never sees enabled foveation with Off parameters.
    const FoveationLayout light = CalculateFoveationLayout(1512, 1680, FoveationPreset::Light);
    const auto inactive = TakeSnapshot(false, FoveationPreset::Light, light);
    CHECK(inactive.preset == FoveationPreset::Off);
    CHECK(inactive.layout.preset == FoveationPreset::Off);
    CHECK(inactive.layout.optimizedEyeWidth == 1512);
    CHECK(inactive.layout.optimizedEyeHeight == 1680);
    CHECK(inactive.layout.parameters.edgeRatioX == 1.0f);
    CHECK(inactive.layout.parameters.edgeRatioY == 1.0f);
}

TEST_CASE("ABR stream reconfigure never disables foveation or explodes encoded pixel count",
          "[streaming][reconfigure][foveation][abr]")
{
    using namespace oxrsys::streaming_layout;

    // Quest 3 base eye 1512x1680 at resolution_scale=1.0 with medium foveated encoding
    // produces a compact 1792x896 foveated frame (~1.61 Mpx).
    const SessionConfigSnapshot ffeSession = BuildSessionSnapshot(
        1512, 1680,
        /*configuredResolutionScale=*/1.0f,
        /*configuredDynamicResolutionMinScale=*/0.50f,
        /*configuredAbrMode=*/"full",
        /*configuredFoveatedEncodingPreset=*/"medium",
        /*configuredClientUpscaling=*/false,
        /*foveatedEncodingSupported=*/true,
        /*reliableControlTransport=*/true,
        /*clientSupportsStreamReconfigure=*/true);

    REQUIRE(ffeSession.initialLayout.foveatedEncodingActive);
    CHECK(ffeSession.initialLayout.encodedWidth == 1792);
    CHECK(ffeSession.initialLayout.encodedHeight == 896);
    // ABR full keeps bitrate adaptation active and disables dynamic resolution while FFE is active.
    CHECK_FALSE(ffeSession.liveReconfigureAllowed);

    // Stepping scale down to 0.85 or 0.75 turns foveation off and explodes pixel count
    // (2592x1440 = +132.5%, 2272x1264 = +78.9%); the guard must reject both.
    const StreamLayout candidate85 = CalculateStreamLayout(1512, 1680, 0.85f, "medium", true);
    CHECK_FALSE(candidate85.foveatedEncodingActive);
    CHECK(candidate85.EncodedPixelCount() > ffeSession.layoutState.EncodedPixelCount());
    CHECK_FALSE(AllowAbrStreamReconfigure(
        ffeSession.layoutState, candidate85, ffeSession.baselineEncodedPixels));

    const StreamLayout candidate75 = CalculateStreamLayout(1512, 1680, 0.75f, "medium", true);
    CHECK_FALSE(candidate75.foveatedEncodingActive);
    CHECK(candidate75.EncodedPixelCount() > ffeSession.layoutState.EncodedPixelCount());
    CHECK_FALSE(AllowAbrStreamReconfigure(
        ffeSession.layoutState, candidate75, ffeSession.baselineEncodedPixels));

    // Even at 0.50 (fewer pixels than foveated medium), the guard must not disable active FFE.
    const StreamLayout candidate50 = CalculateStreamLayout(1512, 1680, 0.50f, "medium", true);
    CHECK_FALSE(candidate50.foveatedEncodingActive);
    CHECK_FALSE(AllowAbrStreamReconfigure(
        ffeSession.layoutState, candidate50, ffeSession.baselineEncodedPixels));

    // Without foveation, ABR full allows step-down and recovery up to baseline, never above.
    const SessionConfigSnapshot normalSession = BuildSessionSnapshot(
        1512, 1680,
        /*configuredResolutionScale=*/0.75f,
        /*configuredDynamicResolutionMinScale=*/0.50f,
        /*configuredAbrMode=*/"full",
        /*configuredFoveatedEncodingPreset=*/"off",
        /*configuredClientUpscaling=*/false,
        /*foveatedEncodingSupported=*/true,
        /*reliableControlTransport=*/true,
        /*clientSupportsStreamReconfigure=*/true);
    CHECK(normalSession.liveReconfigureAllowed);
    CHECK_FALSE(normalSession.initialLayout.foveatedEncodingActive);

    const StreamLayout reduced = CalculateStreamLayout(1512, 1680, 0.625f, "off", true);
    const StreamLayout minimum = CalculateStreamLayout(1512, 1680, 0.50f, "off", true);
    const StreamLayout aboveBaseline = CalculateStreamLayout(1512, 1680, 1.0f, "off", true);

    CHECK(AllowAbrStreamReconfigure(
        normalSession.layoutState, reduced, normalSession.baselineEncodedPixels));
    const StreamLayoutState reducedState = MakeStreamLayoutState(reduced, 1);
    CHECK(AllowAbrStreamReconfigure(
        reducedState, minimum, normalSession.baselineEncodedPixels));
    const StreamLayoutState minimumState = MakeStreamLayoutState(minimum, 2);
    // Recovery back toward baseline is permitted, exceeding baseline is rejected.
    CHECK(AllowAbrStreamReconfigure(
        minimumState, reduced, normalSession.baselineEncodedPixels));
    CHECK(AllowAbrStreamReconfigure(
        reducedState, normalSession.initialLayout, normalSession.baselineEncodedPixels));
    CHECK_FALSE(AllowAbrStreamReconfigure(
        normalSession.layoutState, aboveBaseline, normalSession.baselineEncodedPixels));
}

TEST_CASE("Stream layout resets cleanly across disconnect/reconnect and validates pending updates",
          "[streaming][reconfigure]")
{
    using namespace oxrsys::streaming_layout;

    // Initial connection starts at 0.75 scale, then ABR downgrades to 0.50 at sequence 3.
    const SessionConfigSnapshot firstSession = BuildSessionSnapshot(
        1512, 1680, 0.75f, 0.50f, "full", "off", false, true, true, true);
    const StreamLayout downgraded = CalculateStreamLayout(1512, 1680, 0.50f, "off", true);
    StreamLayoutState activeLayout = MakeStreamLayoutState(downgraded, 3);
    CHECK(activeLayout.streamConfigSequence == 3);
    CHECK_THAT(activeLayout.activeResolutionScale, WithinAbs(0.50f, 0.001f));
    CHECK(activeLayout.encodedWidth < firstSession.layoutState.encodedWidth);

    // Pending StreamConfigUpdate validation checks the saved pending layout, so a concurrent
    // config edit mid-ACK does not break validation or force a disconnect.
    oxr::protocol::StreamConfigUpdate update = {};
    update.sequence = 3;
    update.encodedWidth = downgraded.encodedWidth;
    update.encodedHeight = downgraded.encodedHeight;
    CHECK(PendingLayoutMatchesUpdate(downgraded, update));

    oxr::protocol::StreamConfigUpdate mismatched = update;
    mismatched.encodedWidth += 16;
    CHECK_FALSE(PendingLayoutMatchesUpdate(downgraded, mismatched));
    CHECK_FALSE(PendingLayoutMatchesUpdate(StreamLayout{}, update));

    // On disconnect, rebuilding from current config resets sequence to 0 and restores the
    // configured scale instead of leaking the ABR-downgraded layout into broadcast/reconnect.
    const StreamLayout resetOnDisconnect = CalculateStreamLayout(1512, 1680, 0.75f, "off", true);
    activeLayout = MakeStreamLayoutState(resetOnDisconnect, 0);
    CHECK(activeLayout.streamConfigSequence == 0);
    CHECK_THAT(activeLayout.activeResolutionScale, WithinAbs(0.75f, 0.001f));
    CHECK(activeLayout.encodedWidth == firstSession.layoutState.encodedWidth);
    CHECK(activeLayout.encodedHeight == firstSession.layoutState.encodedHeight);

    // Reconnect after a config edit (e.g. resolution_scale = 0.60, min = 0.80) produces one
    // consistent snapshot shared between streamLayout_ and abrController_.Reset().
    const SessionConfigSnapshot reconnectSession = BuildSessionSnapshot(
        1512, 1680, 0.60f, 0.80f, "full", "off", false, true, false, true);
    CHECK(reconnectSession.layoutState.streamConfigSequence == 0);
    CHECK_THAT(reconnectSession.resolutionScale, WithinAbs(0.60f, 0.001f));
    CHECK_THAT(reconnectSession.dynamicResolutionMinScale, WithinAbs(0.60f, 0.001f));
    CHECK_FALSE(reconnectSession.liveReconfigureAllowed); // WiFi cannot live-reconfigure.
}

TEST_CASE("LatencyReport rejects NaN and Inf without poisoning pipeline EWMA or prediction horizon",
          "[streaming][latency]")
{
    using namespace oxrsys::streaming_latency;

    oxr::protocol::LatencyReport valid = {};
    valid.receiveToDecoderSubmitMs = 1.5f;
    valid.decodeLatencyMs = 6.5f;
    valid.compositorLatencyMs = 10.0f;
    valid.totalClientLatencyMs = 28.0f;
    valid.displayedFrameAgeMs = 24.0f;

    float pipelineMs = 18.0f;
    REQUIRE(HasFiniteFields(valid));
    REQUIRE(UpdateClientPipelineLatencyEwma(pipelineMs, valid));
    CHECK_THAT(pipelineMs, WithinAbs(20.0f, 0.001f));

    const float badValues[] = {
        std::numeric_limits<float>::quiet_NaN(),
        std::numeric_limits<float>::infinity(),
        -std::numeric_limits<float>::infinity(),
    };
    float oxr::protocol::LatencyReport::* const floatFields[] = {
        &oxr::protocol::LatencyReport::receiveToDecoderSubmitMs,
        &oxr::protocol::LatencyReport::decodeLatencyMs,
        &oxr::protocol::LatencyReport::compositorLatencyMs,
        &oxr::protocol::LatencyReport::totalClientLatencyMs,
        &oxr::protocol::LatencyReport::displayedFrameAgeMs,
    };

    for (float bad : badValues)
    {
        for (auto field : floatFields)
        {
            oxr::protocol::LatencyReport poisoned = valid;
            poisoned.*field = bad;
            CHECK_FALSE(HasFiniteFields(poisoned));
            CHECK_FALSE(UpdateClientPipelineLatencyEwma(pipelineMs, poisoned));
            CHECK(std::isfinite(pipelineMs));
            CHECK_THAT(pipelineMs, WithinAbs(20.0f, 0.001f));
        }
    }

    CHECK_THAT(ComputePredictionHorizonMs(10.0f, pipelineMs), WithinAbs(30.0f, 0.001f));
    CHECK_THAT(ComputePredictionHorizonMs(50.0f, 60.0f), WithinAbs(80.0f, 0.001f));
    CHECK_THAT(ComputePredictionHorizonMs(-5.0f, -5.0f), WithinAbs(0.0f, 0.001f));
    CHECK_THAT(ComputePredictionHorizonMs(std::numeric_limits<float>::quiet_NaN(), 20.0f),
               WithinAbs(0.0f, 0.001f));
    CHECK_THAT(ComputePredictionHorizonMs(10.0f, std::numeric_limits<float>::infinity()),
               WithinAbs(0.0f, 0.001f));
    CHECK_THAT(ComputePredictionHorizonMs(10.0f, -std::numeric_limits<float>::infinity()),
               WithinAbs(0.0f, 0.001f));
    CHECK_THAT(ComputePredictionHorizonMs(std::numeric_limits<float>::max(),
                                          std::numeric_limits<float>::max()),
               WithinAbs(80.0f, 0.001f));
}

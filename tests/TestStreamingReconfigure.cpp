// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "StreamingFoveationSnapshot.h"
#include "StreamingReconfigure.h"
#include "StreamingTransportPolicy.h"

using namespace oxrsys::streaming_reconfigure;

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

TEST_CASE("Wi-Fi peer-to-peer is available in automatic and Wi-Fi transport modes", "[streaming][transport]")
{
    using oxrsys::streaming_transport::AllowsPeerToPeer;

    CHECK(AllowsPeerToPeer("auto"));
    CHECK(AllowsPeerToPeer("wifi"));
    CHECK_FALSE(AllowsPeerToPeer("usb_adb"));
    CHECK_FALSE(AllowsPeerToPeer("usb_ncm"));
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

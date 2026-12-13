// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <arpa/inet.h>
#include <cctype>
#include <cerrno>
#include <cstdint>
#include <ifaddrs.h>
#include <net/if.h>
#include <string>
#include <string_view>
#include <vector>

namespace oxrsys::streaming_transport
{

struct Ipv4Subnet
{
    uint32_t networkHostOrder = 0;
    uint32_t maskHostOrder = 0;
};

enum class UdpTransport
{
    Wifi,
    UsbNcm,
    AvpUsb,
};

inline const char* UdpTransportName(UdpTransport transport)
{
    switch (transport)
    {
        case UdpTransport::UsbNcm:
            return "usb_ncm";
        case UdpTransport::AvpUsb:
            return "avp_usb";
        case UdpTransport::Wifi:
        default:
            return "wifi";
    }
}

inline bool IsWiredUsbTransport(UdpTransport transport)
{
    return transport == UdpTransport::UsbNcm || transport == UdpTransport::AvpUsb;
}

struct TransportListenerPolicy
{
    bool wifiEnabled = true;
    bool usbAdbEnabled = false;
};

// Wi-Fi stays enabled in all 3 modes so USB sessions keep Wi-Fi failover and reconnect active,
// and usb_ncm also keeps USB ADB listeners enabled to fall back cleanly when CDC-NCM is unavailable.
inline TransportListenerPolicy ResolveTransportListeners(std::string_view transport)
{
    if (transport == "usb_adb" || transport == "usb_ncm")
    {
        return {/*wifiEnabled=*/true, /*usbAdbEnabled=*/true};
    }
    return {/*wifiEnabled=*/true, /*usbAdbEnabled=*/false};
}

inline bool AllowsPeerToPeer(std::string_view transport)
{
    return transport == "wifi" || transport == "auto";
}

inline bool UsbAdbTcpListenersReady(bool controlReady,
                                    bool videoReady,
                                    bool trackingReady,
                                    bool spatialReady,
                                    bool spatialBackendAttached)
{
    return controlReady &&
           videoReady &&
           trackingReady &&
           (!spatialBackendAttached || spatialReady);
}

inline bool ParseIpv4HostOrder(const std::string& ip, uint32_t& addrHostOrder)
{
    in_addr addr = {};
    if (inet_pton(AF_INET, ip.c_str(), &addr) != 1)
    {
        return false;
    }
    addrHostOrder = ntohl(addr.s_addr);
    return true;
}

// OXRSys Home gives the USB network (CDC-NCM) link fixed addresses in 192.168.42.0/24: the Mac
// is 192.168.42.1 and the Quest 192.168.42.2. Clients on it use the WiFi UDP path.
inline bool IsUsbNetworkClientAddress(uint32_t peerAddrHostOrder)
{
    return (peerAddrHostOrder & 0xFFFFFF00u) == 0xC0A82A00u;
}

inline bool IsUsbNetworkClientAddress(const std::string& ip)
{
    uint32_t addrHostOrder = 0;
    return ParseIpv4HostOrder(ip, addrHostOrder) && IsUsbNetworkClientAddress(addrHostOrder);
}

inline bool IsPeerInSubnets(uint32_t peerAddrHostOrder, const std::vector<Ipv4Subnet>& subnets)
{
    if (peerAddrHostOrder == 0)
    {
        return false;
    }
    for (const Ipv4Subnet& subnet : subnets)
    {
        if (subnet.maskHostOrder == 0)
        {
            continue;
        }
        if ((peerAddrHostOrder & subnet.maskHostOrder) ==
            (subnet.networkHostOrder & subnet.maskHostOrder))
        {
            return true;
        }
    }
    return false;
}

inline bool IsVisionProClientName(std::string clientName)
{
    std::transform(clientName.begin(), clientName.end(), clientName.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return clientName.find("vision") != std::string::npos;
}

inline UdpTransport ClassifyUdpTransport(uint32_t peerAddrHostOrder,
                                         const std::vector<Ipv4Subnet>& wiredUsbSubnets,
                                         bool isVisionPro,
                                         bool peerToPeerOnWiredUsbInterface = false)
{
    if (IsUsbNetworkClientAddress(peerAddrHostOrder))
    {
        return UdpTransport::UsbNcm;
    }
    if (isVisionPro && (peerToPeerOnWiredUsbInterface ||
                        IsPeerInSubnets(peerAddrHostOrder, wiredUsbSubnets)))
    {
        return UdpTransport::AvpUsb;
    }
    return UdpTransport::Wifi;
}

// The subnet-directed broadcast address (network byte order) of every up, non-loopback IPv4
// interface that supports broadcast. The discovery beacon goes to each of them as well as to
// 255.255.255.255, which macOS sends out of one interface only. Duplicates and the limited
// broadcast address itself are left out.
inline std::vector<uint32_t> SubnetBroadcastAddresses(const ifaddrs* interfaces)
{
    std::vector<uint32_t> addresses;
    for (const ifaddrs* ifa = interfaces; ifa != nullptr; ifa = ifa->ifa_next)
    {
        const unsigned int required = IFF_UP | IFF_BROADCAST;
        if (ifa->ifa_addr == nullptr || ifa->ifa_addr->sa_family != AF_INET ||
            (ifa->ifa_flags & required) != required || (ifa->ifa_flags & IFF_LOOPBACK) != 0 ||
            ifa->ifa_broadaddr == nullptr || ifa->ifa_broadaddr->sa_family != AF_INET)
        {
            continue;
        }
        const uint32_t address =
            reinterpret_cast<const sockaddr_in*>(ifa->ifa_broadaddr)->sin_addr.s_addr;
        if (address == 0 || address == htonl(INADDR_BROADCAST))
        {
            continue;
        }
        bool seen = false;
        for (uint32_t existing : addresses)
        {
            seen = seen || existing == address;
        }
        if (!seen)
        {
            addresses.push_back(address);
        }
    }
    return addresses;
}

// macOS Local Network privacy rejects an app's sends to local addresses with EHOSTUNREACH (or
// EPERM when a filter blocks them). ENETUNREACH is left out: it means there is no network at
// all, for example WiFi off, and would point the user at the wrong setting.
inline bool SuggestsLocalNetworkDenied(int error)
{
    return error == EHOSTUNREACH || error == EPERM;
}

} // namespace oxrsys::streaming_transport

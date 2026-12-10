// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <arpa/inet.h>
#include <cctype>
#include <cstdint>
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
                                         bool isVisionPro)
{
    if (IsUsbNetworkClientAddress(peerAddrHostOrder))
    {
        return UdpTransport::UsbNcm;
    }
    if (isVisionPro && IsPeerInSubnets(peerAddrHostOrder, wiredUsbSubnets))
    {
        return UdpTransport::AvpUsb;
    }
    return UdpTransport::Wifi;
}

} // namespace oxrsys::streaming_transport

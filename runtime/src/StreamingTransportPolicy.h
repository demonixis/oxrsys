// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <arpa/inet.h>
#include <cerrno>
#include <cstdint>
#include <ifaddrs.h>
#include <net/if.h>
#include <string>
#include <string_view>
#include <vector>

namespace oxrsys::streaming_transport
{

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

// OXRSys Home gives the USB network (CDC-NCM) link fixed addresses in 192.168.42.0/24: the Mac
// is 192.168.42.1 and the Quest 192.168.42.2. Clients on it use the WiFi UDP path.
inline bool IsUsbNetworkClientAddress(const std::string& ip)
{
    in_addr addr = {};
    if (inet_pton(AF_INET, ip.c_str(), &addr) != 1)
    {
        return false;
    }
    return (ntohl(addr.s_addr) & 0xFFFFFF00u) == 0xC0A82A00u;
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

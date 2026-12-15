// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstddef>
#include <cstdint>

struct IOUSBInterfaceStruct300;

namespace oxrsys::link
{

// Older Link configurations can expose MTP ahead of XRSP. Match the interface
// descriptor instead of claiming a fixed interface number on a composite device.
constexpr bool IsXrspInterface(int interfaceClass, int subclass, int protocol)
{
    return interfaceClass == 0xff && (subclass == 0x89 || subclass == 0x8a) && protocol == 1;
}

constexpr bool IsHighwindInterface(int interfaceClass, int subclass, int protocol)
{
    return interfaceClass == 0xff && subclass == 0x8c && protocol == 1;
}

constexpr bool MatchesHighwindLocation(uint32_t xrspLocation, uint32_t candidateLocation)
{
    return xrspLocation != 0 && candidateLocation == xrspLocation;
}

constexpr bool IsQuestLinkDevice(uint16_t vendor, uint16_t product)
{
    return vendor == 0x2833 &&
           (product == 0x0137 || product == 0x0182 || product == 0x0183 || product == 0x0186 ||
            (product >= 0x5010 && product <= 0x5013) || (product >= 0x5017 && product <= 0x501a));
}

// Each transport owns one interface. Highwind must belong to the active XRSP headset.
class UsbTransport final
{
public:
    UsbTransport() = default;
    ~UsbTransport();
    UsbTransport(const UsbTransport&) = delete;
    UsbTransport& operator=(const UsbTransport&) = delete;

    bool Open();
    bool OpenHighwind(const UsbTransport& xrsp);
    void Close();
    bool Write(const uint8_t* data, size_t size, int timeoutMs);
    // Returns the byte count, zero on timeout, or -1 on transport failure.
    int Read(uint8_t* data, size_t capacity, int timeoutMs);

private:
    // Zero selects XRSP. A device location selects its Highwind interface.
    bool OpenInterface(uint32_t xrspLocation);

    IOUSBInterfaceStruct300** interface_ = nullptr;
    uint32_t highwindLocation_ = 0;
    uint8_t inputPipe_ = 0;
    uint8_t outputPipe_ = 0;
};

} // namespace oxrsys::link

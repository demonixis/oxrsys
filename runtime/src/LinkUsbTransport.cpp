// SPDX-License-Identifier: MPL-2.0

#include "LinkUsbTransport.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>

#include <algorithm>
#include <limits>

namespace oxrsys::link
{
namespace
{

int InterfaceProperty(io_service_t service, CFStringRef key)
{
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (!value)
        return -1;

    int number = -1;
    const bool valid = CFGetTypeID(value) == CFNumberGetTypeID() &&
                       CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberIntType, &number);
    CFRelease(value);
    return valid ? number : -1;
}

IOUSBInterfaceInterface300** OpenCandidate(io_service_t service, uint32_t xrspLocation)
{
    const auto matches = xrspLocation ? IsHighwindInterface : IsXrspInterface;
    if (!matches(InterfaceProperty(service, CFSTR(kUSBInterfaceClass)),
                 InterfaceProperty(service, CFSTR(kUSBInterfaceSubClass)),
                 InterfaceProperty(service, CFSTR(kUSBInterfaceProtocol))))
        return nullptr;

    IOCFPlugInInterface** plugin = nullptr;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID,
                                          kIOCFPlugInInterfaceID, &plugin, &score) != kIOReturnSuccess ||
        !plugin)
        return nullptr;

    void* raw = nullptr;
    const HRESULT result = (*plugin)->QueryInterface(
        plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), &raw);
    (*plugin)->Release(plugin);
    if (result != S_OK || !raw)
        return nullptr;

    auto handle = static_cast<IOUSBInterfaceInterface300**>(raw);
    UInt16 vendor = 0;
    UInt16 product = 0;
    UInt32 location = 0;
    if ((*handle)->GetDeviceVendor(handle, &vendor) != kIOReturnSuccess ||
        (*handle)->GetDeviceProduct(handle, &product) != kIOReturnSuccess ||
        !IsQuestLinkDevice(vendor, product) ||
        (xrspLocation && ((*handle)->GetLocationID(handle, &location) != kIOReturnSuccess ||
                          !MatchesHighwindLocation(xrspLocation, location))) ||
        (*handle)->USBInterfaceOpen(handle) != kIOReturnSuccess)
    {
        (*handle)->Release(handle);
        return nullptr;
    }
    return handle;
}

bool FindBulkPipes(IOUSBInterfaceInterface300** handle, UInt8& input, UInt8& output)
{
    UInt8 count = 0;
    if ((*handle)->GetNumEndpoints(handle, &count) != kIOReturnSuccess)
        return false;

    // IOKit numbers pipes from one, independently of USB endpoint addresses.
    for (unsigned i = 1; i <= count; ++i)
    {
        UInt8 direction = 0, number = 0, type = 0, interval = 0;
        UInt16 packetSize = 0;
        const auto pipe = static_cast<UInt8>(i);
        if ((*handle)->GetPipeProperties(handle, pipe, &direction, &number, &type,
                                         &packetSize, &interval) != kIOReturnSuccess)
            return false;
        if (type != kUSBBulk)
            continue;
        if (direction == kUSBIn && input == 0)
            input = pipe;
        else if (direction == kUSBOut && output == 0)
            output = pipe;
        else
            return false;
    }
    return input != 0 && output != 0;
}

} // namespace

UsbTransport::~UsbTransport()
{
    Close();
}

bool UsbTransport::Open()
{
    return OpenInterface(0);
}

bool UsbTransport::OpenHighwind(const UsbTransport& xrsp)
{
    if (!xrsp.interface_ || xrsp.highwindLocation_ != 0)
        return false;
    UInt32 location = 0;
    if ((*xrsp.interface_)->GetLocationID(xrsp.interface_, &location) != kIOReturnSuccess || !location)
        return false;
    return OpenInterface(location);
}

bool UsbTransport::OpenInterface(uint32_t xrspLocation)
{
    if (interface_)
        return highwindLocation_ == xrspLocation;

    auto matching = IOServiceMatching(kIOUSBInterfaceClassName);
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (!matching || IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != kIOReturnSuccess)
        return false;

    while (io_service_t service = IOIteratorNext(iterator))
    {
        interface_ = OpenCandidate(service, xrspLocation);
        IOObjectRelease(service);
        if (!interface_)
            continue;
        if (FindBulkPipes(interface_, inputPipe_, outputPipe_))
        {
            highwindLocation_ = xrspLocation;
            break;
        }
        Close();
    }
    IOObjectRelease(iterator);
    return interface_ != nullptr;
}

void UsbTransport::Close()
{
    if (!interface_)
        return;
    (*interface_)->USBInterfaceClose(interface_);
    (*interface_)->Release(interface_);
    interface_ = nullptr;
    highwindLocation_ = 0;
    inputPipe_ = 0;
    outputPipe_ = 0;
}

bool UsbTransport::Write(const uint8_t* data, size_t size, int timeoutMs)
{
    if (!interface_ || !data || size == 0 || size > std::numeric_limits<UInt32>::max())
        return false;

    const UInt32 timeout = std::max(1, timeoutMs); // IOKit treats zero as infinite.
    return (*interface_)->WritePipeTO(interface_, outputPipe_, const_cast<uint8_t*>(data),
                                      static_cast<UInt32>(size), timeout, timeout) == kIOReturnSuccess;
}

int UsbTransport::Read(uint8_t* data, size_t capacity, int timeoutMs)
{
    if (!interface_ || !data || capacity == 0 || capacity > std::numeric_limits<int>::max())
        return -1;

    const UInt32 timeout = std::max(1, timeoutMs);
    UInt32 size = static_cast<UInt32>(capacity);
    const auto result = (*interface_)->ReadPipeTO(interface_, inputPipe_, data, &size, timeout, timeout);
    // On error ReadPipeTO leaves the requested size in place. Never parse those bytes.
    if (result == kIOReturnTimeout || result == kIOUSBTransactionTimeout)
        return 0;
    return result == kIOReturnSuccess && size <= capacity ? static_cast<int>(size) : -1;
}

} // namespace oxrsys::link

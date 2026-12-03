#include "TB4117USBDriver.h"
#include "TB4117USBClient.h"
#include "UVCMode.h"
#include "../Shared/ProbeProtocol.h"

#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IOLib.h>
#include <USBDriverKit/IOUSBHostInterface.h>
#include <USBDriverKit/IOUSBHostPipe.h>
#include <USBDriverKit/USBDriverKit.h>
#include <string.h>

struct TB4117USBDriver_IVars {
    IOUSBHostInterface* interface;
    IOUSBHostPipe* pipe;
    IOBufferMemoryDescriptor* buffer;
    IOAddressSegment range;
    uint64_t info[TB4117InfoCount];
    bool opened;
    bool stopping;
    bool reading;
};

namespace {
constexpr uint8_t ClassInterfaceIn = 0xa1;
constexpr uint8_t ClassInterfaceOut = 0x21;
constexpr uint8_t SetCurrent = 0x01;
constexpr uint8_t GetCurrent = 0x81;
constexpr uint8_t GetLength = 0x85;
constexpr uint16_t Probe = 0x0100;
constexpr uint16_t Commit = 0x0200;
constexpr uint16_t LegacyProbeSize = 26;
constexpr uint16_t MaximumProbeSize = 48;
constexpr uint32_t ControlTimeoutMS = 750;
constexpr uint32_t ReadTimeoutMS = 250;

kern_return_t control(IOUSBHostInterface* interface, uint8_t direction, uint8_t request,
                      uint16_t selector, uint8_t* bytes, uint16_t length) {
    const bool input = direction == ClassInterfaceIn;
    IOBufferMemoryDescriptor* buffer = nullptr;
    auto status = interface->CreateIOBuffer(input ? kIOMemoryDirectionIn : kIOMemoryDirectionOut,
                                            length, &buffer);
    if (status != kIOReturnSuccess || buffer == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    IOAddressSegment range{};
    status = buffer->GetAddressRange(&range);
    if (status == kIOReturnSuccess) {
        status = range.address && range.length >= length ? buffer->SetLength(length) : kIOReturnNoSpace;
    }
    if (status == kIOReturnSuccess) {
        auto* mapped = reinterpret_cast<uint8_t*>(range.address);
        if (!input) {
            memcpy(mapped, bytes, length);
        }
        uint16_t transferred = 0;
        status = interface->DeviceRequest(direction, request, selector, uvc::VideoStreamingInterface,
                                          length, buffer, &transferred, ControlTimeoutMS);
        if (status == kIOReturnSuccess && transferred != length) {
            status = kIOReturnUnderrun;
        }
        if (status == kIOReturnSuccess && input) {
            memcpy(bytes, mapped, length);
        }
    }
    buffer->release();
    return status;
}

kern_return_t negotiate(IOUSBHostInterface* interface, const uvc::Mode& mode,
                        uint16_t length, uint64_t* info) {
    uint8_t bytes[MaximumProbeSize]{};
    bytes[0] = 1; // bmHint: use the requested frame interval
    bytes[2] = mode.format;
    bytes[3] = mode.frame;
    uvc::writeLE32(bytes + 4, mode.interval);

    info[TB4117InfoStage] = TB4117StageProbeSet;
    info[TB4117InfoFormat] = mode.format;
    info[TB4117InfoFrame] = mode.frame;
    info[TB4117InfoInterval] = mode.interval;
    auto status = control(interface, ClassInterfaceOut, SetCurrent, Probe, bytes, length);
    if (status == kIOReturnSuccess) {
        info[TB4117InfoStage] = TB4117StageProbeGet;
        status = control(interface, ClassInterfaceIn, GetCurrent, Probe, bytes, length);
    }
    if (status == kIOReturnSuccess) {
        info[TB4117InfoStage] = TB4117StageCommit;
        info[TB4117InfoFormat] = bytes[2];
        info[TB4117InfoFrame] = bytes[3];
        info[TB4117InfoInterval] = uvc::readLE32(bytes + 4);
        info[TB4117InfoMaxPayload] = uvc::readLE32(bytes + 22);
        status = control(interface, ClassInterfaceOut, SetCurrent, Commit, bytes, length);
    }
    return status;
}

kern_return_t prepareStream(TB4117USBDriver_IVars* state) {
    auto* interface = state->interface;
    auto* info = state->info;
    uvc::Descriptors descriptors{};
    if (const auto* config = interface->CopyConfigurationDescriptor()) {
        const auto* bytes = reinterpret_cast<const uint8_t*>(config);
        descriptors = uvc::parseConfiguration(bytes, uvc::readLE16(bytes + 2));
        IOUSBHostFreeDescriptor(config);
    }

    info[TB4117InfoStage] = TB4117StageFindEndpoint;
    const auto endpoint = descriptors.endpoint ? descriptors.endpoint : uvc::KnownBulkEndpoint;
    info[TB4117InfoEndpoint] = endpoint;
    auto status = interface->CopyPipe(endpoint, &state->pipe);
    if (status != kIOReturnSuccess || state->pipe == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNotFound;
    }

    uint8_t lengthBytes[2]{};
    const auto lengthStatus = control(interface, ClassInterfaceIn, GetLength, Probe, lengthBytes, 2);
    auto length = uvc::readLE16(lengthBytes);
    if (lengthStatus != kIOReturnSuccess || (length != 26 && length != 34 && length != 48)) {
        length = LegacyProbeSize;
    }
    // The first two candidates come from this unit's descriptors. 2/2 is the
    // sequence reported to work on another TB-4117 with the same VID/PID.
    const uvc::Mode candidates[] = {descriptors.yuy2, descriptors.mjpeg, {2, 2, uvc::Interval30FPS}};
    for (const auto& mode : candidates) {
        if (mode.format == 0 || mode.frame == 0) {
            continue;
        }
        status = negotiate(interface, mode, length, info);
        if (status != kIOReturnSuccess && length != LegacyProbeSize) {
            status = negotiate(interface, mode, LegacyProbeSize, info);
        }
        if (status == kIOReturnSuccess) {
            break;
        }
    }
    if (status != kIOReturnSuccess) {
        return status;
    }

    info[TB4117InfoStage] = TB4117StageAllocate;
    status = interface->CreateIOBuffer(kIOMemoryDirectionIn, TB4117PayloadCapacity, &state->buffer);
    if (status != kIOReturnSuccess || state->buffer == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    status = state->buffer->GetAddressRange(&state->range);
    if (status == kIOReturnSuccess) {
        status = state->range.address && state->range.length >= TB4117PayloadCapacity ?
            state->buffer->SetLength(TB4117PayloadCapacity) : kIOReturnNoSpace;
    }
    if (status == kIOReturnSuccess) {
        info[TB4117InfoStage] = TB4117StageStreaming;
    }
    return status;
}
} // namespace

bool TB4117USBDriver::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(TB4117USBDriver_IVars, 1);
    return ivars != nullptr;
}

void TB4117USBDriver::free() {
    if (ivars != nullptr) {
        OSSafeReleaseNULL(ivars->buffer);
        OSSafeReleaseNULL(ivars->pipe);
        OSSafeReleaseNULL(ivars->interface);
        IOSafeDeleteNULL(ivars, TB4117USBDriver_IVars, 1);
    }
    super::free();
}

kern_return_t TB4117USBDriver::Start_Impl(IOService* provider) {
    const auto start = Start(provider, SUPERDISPATCH);
    if (start != kIOReturnSuccess) {
        return start;
    }

    auto* interface = OSDynamicCast(IOUSBHostInterface, provider);
    auto& info = ivars->info;
    info[TB4117InfoStage] = TB4117StageOpen;
    auto status = interface ? interface->Open(this, 0, nullptr) : kIOReturnUnsupported;
    if (status == kIOReturnSuccess) {
        interface->retain();
        ivars->interface = interface;
        ivars->opened = true;
        status = prepareStream(ivars);
        if (status != kIOReturnSuccess) {
            interface->Close(this, 0);
            ivars->opened = false;
        }
    }
    info[TB4117InfoStatus] = static_cast<uint32_t>(status);
    const auto published = RegisterService();
    if (published != kIOReturnSuccess && ivars->opened) {
        interface->Close(this, 0);
        ivars->opened = false;
    }
    return published;
}

kern_return_t TB4117USBDriver::Stop_Impl(IOService* provider) {
    __atomic_store_n(&ivars->stopping, true, __ATOMIC_RELEASE);
    if (ivars->opened) {
        ivars->interface->Close(this, 0);
        ivars->opened = false;
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t TB4117USBDriver::NewUserClient_Impl(uint32_t type, IOUserClient** userClient) {
    if (type != 0 || userClient == nullptr) {
        return kIOReturnBadArgument;
    }
    *userClient = nullptr;
    IOService* service = nullptr;
    const auto status = Create(this, "UserClientProperties", &service);
    if (status != kIOReturnSuccess) {
        return status;
    }
    auto* client = OSDynamicCast(TB4117USBClient, service);
    if (client == nullptr) {
        OSSafeReleaseNULL(service);
        return kIOReturnUnsupported;
    }
    *userClient = client;
    return kIOReturnSuccess;
}

void TB4117USBDriver::CopyStreamInfo(uint64_t* output) {
    // The info is immutable after RegisterService.
    memcpy(output, ivars->info, sizeof(ivars->info));
}

kern_return_t TB4117USBDriver::ReadPayload(void* output, uint32_t* length) {
    *length = 0;
    if (__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    if (ivars->info[TB4117InfoStage] != TB4117StageStreaming) {
        return kIOReturnNotReady;
    }
    if (__atomic_exchange_n(&ivars->reading, true, __ATOMIC_ACQUIRE)) {
        return kIOReturnBusy;
    }

    uint32_t transferred = 0;
    auto status = ivars->pipe->IO(ivars->buffer, TB4117PayloadCapacity, &transferred, ReadTimeoutMS);
    if (transferred > TB4117PayloadCapacity) {
        status = kIOReturnOverrun;
    } else if (transferred != 0 && (status == kIOReturnSuccess || status == kIOReturnUnderrun)) {
        memcpy(output, reinterpret_cast<const void*>(ivars->range.address), transferred);
        *length = transferred;
        status = kIOReturnSuccess;
    }
    __atomic_store_n(&ivars->reading, false, __ATOMIC_RELEASE);
    return status;
}

#include "TB4117USBDriver.h"
#include "TB4117USBClient.h"
#include "../Shared/ProbeProtocol.h"

#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IOLib.h>
#include <USBDriverKit/IOUSBHostInterface.h>
#include <stdint.h>

struct TB4117USBDriver_IVars {
    uint64_t receipt[TB4117ReceiptCount];
};

namespace {

// HCUSBSDK ThermalV2 protocol version. Both transactions are USB IN transfers.
constexpr uint8_t ClassInterfaceIn = 0xa1;
constexpr uint8_t GetLength = 0x85;
constexpr uint8_t GetCurrent = 0x81;
constexpr uint16_t VersionSelector = 0x0400;
constexpr uint16_t ExtensionUnitOnControlInterface = 0x0a00;
constexpr uint16_t ResponseSize = 4;
constexpr uint32_t TimeoutMilliseconds = 750;

kern_return_t readVersionField(IOUSBHostInterface* interface, uint8_t request,
                               uint32_t& value, uint16_t& transferred) {
    IOBufferMemoryDescriptor* buffer = nullptr;
    auto status = interface->CreateIOBuffer(kIOMemoryDirectionIn, ResponseSize, &buffer);
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (buffer == nullptr) {
        return kIOReturnNoMemory;
    }

    IOAddressSegment range{};
    status = buffer->GetAddressRange(&range);
    if (status == kIOReturnSuccess && (range.address == 0 || range.length < ResponseSize)) {
        status = kIOReturnNoSpace;
    }
    if (status == kIOReturnSuccess) {
        status = buffer->SetLength(ResponseSize);
    }
    if (status == kIOReturnSuccess) {
        status = interface->DeviceRequest(ClassInterfaceIn, request, VersionSelector,
                                          ExtensionUnitOnControlInterface, ResponseSize, buffer,
                                          &transferred, TimeoutMilliseconds);
    }
    if (status == kIOReturnSuccess) {
        if (transferred <= ResponseSize) {
            const auto* bytes = reinterpret_cast<const uint8_t*>(range.address);
            for (uint16_t offset = 0; offset < transferred; ++offset) {
                value |= static_cast<uint32_t>(bytes[offset]) << (8 * offset);
            }
        }
        if (transferred != ResponseSize) {
            status = kIOReturnUnderrun;
        }
    }
    buffer->release();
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
    IOSafeDeleteNULL(ivars, TB4117USBDriver_IVars, 1);
    super::free();
}

kern_return_t TB4117USBDriver::Start_Impl(IOService* provider) {
    const auto start = Start(provider, SUPERDISPATCH);
    if (start != kIOReturnSuccess) {
        return start;
    }

    auto* interface = OSDynamicCast(IOUSBHostInterface, provider);
    auto& receipt = ivars->receipt;
    receipt[TB4117ReceiptStage] = TB4117StageOpen;
    auto status = interface ? interface->Open(this, 0, nullptr) : kIOReturnUnsupported;
    if (status == kIOReturnSuccess) {
        uint16_t transferred = 0;
        uint32_t reportedLength = 0;
        receipt[TB4117ReceiptStage] = TB4117StageReadLength;
        status = readVersionField(interface, GetLength, reportedLength, transferred);
        receipt[TB4117ReceiptDeclaredLength] = reportedLength;
        receipt[TB4117ReceiptReceivedLength] = transferred;

        if (status == kIOReturnSuccess && reportedLength == ResponseSize) {
            uint32_t version = 0;
            transferred = 0;
            receipt[TB4117ReceiptStage] = TB4117StageReadVersion;
            status = readVersionField(interface, GetCurrent, version, transferred);
            receipt[TB4117ReceiptReceivedLength] = transferred;
            receipt[TB4117ReceiptVersion] = version;
            if (status == kIOReturnSuccess) {
                receipt[TB4117ReceiptStage] = TB4117StageComplete;
            }
        } else if (status == kIOReturnSuccess) {
            status = kIOReturnBadArgument;
        }
        interface->Close(this, 0);
    }
    receipt[TB4117ReceiptStatus] = static_cast<uint32_t>(status);
    return RegisterService();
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

void TB4117USBDriver::CopyReceipt(uint64_t* output) {
    // Start publishes the service only after it has finished writing this snapshot.
    for (unsigned index = 0; index < TB4117ReceiptCount; ++index) {
        output[index] = ivars->receipt[index];
    }
}

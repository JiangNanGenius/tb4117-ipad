#include "TB4117USBClient.h"
#include "TB4117USBDriver.h"
#include "../Shared/ProbeProtocol.h"

#include <DriverKit/IOLib.h>
#include <DriverKit/IOMemoryDescriptor.h>
#include <DriverKit/IOMemoryMap.h>

struct TB4117USBClient_IVars {
    TB4117USBDriver* driver;
};

bool TB4117USBClient::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(TB4117USBClient_IVars, 1);
    return ivars != nullptr;
}

void TB4117USBClient::free() {
    if (ivars != nullptr) {
        OSSafeReleaseNULL(ivars->driver);
        IOSafeDeleteNULL(ivars, TB4117USBClient_IVars, 1);
    }
    super::free();
}

kern_return_t TB4117USBClient::Start_Impl(IOService* provider) {
    auto* driver = OSDynamicCast(TB4117USBDriver, provider);
    if (driver == nullptr) {
        return kIOReturnUnsupported;
    }
    const auto status = Start(provider, SUPERDISPATCH);
    if (status == kIOReturnSuccess) {
        driver->retain();
        ivars->driver = driver;
    }
    return status;
}

kern_return_t TB4117USBClient::ExternalMethod(uint64_t selector,
                                             IOUserClientMethodArguments* arguments,
                                             const IOUserClientMethodDispatch*,
                                             OSObject*, void*) {
    static const IOUserClientMethodDispatch methods[] = {
        {
            .function = &TB4117USBClient::SendStreamInfo,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117InfoCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendPayload,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = 1,
            .checkStructureOutputSize = TB4117PayloadCapacity,
        },
    };
    if (arguments == nullptr || selector >= sizeof(methods) / sizeof(methods[0])) {
        return kIOReturnUnsupported;
    }
    return super::ExternalMethod(selector, arguments, &methods[selector], this, nullptr);
}

kern_return_t TB4117USBClient::SendStreamInfo(OSObject* target, void*,
                                             IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    client->ivars->driver->CopyStreamInfo(arguments->scalarOutput);
    return kIOReturnSuccess;
}

kern_return_t TB4117USBClient::SendPayload(OSObject* target, void*,
                                           IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    auto* descriptor = arguments->structureOutputDescriptor;
    if (client == nullptr || client->ivars->driver == nullptr || descriptor == nullptr ||
        arguments->structureOutputMaximumSize != TB4117PayloadCapacity || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }

    IOMemoryMap* map = nullptr;
    auto status = descriptor->CreateMapping(0, 0, 0, TB4117PayloadCapacity, 0, &map);
    if (status != kIOReturnSuccess || map == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    const auto address = map->GetAddress();
    uint32_t length = 0;
    status = address && map->GetLength() >= TB4117PayloadCapacity ?
        client->ivars->driver->ReadPayload(reinterpret_cast<void*>(address), &length) : kIOReturnNoSpace;
    arguments->scalarOutput[0] = length;
    map->release();
    return status;
}

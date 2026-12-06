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
            .function = &TB4117USBClient::BeginVideoSetup,
            .checkCompletionExists = false,
            .checkScalarInputCount = 1,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = 0,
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
        {
            .function = &TB4117USBClient::HandleCameraSetting,
            .checkCompletionExists = false,
            .checkScalarInputCount = 2,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = 1,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendPayload,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = 1,
            .checkStructureOutputSize = TB4117ThermalCapacity,
        },
        {
            .function = &TB4117USBClient::SendVideoStatus,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117InfoCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendHotspot,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117HotspotResultCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendPayload,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117SnapshotResultCount,
            .checkStructureOutputSize = TB4117ThermalCapacity,
        },
        {
            .function = &TB4117USBClient::HandleDetailedSetting,
            .checkCompletionExists = false,
            .checkScalarInputCount = 2,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117ControlResultCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendTemperatures,
            .checkCompletionExists = false,
            .checkScalarInputCount = 1,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117TemperatureResultCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendThermalChannel,
            .checkCompletionExists = false,
            .checkScalarInputCount = 1,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117ChannelResultCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendThermalAttempt,
            .checkCompletionExists = false,
            .checkScalarInputCount = 1,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117AttemptResultCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::ResetVideoLink,
            .checkCompletionExists = false,
            .checkScalarInputCount = 0,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = 0,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendUVCDescriptor,
            .checkCompletionExists = false,
            .checkScalarInputCount = 1,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117DescriptorResultCount,
            .checkStructureOutputSize = 0,
        },
        {
            .function = &TB4117USBClient::SendPayload,
            .checkCompletionExists = false,
            .checkScalarInputCount = 2,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117SnapshotResultCount,
            .checkStructureOutputSize = TB4117PayloadCapacity,
        },
        {
            .function = &TB4117USBClient::SendRegion,
            .checkCompletionExists = false,
            .checkScalarInputCount = 4,
            .checkStructureInputSize = 0,
            .checkScalarOutputCount = TB4117HotspotResultCount,
            .checkStructureOutputSize = 0,
        },
    };
    static_assert(sizeof(methods) / sizeof(methods[0]) == TB4117UserClientMethodCount);
    if (arguments == nullptr || selector >= TB4117UserClientMethodCount) {
        return kIOReturnUnsupported;
    }
    return super::ExternalMethod(selector, arguments, &methods[selector], this, nullptr);
}

kern_return_t TB4117USBClient::BeginVideoSetup(OSObject* target, void*,
                                              IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr ||
        arguments->scalarInput == nullptr || arguments->scalarInput[0] >= TB4117VideoProfileCount) {
        return kIOReturnBadArgument;
    }
    return client->ivars->driver->StartVideo(static_cast<unsigned>(arguments->scalarInput[0]));
}

kern_return_t TB4117USBClient::SendVideoStatus(OSObject* target, void*,
                                             IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    client->ivars->driver->CopyVideoStatus(arguments->scalarOutput);
    return kIOReturnSuccess;
}

kern_return_t TB4117USBClient::ResetVideoLink(OSObject* target, void*, IOUserClientMethodArguments*) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr) return kIOReturnBadArgument;
    return client->ivars->driver->RequestVideoLinkReset();
}

kern_return_t TB4117USBClient::SendUVCDescriptor(OSObject* target, void*, IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarInput == nullptr ||
        arguments->scalarOutput == nullptr) return kIOReturnBadArgument;
    return client->ivars->driver->CopyUVCDescriptor(arguments->scalarInput[0], arguments->scalarOutput);
}

kern_return_t TB4117USBClient::HandleCameraSetting(OSObject* target, void*,
                                                    IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarInput == nullptr ||
        arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    return client->ivars->driver->CameraSetting(arguments->scalarInput[0], arguments->scalarInput[1],
                                                arguments->scalarOutput);
}

kern_return_t TB4117USBClient::HandleDetailedSetting(OSObject* target, void*,
                                                     IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr ||
        arguments->scalarInput == nullptr || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    client->ivars->driver->ReadWriteCameraSetting(arguments->scalarInput[0], arguments->scalarInput[1],
                                                arguments->scalarOutput);
    return kIOReturnSuccess;
}

kern_return_t TB4117USBClient::SendHotspot(OSObject* target, void*, IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    return client->ivars->driver->ReadHotspot(arguments->scalarOutput);
}

kern_return_t TB4117USBClient::SendTemperatures(OSObject* target, void*, IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr ||
        arguments->scalarInput == nullptr || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    return client->ivars->driver->ReadTemperatures(arguments->scalarInput[0], arguments->scalarOutput);
}

kern_return_t TB4117USBClient::SendRegion(OSObject* target, void*, IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarInput == nullptr ||
        arguments->scalarOutput == nullptr) return kIOReturnBadArgument;
    return client->ivars->driver->ReadRegion(arguments->scalarInput, arguments->scalarOutput);
}

kern_return_t TB4117USBClient::SendThermalChannel(OSObject* target, void*, IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarInput == nullptr ||
        arguments->scalarInput[0] > 1 || arguments->scalarOutput == nullptr) return kIOReturnBadArgument;
    client->ivars->driver->ProbeThermalChannel(arguments->scalarInput[0] == 1, arguments->scalarOutput);
    return kIOReturnSuccess;
}

kern_return_t TB4117USBClient::SendThermalAttempt(OSObject* target, void*, IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || client->ivars->driver == nullptr || arguments->scalarInput == nullptr ||
        arguments->scalarOutput == nullptr) return kIOReturnBadArgument;
    return client->ivars->driver->CopyThermalAttempt(arguments->scalarInput[0], arguments->scalarOutput);
}

kern_return_t TB4117USBClient::SendPayload(OSObject* target, void*,
                                           IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    auto* descriptor = arguments->structureOutputDescriptor;
    const auto capacity = arguments->structureOutputMaximumSize;
    const bool maintenance = arguments->selector == TB4117RunMaintenance;
    if (client == nullptr || client->ivars->driver == nullptr || descriptor == nullptr ||
        (capacity != TB4117PayloadCapacity && capacity != TB4117ThermalCapacity) ||
        (maintenance && (arguments->scalarInput == nullptr || capacity != TB4117PayloadCapacity)) ||
        arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }

    IOMemoryMap* map = nullptr;
    auto status = descriptor->CreateMapping(0, 0, 0, capacity, 0, &map);
    if (status != kIOReturnSuccess || map == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    const auto address = map->GetAddress();
    uint32_t length = 0;
    const bool detailed = maintenance || arguments->selector == TB4117CaptureThermalDetailed;
    status = kIOReturnNoSpace;
    auto* details = detailed ? arguments->scalarOutput : nullptr;
    if (details != nullptr) {
        details[TB4117SnapshotStage] = TB4117SnapshotClient;
        details[TB4117SnapshotDetail] = 0;
        details[TB4117SnapshotDeviceError] = UINT32_MAX;
    }
    if (address && map->GetLength() >= capacity) {
        auto* output = reinterpret_cast<uint8_t*>(address);
        status = maintenance ? client->ivars->driver->RunMaintenance(arguments->scalarInput[0], arguments->scalarInput[1],
                                                                      output, &length, details) :
            capacity == TB4117ThermalCapacity ?
            client->ivars->driver->CaptureThermal(output, &length, details) :
            client->ivars->driver->ReadPayload(output, &length);
    }
    map->release();
    arguments->scalarOutput[0] = length;
    if (!detailed) {
        return status;
    }
    details[TB4117SnapshotStatus] = static_cast<uint32_t>(status);
    return kIOReturnSuccess;
}

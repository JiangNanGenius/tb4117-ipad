#include "USBProbeBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>

static io_service_t matchMarkedDriver(void) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOUserService");
    if (matching == NULL) {
        return IO_OBJECT_NULL;
    }
    const void* keys[] = {CFSTR(TB4117_SERVICE_PROPERTY)};
    const void* values[] = {CFSTR(TB4117_DRIVER_NAME)};
    CFDictionaryRef properties = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (properties == NULL) {
        CFRelease(matching);
        return IO_OBJECT_NULL;
    }
    CFDictionarySetValue(matching, CFSTR("IOPropertyMatch"), properties);
    CFRelease(properties);
    return IOServiceGetMatchingService(kIOMainPortDefault, matching);
}

static uint32_t registryNumber(io_service_t entry, CFStringRef key, uint32_t missing) {
    CFTypeRef property = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    int number = 0;
    const Boolean valid = property != NULL && CFGetTypeID(property) == CFNumberGetTypeID() &&
        CFNumberGetValue((CFNumberRef)property, kCFNumberIntType, &number) && number >= 0;
    if (property != NULL) {
        CFRelease(property);
    }
    return valid ? (uint32_t)number : missing;
}

static void checkInterfaceChildren(io_service_t device, TB4117USBRegistryInfo* result) {
    io_iterator_t children = IO_OBJECT_NULL;
    kern_return_t status = IORegistryEntryGetChildIterator(device, "IOService", &children);
    if (status != KERN_SUCCESS) {
        result->interfaceQueryStatus = (uint32_t)status;
        return;
    }

    io_service_t child;
    while ((child = IOIteratorNext(children)) != IO_OBJECT_NULL) {
        if (IOObjectConformsTo(child, "IOUSBHostInterface")) {
            result->interfaces++;
            if (registryNumber(child, CFSTR("bInterfaceNumber"), UINT32_MAX) == 1) {
                result->videoInterface = 1;
                io_iterator_t clients = IO_OBJECT_NULL;
                if (IORegistryEntryGetChildIterator(child, "IOService", &clients) == KERN_SUCCESS) {
                    io_service_t activeClient = IOIteratorNext(clients);
                    if (activeClient != IO_OBJECT_NULL) {
                        IOObjectGetClass(activeClient, result->videoInterfaceClient);
                        IOObjectRelease(activeClient);
                    }
                    IOObjectRelease(clients);
                }
            }
        }
        IOObjectRelease(child);
    }
    IOObjectRelease(children);
}

TB4117USBRegistryInfo TB4117CheckUSBRegistry(void) {
    TB4117USBRegistryInfo result = {0};
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    if (matching == NULL) {
        result.status = (uint32_t)kIOReturnNoMemory;
        return result;
    }
    int vendor = 0x2bdf;
    int product = 0x0101;
    CFNumberRef vendorNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vendor);
    CFNumberRef productNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &product);
    if (vendorNumber == NULL || productNumber == NULL) {
        if (vendorNumber != NULL) { CFRelease(vendorNumber); }
        if (productNumber != NULL) { CFRelease(productNumber); }
        CFRelease(matching);
        result.status = (uint32_t)kIOReturnNoMemory;
        return result;
    }
    CFDictionarySetValue(matching, CFSTR("idVendor"), vendorNumber);
    CFDictionarySetValue(matching, CFSTR("idProduct"), productNumber);
    CFRelease(productNumber);
    CFRelease(vendorNumber);

    io_iterator_t iterator = IO_OBJECT_NULL;
    result.status = (uint32_t)IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (result.status == 0 && iterator != IO_OBJECT_NULL) {
        io_service_t device = IOIteratorNext(iterator);
        if (device != IO_OBJECT_NULL) {
            result.found = 1;
            IORegistryEntryGetRegistryEntryID(device, &result.entryID);
            result.configuration = registryNumber(device, CFSTR("bConfigurationValue"), UINT32_MAX);
            checkInterfaceChildren(device, &result);
            IOObjectRelease(device);
        }
        IOObjectRelease(iterator);
    }
    return result;
}

TB4117StreamInfo TB4117Connect(uint32_t* connection) {
    *connection = IO_OBJECT_NULL;
    TB4117StreamInfo result = {.hostStage = TB4117HostMatch};
    CFMutableDictionaryRef matching = IOServiceNameMatching(TB4117_DRIVER_NAME);
    if (matching == NULL) {
        result.hostStatus = (uint32_t)kIOReturnNoMemory;
        return result;
    }
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        service = matchMarkedDriver();
    }
    if (service == IO_OBJECT_NULL) {
        result.hostStatus = (uint32_t)kIOReturnNoDevice;
        return result;
    }

    result.hostStage = TB4117HostOpen;
    IORegistryEntryGetRegistryEntryID(service, &result.serviceEntryID);
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, connection);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS) {
        result.hostStatus = (uint32_t)status;
        return result;
    }

    result.hostStage = TB4117HostComplete;
    return result;
}

uint32_t TB4117RequestVideo(uint32_t connection, uint32_t startingIndex) {
    const uint64_t input = startingIndex;
    uint32_t count = 0;
    return (uint32_t)IOConnectCallScalarMethod(connection, TB4117StartVideo, &input, 1, NULL, &count);
}

uint32_t TB4117RequestVideoLinkReset(uint32_t connection) {
    uint32_t count = 0;
    return (uint32_t)IOConnectCallScalarMethod(connection, TB4117ResetVideoLink, NULL, 0, NULL, &count);
}

TB4117StreamInfo TB4117CopyVideoStatus(uint32_t connection) {
    TB4117StreamInfo result = {.hostStage = TB4117HostRead};
    uint64_t values[TB4117InfoCount] = {0};
    uint32_t count = TB4117InfoCount;
    const kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ReadVideoStatus, NULL, 0, values, &count);
    if (status != KERN_SUCCESS || count != TB4117InfoCount) {
        result.hostStatus = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun);
        return result;
    }
    if (values[TB4117InfoVersion] < TB4117StreamProtocolMinimum || values[TB4117InfoVersion] > TB4117DriverProtocolVersion) {
        result.hostStatus = (uint32_t)kIOReturnUnsupported;
        return result;
    }

    result.hostStage = TB4117HostComplete;
    result.usbStage = (uint32_t)values[TB4117InfoStage];
    result.usbStatus = (uint32_t)values[TB4117InfoStatus];
    result.endpoint = (uint32_t)values[TB4117InfoEndpoint];
    result.format = (uint32_t)values[TB4117InfoFormat];
    result.frame = (uint32_t)values[TB4117InfoFrame];
    result.interval = (uint32_t)values[TB4117InfoInterval];
    result.maxPayload = (uint32_t)values[TB4117InfoMaxPayload];
    result.configuration = (uint32_t)values[TB4117InfoConfiguration];
    result.committed = (uint32_t)values[TB4117InfoCommitted];
    result.profileIndex = (uint32_t)values[TB4117InfoProfileIndex];
    result.controlLength = (uint32_t)values[TB4117InfoControlLength];
    result.firstProbeError = (uint32_t)values[TB4117InfoFirstProbeError];
    result.setupState = (uint32_t)values[TB4117InfoSetupState];
    result.operation = (uint32_t)values[TB4117InfoOperation];
    result.protocolVersion = (uint32_t)values[TB4117InfoVersion];
    return result;
}

TB4117UVCDescriptor TB4117CopyUVCDescriptor(uint32_t connection, uint32_t index) {
    const uint64_t input = index;
    uint64_t values[TB4117DescriptorResultCount] = {0};
    uint32_t count = TB4117DescriptorResultCount;
    const kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ReadUVCDescriptor, &input, 1, values, &count);
    if (status != KERN_SUCCESS || count != TB4117DescriptorResultCount) {
        return (TB4117UVCDescriptor){.status = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun)};
    }
    const uint64_t device = values[TB4117DescriptorDevice], unit = values[TB4117DescriptorUnit];
    return (TB4117UVCDescriptor){.deviceRevision = (uint16_t)device, .uvcVersion = (uint16_t)(device >> 16),
        .processingUnit = (uint8_t)(device >> 32), .processingControls = (uint8_t)(device >> 40),
        .unitCount = (uint8_t)(device >> 48), .unit = (uint8_t)unit,
        .declaredControls = (uint8_t)(unit >> 8), .controlBytes = (uint8_t)(unit >> 16),
        .selectors = values[TB4117DescriptorSelectors], .guidFirst = values[TB4117DescriptorGUIDFirst],
        .guidLast = values[TB4117DescriptorGUIDLast]};
}

static uint32_t requireControlProtocol(uint32_t connection, uint32_t minimum, uint32_t* stage) {
    // An older extension can stay loaded across an IPA update. Reading this status
    // only copies driver state and cannot start the previous USB control handshake.
    const TB4117StreamInfo driver = TB4117CopyVideoStatus(connection);
    if (driver.hostStatus != 0) return driver.hostStatus;
    if (driver.protocolVersion >= minimum) return 0;
    if (stage != NULL) *stage = TB4117ControlOldDriver;
    return (uint32_t)kIOReturnUnsupported;
}

static uint32_t controlDriverStatus(uint32_t connection) {
    return requireControlProtocol(connection, TB4117ControlsProtocolMinimum, NULL);
}

static TB4117PayloadResult readPayload(uint32_t connection, uint32_t selector, void* bytes, size_t capacity) {
    if (bytes == NULL) {
        return (TB4117PayloadResult){.status = (uint32_t)kIOReturnBadArgument};
    }
    uint64_t length = 0;
    uint32_t scalarCount = 1;
    size_t outputSize = capacity;
    kern_return_t status = IOConnectCallMethod(connection, selector,
                                              NULL, 0, NULL, 0, &length, &scalarCount,
                                              bytes, &outputSize);
    if (status == KERN_SUCCESS && (scalarCount != 1 || length > capacity || length > outputSize)) {
        status = kIOReturnOverrun;
    }
    return (TB4117PayloadResult){
        .status = (uint32_t)status,
        .length = status == KERN_SUCCESS ? (uint32_t)length : 0,
        .retry = status == kIOReturnTimeout || status == kIOReturnUnderrun || status == kIOReturnBusy
    };
}

TB4117PayloadResult TB4117ReadPayload(uint32_t connection, void* bytes, size_t capacity) {
    if (capacity != TB4117PayloadCapacity) {
        return (TB4117PayloadResult){.status = (uint32_t)kIOReturnBadArgument};
    }
    return readPayload(connection, TB4117ReadVideoPayload, bytes, capacity);
}

TB4117SnapshotResult TB4117ReadThermal(uint32_t connection, void* bytes, size_t capacity) {
    TB4117SnapshotResult result = {.stage = TB4117SnapshotClient, .deviceError = UINT32_MAX};
    if (bytes == NULL || capacity != TB4117ThermalCapacity) {
        result.status = (uint32_t)kIOReturnBadArgument;
        return result;
    }
    result.status = controlDriverStatus(connection);
    if (result.status != 0) {
        if (result.status == (uint32_t)kIOReturnUnsupported) result.stage = TB4117SnapshotLegacy;
        return result;
    }
    uint64_t values[TB4117SnapshotResultCount] = {0};
    uint32_t count = TB4117SnapshotResultCount;
    size_t outputSize = capacity;
    const kern_return_t status = IOConnectCallMethod(connection, TB4117CaptureThermalDetailed,
                                                     NULL, 0, NULL, 0, values, &count, bytes, &outputSize);
    if (status != KERN_SUCCESS) {
        result.status = (uint32_t)status;
        return result;
    }
    if (count != TB4117SnapshotResultCount || values[TB4117SnapshotLength] > capacity ||
        values[TB4117SnapshotLength] > outputSize) {
        result.status = (uint32_t)kIOReturnOverrun;
        return result;
    }
    result.status = (uint32_t)values[TB4117SnapshotStatus];
    result.length = (uint32_t)values[TB4117SnapshotLength];
    result.stage = (uint32_t)values[TB4117SnapshotStage];
    result.detail = (uint32_t)values[TB4117SnapshotDetail];
    result.deviceError = (uint32_t)values[TB4117SnapshotDeviceError];
    return result;
}

TB4117SnapshotResult TB4117DeviceMaintenance(uint32_t connection, uint32_t action, uint64_t value,
                                             void* bytes, size_t capacity) {
    TB4117SnapshotResult result = {.stage = TB4117SnapshotClient, .deviceError = UINT32_MAX};
    if (bytes == NULL || capacity != TB4117PayloadCapacity || action >= TB4117MaintenanceCommandCount) {
        result.status = (uint32_t)kIOReturnBadArgument;
        return result;
    }
    const TB4117StreamInfo info = TB4117CopyVideoStatus(connection);
    if (info.hostStatus != 0 || info.protocolVersion < TB4117MaintenanceProtocolMinimum) {
        result.status = info.hostStatus != 0 ? info.hostStatus : (uint32_t)kIOReturnUnsupported;
        result.stage = TB4117SnapshotLegacy;
        return result;
    }
    const uint64_t input[] = {action, value};
    uint64_t values[TB4117SnapshotResultCount] = {0};
    uint32_t count = TB4117SnapshotResultCount;
    size_t size = capacity;
    const kern_return_t status = IOConnectCallMethod(connection, TB4117RunMaintenance, input, 2,
                                                   NULL, 0, values, &count, bytes, &size);
    if (status != KERN_SUCCESS || count != TB4117SnapshotResultCount ||
        values[TB4117SnapshotLength] > size || values[TB4117SnapshotLength] > capacity) {
        result.status = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun);
        return result;
    }
    result.status = (uint32_t)values[TB4117SnapshotStatus];
    result.length = (uint32_t)values[TB4117SnapshotLength];
    result.stage = (uint32_t)values[TB4117SnapshotStage];
    result.detail = (uint32_t)values[TB4117SnapshotDetail];
    return result;
}

static TB4117SettingResult cameraSetting(uint32_t connection, uint32_t setting, uint64_t request) {
    const uint32_t driverStatus = controlDriverStatus(connection);
    if (driverStatus != 0) return (TB4117SettingResult){.status = driverStatus};
    const uint64_t input[] = {setting, request};
    uint64_t output = 0;
    uint32_t count = 1;
    kern_return_t status = IOConnectCallScalarMethod(connection, TB4117CameraSetting, input, 2, &output, &count);
    if (status == KERN_SUCCESS && (count != 1 || output > UINT32_MAX)) {
        status = kIOReturnUnderrun;
    }
    return (TB4117SettingResult){.status = (uint32_t)status, .value = (uint32_t)output};
}

TB4117SettingResult TB4117ReadSetting(uint32_t connection, uint32_t setting) {
    return cameraSetting(connection, setting, UINT64_MAX);
}

TB4117SettingResult TB4117WriteSetting(uint32_t connection, uint32_t setting, uint32_t value) {
    return cameraSetting(connection, setting, value);
}

TB4117ControlResult TB4117ProbeControl(uint32_t connection, uint32_t setting, int32_t value, uint32_t transport) {
    TB4117ControlResult result = {.deviceError = UINT32_MAX};
    const uint32_t minimum = TB4117MinimumSettingProtocol(setting, transport == TB4117ControlThermalLegacy && value == -1);
    result.status = requireControlProtocol(connection, minimum, &result.stage);
    if (result.status != 0) return result;
    const uint64_t command = transport ? ((uint64_t)transport << 32) | (uint32_t)value : UINT64_MAX;
    const uint64_t input[] = {setting, command};
    uint64_t output[TB4117ControlResultCount] = {0};
    uint32_t count = TB4117ControlResultCount;
    const kern_return_t status = IOConnectCallScalarMethod(connection, TB4117CameraSettingDetailed, input, 2,
                                                          output, &count);
    if (status != KERN_SUCCESS || count != TB4117ControlResultCount) {
        result.status = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun);
        return result;
    }
    result.status = (uint32_t)output[TB4117ControlStatus];
    result.value = (int32_t)output[TB4117ControlValue];
    result.minimum = (int32_t)output[TB4117ControlMinimum];
    result.maximum = (int32_t)output[TB4117ControlMaximum];
    result.increment = (uint32_t)output[TB4117ControlIncrement];
    result.writable = (uint32_t)output[TB4117ControlWritable];
    result.transport = (uint32_t)output[TB4117ControlTransport];
    result.stage = (uint32_t)output[TB4117ControlStage];
    result.detail = (uint32_t)output[TB4117ControlDetail];
    result.sample = (uint32_t)output[TB4117ControlSample];
    result.deviceError = (uint32_t)output[TB4117ControlDeviceError];
    return result;
}

TB4117HotspotResult TB4117QueryHotspot(uint32_t connection) {
    const uint32_t driverStatus = controlDriverStatus(connection);
    if (driverStatus != 0) return (TB4117HotspotResult){.status = driverStatus};
    uint32_t count = TB4117HotspotResultCount;
    uint64_t values[TB4117HotspotResultCount] = {0};
    kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ReadHotspot, NULL, 0, values, &count);
    if (status != KERN_SUCCESS) {
        return (TB4117HotspotResult){.status = (uint32_t)status};
    }
    if (count != TB4117HotspotResultCount || values[0] >= TB4117HotspotWidth ||
        values[1] >= TB4117HotspotHeight || values[2] > UINT32_MAX) {
        return (TB4117HotspotResult){.status = (uint32_t)kIOReturnBadMedia};
    }
    return (TB4117HotspotResult){.x = (uint32_t)values[0], .y = (uint32_t)values[1],
                                .temperatureTenths = (uint32_t)values[2]};
}

TB4117HotspotResult TB4117QueryRegion(uint32_t connection, uint32_t x, uint32_t y, uint32_t width, uint32_t height) {
    const TB4117StreamInfo driver = TB4117CopyVideoStatus(connection);
    if (driver.hostStatus != 0) return (TB4117HotspotResult){.status = driver.hostStatus};
    if (driver.protocolVersion < TB4117MeasurementProtocolMinimum) {
        return (TB4117HotspotResult){.status = (uint32_t)kIOReturnUnsupported};
    }
    const uint64_t bounds[] = {x, y, width, height};
    uint64_t values[TB4117HotspotResultCount] = {0};
    uint32_t count = TB4117HotspotResultCount;
    kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ReadRegion, bounds, 4, values, &count);
    if (status != KERN_SUCCESS) return (TB4117HotspotResult){.status = (uint32_t)status};
    if (count != TB4117HotspotResultCount || values[0] < x || values[0] - x >= width ||
        values[1] < y || values[1] - y >= height || values[2] > UINT32_MAX) {
        return (TB4117HotspotResult){.status = (uint32_t)kIOReturnBadMedia};
    }
    return (TB4117HotspotResult){.x = (uint32_t)values[0], .y = (uint32_t)values[1], .temperatureTenths = (uint32_t)values[2]};
}

TB4117TemperatureResult TB4117QueryTemperatures(uint32_t connection, uint32_t mask) {
    const uint32_t driverStatus = controlDriverStatus(connection);
    if (driverStatus != 0) return (TB4117TemperatureResult){.status = driverStatus};
    uint64_t request = mask;
    uint64_t values[TB4117TemperatureResultCount] = {0};
    uint32_t count = TB4117TemperatureResultCount;
    kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ReadTemperatures, &request, 1, values, &count);
    if ((status == kIOReturnUnsupported || status == kIOReturnBadArgument) && (mask & TB4117MeasureMaximum)) {
        TB4117HotspotResult legacy = TB4117QueryHotspot(connection);
        if (legacy.status == 0) {
            return (TB4117TemperatureResult){.found = TB4117MeasureMaximum, .maximumX = legacy.x,
                .maximumY = legacy.y, .maximumTenths = legacy.temperatureTenths};
        }
    }
    if (status != kIOReturnSuccess) return (TB4117TemperatureResult){.status = (uint32_t)status};
    if (count != TB4117TemperatureResultCount || (values[TB4117TemperatureMask] & ~request) != 0 ||
        values[TB4117MaximumX] > UINT32_MAX || values[TB4117MaximumY] > UINT32_MAX ||
        values[TB4117MaximumTenths] > UINT32_MAX || values[TB4117CenterTenths] > UINT32_MAX) {
        return (TB4117TemperatureResult){.status = (uint32_t)kIOReturnBadMedia};
    }
    return (TB4117TemperatureResult){.found = (uint32_t)values[TB4117TemperatureMask],
        .maximumX = (uint32_t)values[TB4117MaximumX], .maximumY = (uint32_t)values[TB4117MaximumY],
        .maximumTenths = (uint32_t)values[TB4117MaximumTenths], .centerTenths = (uint32_t)values[TB4117CenterTenths]};
}

void TB4117Close(uint32_t connection) {
    if (connection != IO_OBJECT_NULL) {
        IOServiceClose(connection);
    }
}

TB4117ChannelDiagnostics TB4117CheckThermalChannel(uint32_t connection, uint32_t retry) {
    const uint32_t driverStatus = controlDriverStatus(connection);
    if (driverStatus != 0) {
        return (TB4117ChannelDiagnostics){.status = driverStatus,
            .stage = driverStatus == (uint32_t)kIOReturnUnsupported ? TB4117SnapshotLegacy : TB4117SnapshotClient};
    }
    uint64_t argument = retry ? 1 : 0;
    uint32_t count = TB4117ChannelResultCount;
    uint64_t values[TB4117ChannelResultCount] = {0};
    kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ProbeThermalChannel, &argument, 1, values, &count);
    if (status != KERN_SUCCESS || count != TB4117ChannelResultCount) {
        return (TB4117ChannelDiagnostics){.status = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun)};
    }
    return (TB4117ChannelDiagnostics){.status = (uint32_t)values[TB4117ChannelStatus],
        .stage = (uint32_t)values[TB4117ChannelStage], .index = (uint32_t)values[TB4117ChannelIndex],
        .requested = (uint32_t)values[TB4117ChannelRequestSize], .received = (uint32_t)values[TB4117ChannelTransferSize],
        .length = (uint32_t)values[TB4117ChannelAdvertisedSize], .version = (uint32_t)values[TB4117ChannelVersionWord],
        .firstStatus = (uint32_t)values[TB4117ChannelFirstStatus], .flags = (uint32_t)values[TB4117ChannelFlags],
        .interfaceStatus = (uint32_t)(values[TB4117ChannelIndex] >> 32),
        .lengthStatus = (uint32_t)(values[TB4117ChannelTransferSize] >> 32),
        .versionStatus = (uint32_t)(values[TB4117ChannelVersionWord] >> 32),
        .versionRequested = (uint16_t)(values[TB4117ChannelRequestSize] >> 32),
        .versionReceived = (uint16_t)(values[TB4117ChannelRequestSize] >> 48)};
}

TB4117ControlAttempt TB4117ReadControlAttempt(uint32_t connection, uint32_t index) {
    const uint64_t argument = index;
    const TB4117StreamInfo driver = TB4117CopyVideoStatus(connection);
    if (driver.hostStatus != 0) return (TB4117ControlAttempt){.status = driver.hostStatus};
    const uint32_t expected = driver.protocolVersion >= TB4117MaintenanceProtocolMinimum ? TB4117AttemptResultCount : 3;
    uint32_t count = expected;
    uint64_t values[TB4117AttemptResultCount] = {0};
    const kern_return_t status = IOConnectCallScalarMethod(connection, TB4117ProbeThermalAttempt, &argument, 1, values, &count);
    if (status != KERN_SUCCESS || count != expected) {
        return (TB4117ControlAttempt){.status = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun)};
    }
    const uint64_t request = values[TB4117AttemptRequest], wire = values[TB4117AttemptWire];
    return (TB4117ControlAttempt){.usbStatus = (uint32_t)(wire >> 32), .bytes = values[TB4117AttemptBytes],
        .moreBytes = values[TB4117AttemptMoreBytes],
        .selector = (uint16_t)(request >> 32), .requested = (uint16_t)(request >> 48), .received = (uint16_t)wire,
        .request = (uint8_t)request, .type = (uint8_t)(request >> 8), .phase = (uint8_t)(request >> 16),
        .viaInterface = (uint8_t)(request >> 24), .updated = (uint8_t)(wire >> 16)};
}

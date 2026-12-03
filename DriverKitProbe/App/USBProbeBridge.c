#include "USBProbeBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>

static io_service_t matchMarkedDriver(CFStringRef route) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOUserService");
    if (matching == NULL) {
        return IO_OBJECT_NULL;
    }
    const void* keys[] = {CFSTR(TB4117_SERVICE_PROPERTY), CFSTR(TB4117_ROUTE_PROPERTY)};
    const void* values[] = {CFSTR(TB4117_DRIVER_NAME), route};
    CFDictionaryRef properties = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2,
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
            result.configuration = registryNumber(device, CFSTR("bConfigurationValue"), 0);
            checkInterfaceChildren(device, &result);
            IOObjectRelease(device);
        }
        IOObjectRelease(iterator);
    }
    return result;
}

static TB4117StreamInfo openRoute(const char* name, CFStringRef route, uint32_t routeID, uint32_t* connection) {
    *connection = IO_OBJECT_NULL;
    TB4117StreamInfo result = {.hostStage = TB4117HostMatch, .route = routeID};
    CFMutableDictionaryRef matching = IOServiceNameMatching(name);
    if (matching == NULL) {
        result.hostStatus = (uint32_t)kIOReturnNoMemory;
        return result;
    }
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        service = matchMarkedDriver(route);
    }
    if (service == IO_OBJECT_NULL) {
        result.hostStatus = (uint32_t)kIOReturnNoDevice;
        return result;
    }

    result.hostStage = TB4117HostOpen;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, connection);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS) {
        result.hostStatus = (uint32_t)status;
        return result;
    }

    result.hostStage = TB4117HostRead;
    uint64_t values[TB4117InfoCount] = {0};
    uint32_t count = TB4117InfoCount;
    status = IOConnectCallScalarMethod(*connection, TB4117ReadStreamInfo, NULL, 0, values, &count);
    if (status != KERN_SUCCESS || count != TB4117InfoCount) {
        result.hostStatus = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun);
        TB4117Close(*connection);
        *connection = IO_OBJECT_NULL;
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
    result.route = (uint32_t)values[TB4117InfoRoute];
    return result;
}

TB4117StreamInfo TB4117Open(uint32_t* connection) {
    uint32_t primaryConnection = IO_OBJECT_NULL;
    TB4117StreamInfo primary = openRoute(TB4117_DRIVER_NAME, CFSTR("interface"),
                                         TB4117RouteInterface, &primaryConnection);
    if (primary.hostStage == TB4117HostComplete && primary.usbStage == TB4117StageStreaming &&
        primary.usbStatus == 0) {
        *connection = primaryConnection;
        return primary;
    }
    TB4117Close(primaryConnection);

    uint32_t deviceConnection = IO_OBJECT_NULL;
    TB4117StreamInfo backup = openRoute(TB4117_DEVICE_SERVICE_NAME, CFSTR("device"),
                                        TB4117RouteDevice, &deviceConnection);
    if (backup.hostStage == TB4117HostComplete && backup.usbStage == TB4117StageStreaming &&
        backup.usbStatus == 0) {
        *connection = deviceConnection;
        return backup;
    }
    TB4117Close(deviceConnection);
    *connection = IO_OBJECT_NULL;

    TB4117StreamInfo selected = primary.hostStage >= backup.hostStage ? primary : backup;
    selected.interfaceRouteStatus = primary.hostStage == TB4117HostComplete ? primary.usbStatus : primary.hostStatus;
    selected.deviceRouteStatus = backup.hostStage == TB4117HostComplete ? backup.usbStatus : backup.hostStatus;
    selected.otherRouteStage = selected.route == TB4117RouteInterface ? backup.hostStage : primary.hostStage;
    selected.otherUSBStage = selected.route == TB4117RouteInterface ? backup.usbStage : primary.usbStage;
    return selected;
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

TB4117PayloadResult TB4117ReadThermal(uint32_t connection, void* bytes, size_t capacity) {
    if (capacity != TB4117ThermalCapacity) {
        return (TB4117PayloadResult){.status = (uint32_t)kIOReturnBadArgument};
    }
    return readPayload(connection, TB4117CaptureThermal, bytes, capacity);
}

static TB4117SettingResult cameraSetting(uint32_t connection, uint32_t setting, uint64_t request) {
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

void TB4117Close(uint32_t connection) {
    if (connection != IO_OBJECT_NULL) {
        IOServiceClose(connection);
    }
}

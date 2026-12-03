#include "USBProbeBridge.h"

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>

TB4117StreamInfo TB4117Open(uint32_t* connection) {
    *connection = IO_OBJECT_NULL;
    TB4117StreamInfo result = {.hostStage = TB4117HostMatch};
    CFMutableDictionaryRef matching = IOServiceNameMatching(TB4117_DRIVER_NAME);
    if (matching == NULL) {
        result.hostStatus = (uint32_t)kIOReturnNoMemory;
        return result;
    }
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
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
    return result;
}

TB4117PayloadResult TB4117ReadPayload(uint32_t connection, void* bytes, size_t capacity) {
    if (bytes == NULL || capacity != TB4117PayloadCapacity) {
        return (TB4117PayloadResult){.status = (uint32_t)kIOReturnBadArgument};
    }
    uint64_t length = 0;
    uint32_t scalarCount = 1;
    size_t outputSize = capacity;
    kern_return_t status = IOConnectCallMethod(connection, TB4117ReadVideoPayload,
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

void TB4117Close(uint32_t connection) {
    if (connection != IO_OBJECT_NULL) {
        IOServiceClose(connection);
    }
}

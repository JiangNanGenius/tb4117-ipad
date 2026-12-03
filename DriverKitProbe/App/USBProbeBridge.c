#include "USBProbeBridge.h"

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>

TB4117HostReceipt TB4117CheckDriver(void) {
    TB4117HostReceipt result = {.hostStage = TB4117HostMatch};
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
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS) {
        result.hostStatus = (uint32_t)status;
        return result;
    }

    result.hostStage = TB4117HostRead;
    uint64_t values[TB4117ReceiptCount] = {0};
    uint32_t count = TB4117ReceiptCount;
    status = IOConnectCallScalarMethod(connection, TB4117ProbeReadReceipt, NULL, 0, values, &count);
    IOServiceClose(connection);
    if (status != KERN_SUCCESS || count != TB4117ReceiptCount) {
        result.hostStatus = (uint32_t)(status != KERN_SUCCESS ? status : kIOReturnUnderrun);
        return result;
    }

    result.hostStage = TB4117HostComplete;
    result.usbStage = (uint32_t)values[TB4117ReceiptStage];
    result.usbStatus = (uint32_t)values[TB4117ReceiptStatus];
    result.declaredLength = (uint32_t)values[TB4117ReceiptDeclaredLength];
    result.receivedLength = (uint32_t)values[TB4117ReceiptReceivedLength];
    result.version = (uint32_t)values[TB4117ReceiptVersion];
    return result;
}

#ifndef TB4117_USB_PROBE_BRIDGE_H
#define TB4117_USB_PROBE_BRIDGE_H

#include <stdint.h>
#include "../Shared/ProbeProtocol.h"

enum {
    TB4117HostMatch = 0,
    TB4117HostOpen,
    TB4117HostRead,
    TB4117HostComplete
};

typedef struct {
    uint32_t hostStage;
    uint32_t hostStatus;
    uint32_t usbStage;
    uint32_t usbStatus;
    uint32_t declaredLength;
    uint32_t receivedLength;
    uint32_t version;
} TB4117HostReceipt;

TB4117HostReceipt TB4117CheckDriver(void);

#endif

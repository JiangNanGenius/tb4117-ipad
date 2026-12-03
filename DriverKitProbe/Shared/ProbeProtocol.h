#ifndef TB4117_PROBE_PROTOCOL_H
#define TB4117_PROBE_PROTOCOL_H

#define TB4117_DRIVER_NAME "com.jiangnangenius.tb4117usbprobe.driver"

enum {
    TB4117ProbeReadReceipt = 0,
    TB4117ReceiptStage = 0,
    TB4117ReceiptStatus,
    TB4117ReceiptDeclaredLength,
    TB4117ReceiptReceivedLength,
    TB4117ReceiptVersion,
    TB4117ReceiptCount
};

enum {
    TB4117StageOpen = 1,
    TB4117StageReadLength,
    TB4117StageReadVersion,
    TB4117StageComplete
};

#endif

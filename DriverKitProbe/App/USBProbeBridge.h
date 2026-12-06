#ifndef TB4117_USB_PROBE_BRIDGE_H
#define TB4117_USB_PROBE_BRIDGE_H

#include <stdint.h>
#include <stddef.h>
#include "../Shared/ProbeProtocol.h"

enum {
    TB4117HostMatch = 0,
    TB4117HostOpen,
    TB4117HostRead,
    TB4117HostComplete,
    TB4117HostStartVideo
};

typedef struct {
    uint32_t hostStage;
    uint32_t hostStatus;
    uint32_t usbStage;
    uint32_t usbStatus;
    uint32_t endpoint;
    uint32_t format;
    uint32_t frame;
    uint32_t interval;
    uint32_t maxPayload;
    uint32_t configuration;
    uint32_t committed;
    uint32_t profileIndex;
    uint32_t controlLength;
    uint32_t firstProbeError;
    uint32_t setupState;
    uint32_t operation;
    uint32_t protocolVersion;
    uint64_t serviceEntryID;
} TB4117StreamInfo;

typedef struct {
    uint32_t status;
    uint32_t found;
    uint32_t configuration;
    uint32_t interfaces;
    uint32_t interfaceQueryStatus;
    uint32_t videoInterface;
    char videoInterfaceClient[128];
    uint64_t entryID;
} TB4117USBRegistryInfo;

typedef struct {
    uint32_t status;
    uint16_t deviceRevision;
    uint16_t uvcVersion;
    uint8_t processingUnit;
    uint8_t processingControls;
    uint8_t unitCount;
    uint8_t unit;
    uint8_t declaredControls;
    uint8_t controlBytes;
    uint64_t selectors;
    uint64_t guidFirst;
    uint64_t guidLast;
} TB4117UVCDescriptor;

typedef struct {
    uint32_t status;
    uint32_t length;
    uint32_t retry;
} TB4117PayloadResult;

typedef struct {
    uint32_t status;
    uint32_t length;
    uint32_t stage;
    uint32_t detail;
    uint32_t deviceError;
} TB4117SnapshotResult;

typedef struct {
    uint32_t status;
    uint32_t value;
} TB4117SettingResult;

typedef struct {
    uint32_t status;
    int32_t value;
    int32_t minimum;
    int32_t maximum;
    uint32_t increment;
    uint32_t writable;
    uint32_t transport;
    uint32_t stage;
    uint32_t detail;
    uint32_t sample;
    uint32_t deviceError;
} TB4117ControlResult;

typedef struct {
    uint32_t status;
    uint32_t x;
    uint32_t y;
    uint32_t temperatureTenths;
} TB4117HotspotResult;

typedef struct {
    uint32_t status;
    uint32_t found;
    uint32_t maximumX;
    uint32_t maximumY;
    uint32_t maximumTenths;
    uint32_t centerTenths;
} TB4117TemperatureResult;

typedef struct {
    uint32_t status;
    uint32_t stage;
    uint32_t index;
    uint32_t requested;
    uint32_t received;
    uint32_t length;
    uint32_t version;
    uint32_t firstStatus;
    uint32_t flags;
    uint32_t interfaceStatus;
    uint32_t lengthStatus;
    uint32_t versionStatus;
    uint32_t versionRequested;
    uint32_t versionReceived;
} TB4117ChannelDiagnostics;

typedef struct {
    uint32_t status;
    uint32_t usbStatus;
    uint64_t bytes;
    uint64_t moreBytes;
    uint16_t selector;
    uint16_t requested;
    uint16_t received;
    uint8_t request;
    uint8_t type;
    uint8_t phase;
    uint8_t viaInterface;
    uint8_t updated;
} TB4117ControlAttempt;

TB4117StreamInfo TB4117Connect(uint32_t* connection);
uint32_t TB4117RequestVideo(uint32_t connection, uint32_t startingIndex);
uint32_t TB4117RequestVideoLinkReset(uint32_t connection);
TB4117StreamInfo TB4117CopyVideoStatus(uint32_t connection);
TB4117UVCDescriptor TB4117CopyUVCDescriptor(uint32_t connection, uint32_t index);
TB4117USBRegistryInfo TB4117CheckUSBRegistry(void);
TB4117SettingResult TB4117ReadSetting(uint32_t connection, uint32_t setting);
TB4117SettingResult TB4117WriteSetting(uint32_t connection, uint32_t setting, uint32_t value);
TB4117ControlResult TB4117ProbeControl(uint32_t connection, uint32_t setting, int32_t value, uint32_t transport);
TB4117HotspotResult TB4117QueryHotspot(uint32_t connection);
TB4117HotspotResult TB4117QueryRegion(uint32_t connection, uint32_t x, uint32_t y, uint32_t width, uint32_t height);
TB4117TemperatureResult TB4117QueryTemperatures(uint32_t connection, uint32_t mask);
TB4117ChannelDiagnostics TB4117CheckThermalChannel(uint32_t connection, uint32_t retry);
TB4117ControlAttempt TB4117ReadControlAttempt(uint32_t connection, uint32_t index);
TB4117SnapshotResult TB4117ReadThermal(uint32_t connection, void* bytes, size_t capacity);
TB4117SnapshotResult TB4117DeviceMaintenance(uint32_t connection, uint32_t action, uint64_t value,
                                            void* bytes, size_t capacity);
TB4117PayloadResult TB4117ReadPayload(uint32_t connection, void* bytes, size_t capacity);
void TB4117Close(uint32_t connection);

#endif

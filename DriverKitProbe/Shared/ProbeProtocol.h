#ifndef TB4117_PROBE_PROTOCOL_H
#define TB4117_PROBE_PROTOCOL_H

#define TB4117_DRIVER_NAME "com.jiangnangenius.tb4117usbprobe.driver"
#define TB4117_SERVICE_PROPERTY "TB4117ServiceIdentifier"
#define TB4117_ROUTE_PROPERTY "TB4117USBRoute"
#define TB4117_DEVICE_SERVICE_NAME TB4117_DRIVER_NAME ".device"

enum {
    TB4117ReadStreamInfo = 0,
    TB4117ReadVideoPayload = 1,
    TB4117CameraSetting = 2,
    TB4117CaptureThermal = 3,
    TB4117PayloadCapacity = 65536,
    TB4117ThermalCapacity = 512 * 1024
};

enum {
    TB4117Brightness = 0,
    TB4117Contrast,
    TB4117Palette,
    TB4117Flip,
    TB4117OverlayMax,
    TB4117OverlayMin,
    TB4117OverlayAverage,
    TB4117SettingCount,
    TB4117CalibrateManually = TB4117SettingCount,
    TB4117CalibrateBackground
};

enum {
    TB4117InfoStage = 0,
    TB4117InfoStatus,
    TB4117InfoEndpoint,
    TB4117InfoFormat,
    TB4117InfoFrame,
    TB4117InfoInterval,
    TB4117InfoMaxPayload,
    TB4117InfoConfiguration,
    TB4117InfoRoute,
    TB4117InfoCount
};

enum {
    TB4117StageOpen = 1,
    TB4117StageFindEndpoint,
    TB4117StageProbeSet,
    TB4117StageProbeGet,
    TB4117StageCommit,
    TB4117StageAllocate,
    TB4117StageStreaming,
    TB4117StageFindInterface
};


enum {
    TB4117RouteInterface = 1,
    TB4117RouteDevice = 2
};

#endif

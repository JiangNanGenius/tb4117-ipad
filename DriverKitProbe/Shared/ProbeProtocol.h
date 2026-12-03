#ifndef TB4117_PROBE_PROTOCOL_H
#define TB4117_PROBE_PROTOCOL_H

#define TB4117_DRIVER_NAME "com.jiangnangenius.tb4117usbprobe.driver"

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
    TB4117InfoCount
};

enum {
    TB4117StageOpen = 1,
    TB4117StageFindEndpoint,
    TB4117StageProbeSet,
    TB4117StageProbeGet,
    TB4117StageCommit,
    TB4117StageAllocate,
    TB4117StageStreaming
};

#endif

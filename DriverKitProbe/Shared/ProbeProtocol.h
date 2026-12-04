#ifndef TB4117_PROBE_PROTOCOL_H
#define TB4117_PROBE_PROTOCOL_H

#define TB4117_DRIVER_NAME "com.jiangnangenius.tb4117usbprobe.driver"
#define TB4117_SERVICE_PROPERTY "TB4117ServiceIdentifier"

enum {
    TB4117StartVideo = 0,
    TB4117ReadVideoPayload = 1,
    TB4117CameraSetting = 2,
    TB4117CaptureThermal = 3,
    TB4117ReadVideoStatus = 4,
    TB4117ReadHotspot = 5,
    TB4117CaptureThermalDetailed = 6,
    TB4117DriverProtocolVersion = 2,
    TB4117PayloadCapacity = 65536,
    TB4117ThermalCapacity = 512 * 1024,
    TB4117VideoProfileCount = 6
};

enum {
    TB4117SnapshotLength = 0,
    TB4117SnapshotStatus,
    TB4117SnapshotStage,
    TB4117SnapshotDetail,
    TB4117SnapshotDeviceError,
    TB4117SnapshotResultCount
};

enum {
    TB4117SnapshotClient = 0,
    TB4117SnapshotCheckVersionLength,
    TB4117SnapshotCheckVersion,
    TB4117SnapshotSelectCommand,
    TB4117SnapshotSendRequest,
    TB4117SnapshotWaitHeader,
    TB4117SnapshotReadHeader,
    TB4117SnapshotReadChunks,
    TB4117SnapshotComplete,
    TB4117SnapshotLegacy
};

enum {
    TB4117Brightness = 0,
    TB4117Contrast,
    TB4117Palette,
    TB4117Flip,
    TB4117OverlayMax,
    TB4117OverlayMin,
    TB4117OverlayAverage,
    TB4117CalibrateManually,
    TB4117CalibrateBackground,
    TB4117OverlayStream,
    TB4117OverlayCenter,
    TB4117SettingCount
};

enum {
    TB4117HotspotWidth = 480,
    TB4117HotspotHeight = 640,
    TB4117HotspotResultCount = 3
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
    TB4117InfoCommitted,
    TB4117InfoProfileIndex,
    TB4117InfoControlLength,
    TB4117InfoFirstProbeError,
    TB4117InfoSetupState,
    TB4117InfoOperation,
    TB4117InfoVersion,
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
    TB4117StageFindInterface,
    TB4117StageOpenDevice,
    TB4117StageReadConfigurations,
    TB4117StageSetConfiguration,
    TB4117StageNoVideoProfile,
    TB4117StageSelectAlternate,
    TB4117StageProbeLength,
    TB4117StageProbeMaximum,
    TB4117StageVideoQueued
};

enum {
    TB4117SetupIdle = 0,
    TB4117SetupRunning,
    TB4117SetupFinished
};

enum {
    TB4117OperationNone = 0,
    TB4117OperationAllocateControlBuffer,
    TB4117OperationAccessControlBuffer,
    TB4117OperationSendControlRequest
};

#endif

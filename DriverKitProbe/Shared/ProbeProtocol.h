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
    TB4117CameraSettingDetailed = 7,
    TB4117ReadTemperatures = 8,
    TB4117ProbeThermalChannel = 9,
    TB4117ProbeThermalAttempt = 10,
    TB4117ResetVideoLink = 11,
    TB4117ReadUVCDescriptor = 12,
    TB4117RunMaintenance = 13,
    TB4117ReadRegion = 14,
    TB4117UserClientMethodCount,
    TB4117StreamProtocolMinimum = 2,
    TB4117ControlsProtocolMinimum = 7,
    TB4117LinkRecoveryProtocolMinimum = 8,
    TB4117DescriptorProtocolMinimum = 9,
    TB4117MaintenanceProtocolMinimum = 11,
    TB4117SettingsProtocolMinimum = 12,
    TB4117MeasurementProtocolMinimum = 13,
    TB4117DriverProtocolVersion = 13,
    TB4117PayloadCapacity = 65536,
    TB4117ThermalCapacity = 512 * 1024,
    TB4117VideoProfileCount = 6
};

enum {
    TB4117DescriptorDevice = 0,
    TB4117DescriptorUnit,
    TB4117DescriptorSelectors,
    TB4117DescriptorGUIDFirst,
    TB4117DescriptorGUIDLast,
    TB4117DescriptorResultCount
};

enum {
    TB4117ChannelStatus,
    TB4117ChannelStage,
    TB4117ChannelIndex,
    TB4117ChannelRequestSize,
    TB4117ChannelTransferSize,
    TB4117ChannelAdvertisedSize,
    TB4117ChannelVersionWord,
    TB4117ChannelFirstStatus,
    TB4117ChannelFlags,
    TB4117ChannelResultCount
};

enum {
    TB4117ChannelDeclaredUnit = 1,
    TB4117ChannelDeclaredSelectors = 2,
    TB4117ChannelInterfaceTransport = 4,
    TB4117ChannelTriedInterface = 8,
    TB4117ChannelTriedAfterCommit = 16,
    TB4117ChannelTriedWhileStreaming = 32,
    TB4117ChannelZeroLength = 64,
    TB4117ChannelWireDetails = 128,
    TB4117ChannelLegacy = 256,
    TB4117ChannelVerifiedVideoReply = 512,
    TB4117ChannelTriedBeforeCommit = 1024,
    TB4117ChannelLegacyInitTried = 2048,
    TB4117ChannelLegacyWriteCandidate = 4096
};

enum {
    TB4117AttemptRequest = 0,
    TB4117AttemptWire,
    TB4117AttemptBytes,
    TB4117AttemptMoreBytes,
    TB4117AttemptResultCount,
    TB4117AttemptCapacity = 24
};

enum {
    TB4117AttemptBeforeCommit = 1,
    TB4117AttemptAfterCommit,
    TB4117AttemptStreaming
};

#define TB4117_LEGACY_READ_CURRENT UINT32_MAX

enum {
    TB4117MaintenanceReadInfo,
    TB4117MaintenanceReadClock,
    TB4117MaintenanceWriteClock,
    TB4117MaintenanceReboot,
    TB4117MaintenanceRestoreDefaults,
    TB4117MaintenanceCommandCount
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
    TB4117StreamCoding,
    TB4117ThermometryEnabled,
    TB4117OverlayBackground,
    TB4117OverlayAlarmColor,
    TB4117Emissivity,
    TB4117TemperatureRange,
    TB4117MeasurementMode,
    TB4117SettingCount
};

static inline unsigned TB4117MinimumSettingProtocol(unsigned setting, int extendedLegacyRead) {
    if (setting == TB4117MeasurementMode) return TB4117MeasurementProtocolMinimum;
    if (extendedLegacyRead || (setting >= TB4117ThermometryEnabled && setting < TB4117SettingCount)) {
        return TB4117SettingsProtocolMinimum;
    }
    return TB4117ControlsProtocolMinimum;
}

enum {
    TB4117ControlStatus = 0,
    TB4117ControlValue,
    TB4117ControlMinimum,
    TB4117ControlMaximum,
    TB4117ControlIncrement,
    TB4117ControlWritable,
    TB4117ControlTransport,
    TB4117ControlStage,
    TB4117ControlDetail,
    TB4117ControlSample,
    TB4117ControlDeviceError,
    TB4117ControlResultCount
};

enum {
    TB4117ControlClient = 0,
    TB4117ControlVersionLength,
    TB4117ControlVersion,
    TB4117ControlSelect,
    TB4117ControlLength,
    TB4117ControlRead,
    TB4117ControlLayout,
    TB4117ControlWrite,
    TB4117ControlReadback,
    TB4117ControlComplete,
    TB4117ControlOldDriver,
    TB4117ControlSent,
    TB4117ControlWriteOnlyAvailable,
    TB4117ControlLegacyInitialize
};

enum {
    TB4117Writable = 1,
    TB4117WriteOnly = 2
};

enum {
    TB4117ControlUnknown = 0,
    TB4117ControlThermalXU,
    TB4117ControlUVC,
    TB4117ControlThermalLegacy
};

enum {
    TB4117HotspotWidth = 480,
    TB4117HotspotHeight = 640,
    TB4117HotspotResultCount = 3
};

enum {
    TB4117MeasureMaximum = 1,
    TB4117MeasureCenter = 2,
    TB4117TemperatureMask = 0,
    TB4117MaximumX = 1,
    TB4117MaximumY = 2,
    TB4117MaximumTenths = 3,
    TB4117CenterTenths = 4,
    TB4117TemperatureResultCount = 5,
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
    TB4117StageVideoQueued,
    TB4117StageResetVideoLink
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

#include "TB4117USBDriver.h"
#include "TB4117USBClient.h"
#include "ThermalXU.h"
#include "UVCMode.h"
#include "../Shared/ProbeProtocol.h"

#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IODispatchQueue.h>
#include <DriverKit/IOLib.h>
#include <USBDriverKit/IOUSBHostDevice.h>
#include <USBDriverKit/IOUSBHostInterface.h>
#include <USBDriverKit/IOUSBHostPipe.h>
#include <USBDriverKit/USBDriverKit.h>
#include <string.h>
#include <os/log.h>

struct TB4117USBDriver_IVars {
    IOService* owner;
    IOUSBHostInterface* interface;
    IOUSBHostInterface* thermalInterface;
    IOUSBHostDevice* device;
    IOUSBHostPipe* pipe;
    IOBufferMemoryDescriptor* buffer;
    IODispatchQueue* setupQueue;
    IOLock* progressLock;
    IOAddressSegment range;
    uvc::Descriptors descriptors;
    uvc::Descriptors publishedDescriptors;
    uint16_t publishedDeviceRevision;
    uint16_t standardProbeSize;
    uint64_t info[TB4117InfoCount];
    uint64_t publishedInfo[TB4117InfoCount];
    uint64_t thermalProbe[TB4117ChannelResultCount];
    uint64_t thermalAttempts[TB4117AttemptCapacity][TB4117AttemptResultCount];
    unsigned thermalAttemptCount;
    uint8_t legacyFlip[29];
    uint8_t legacyThermometry[thermalxu::LegacyBlockCapacity];
    uint8_t legacyStream[2];
    uint8_t legacyMeasurementMode[3];
    uint8_t legacyImageValues[3];
    uint8_t legacyImageAvailable;
    uint16_t legacyFlipLength;
    uint16_t legacyThermometryLength;
    uint16_t legacyStreamLength;
    uint16_t legacyMeasurementModeLength;
    bool deviceOpened;
    bool opened;
    bool streamReady;
    bool streamCommitted;
    bool stopping;
    bool reading;
    bool controlling;
    bool videoLinkResetRequested;
    bool thermalReady;
    bool thermalProbeComplete;
    bool legacyControlsInitialized;
    bool thermalUsesInterface;
    bool videoControlValidated;
    bool videoFlowed;
    uint8_t thermalLengthRequest;
    uint8_t selectedThermalGroup;
    uint8_t selectedThermalCommand;
};

namespace {
constexpr uint8_t ClassInterfaceIn = 0xa1;
constexpr uint8_t ClassInterfaceOut = 0x21;
constexpr uint8_t SetCurrent = 0x01;
constexpr uint8_t GetCurrent = 0x81;
constexpr uint8_t GetMinimum = 0x82;
constexpr uint8_t GetMaximum = 0x83;
constexpr uint8_t GetResolution = 0x84;
constexpr uint8_t GetLength = 0x85;
constexpr uint8_t GetInformation = 0x86;
constexpr uint16_t ThermalUnitIndex = (uvc::ThermalExtensionUnit << 8) | uvc::VideoControlInterface;
constexpr uint16_t Probe = 0x0100;
constexpr uint16_t Commit = 0x0200;
constexpr uint32_t ControlTimeoutMS = 750;
constexpr uint32_t ReadTimeoutMS = 250;

struct ControlObservation {
    kern_return_t usbStatus = kIOReturnNotReady;
    bool updated = false;
    bool viaInterface = false;
};

void publishVideoStatus(TB4117USBDriver_IVars* state) {
    IOLockLock(state->progressLock);
    memcpy(state->publishedInfo, state->info, sizeof(state->info));
    IOLockUnlock(state->progressLock);
}

void publishStage(TB4117USBDriver_IVars* state, unsigned stage, unsigned operation = TB4117OperationNone) {
    state->info[TB4117InfoStage] = stage;
    state->info[TB4117InfoOperation] = operation;
    publishVideoStatus(state);
    os_log(OS_LOG_DEFAULT, "TB4117: USB stage %u, operation %u, profile %u", stage, operation,
           static_cast<unsigned>(state->info[TB4117InfoProfileIndex]));
}

kern_return_t transferControl(TB4117USBDriver_IVars* state, uint8_t direction, uint8_t request,
                              uint16_t selector, uint16_t index, uint8_t* bytes, uint16_t length,
                              uint16_t& transferred, uint32_t timeout = ControlTimeoutMS,
                              ControlObservation* observation = nullptr) {
    transferred = 0;
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    if (length == 0) {
        if ((direction & 0x80) != 0) return kIOReturnBadArgument;
        IOUSBHostInterface* interface = nullptr;
        if ((index & 0xff) == uvc::VideoControlInterface && __atomic_load_n(&state->thermalUsesInterface, __ATOMIC_ACQUIRE)) {
            IOLockLock(state->progressLock);
            interface = state->thermalInterface;
            if (interface != nullptr) interface->retain();
            IOLockUnlock(state->progressLock);
        }
        if (interface == nullptr) return state->device->DeviceRequest(state->owner, direction, request, selector,
                                                                      index, 0, nullptr, &transferred, timeout);
        const auto status = interface->DeviceRequest(direction, request, selector, index, 0, nullptr, &transferred, timeout);
        interface->release();
        return status;
    }
    const bool input = (direction & 0x80) != 0;
    const bool traceSetup = index == uvc::VideoStreamingInterface && (selector == Probe || selector == Commit);
    const auto stage = traceSetup ? static_cast<unsigned>(state->info[TB4117InfoStage]) : 0;
    if (traceSetup) {
        publishStage(state, stage, TB4117OperationAllocateControlBuffer);
    }
    IOBufferMemoryDescriptor* buffer = nullptr;
    // Endpoint zero transfers only small control messages. Allocate them in
    // the driver's address space so the returned range can be used directly.
    auto status = IOBufferMemoryDescriptor::Create(input ? kIOMemoryDirectionIn : kIOMemoryDirectionOut,
                                                   length, 0, &buffer);
    if (status != kIOReturnSuccess || buffer == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    if (traceSetup) {
        publishStage(state, stage, TB4117OperationAccessControlBuffer);
    }
    IOAddressSegment range{};
    status = buffer->GetAddressRange(&range);
    if (status == kIOReturnSuccess) {
        status = range.address && range.length >= length ? kIOReturnSuccess : kIOReturnNoSpace;
    }
    if (status == kIOReturnSuccess) {
        auto* mapped = reinterpret_cast<uint8_t*>(range.address);
        if (input) {
            if (!traceSetup) thermalxu::markReceive(mapped, length);
        } else {
            memcpy(mapped, bytes, length);
        }
        if (traceSetup) {
            publishStage(state, stage, TB4117OperationSendControlRequest);
        }
        IOUSBHostInterface* thermalInterface = nullptr;
        if ((index & 0xff) == uvc::VideoControlInterface && __atomic_load_n(&state->thermalUsesInterface, __ATOMIC_ACQUIRE)) {
            IOLockLock(state->progressLock);
            thermalInterface = state->thermalInterface;
            if (thermalInterface != nullptr) thermalInterface->retain();
            IOLockUnlock(state->progressLock);
        }
        if (thermalInterface != nullptr) {
            status = thermalInterface->DeviceRequest(direction, request, selector, index,
                                                      length, buffer, &transferred, timeout);
            thermalInterface->release();
        } else {
            status = state->device->DeviceRequest(state->owner, direction, request, selector, index,
                                                   length, buffer, &transferred, timeout);
        }
        if (observation != nullptr) {
            observation->usbStatus = status;
            observation->viaInterface = thermalInterface != nullptr;
        }
        if (transferred > length) {
            status = kIOReturnOverrun;
        } else if (input && transferred != 0 &&
                   (status == kIOReturnSuccess || status == kIOReturnUnderrun)) {
            if (traceSetup) {
                memcpy(bytes, mapped, transferred);
                status = kIOReturnSuccess;
            } else {
                IOAddressSegment after{};
                status = buffer->GetAddressRange(&after);
                if (status == kIOReturnSuccess && after.address && after.length >= transferred) {
                    const auto* reply = reinterpret_cast<const uint8_t*>(after.address);
                    const bool updated = thermalxu::received(reply, transferred);
                    if (observation != nullptr) observation->updated = updated;
                    memcpy(bytes, reply, transferred);
                    status = updated ? kIOReturnSuccess : kIOReturnUnderrun;
                } else if (status == kIOReturnSuccess) {
                    status = kIOReturnNoSpace;
                }
            }
        }
    }
    buffer->release();
    return status;
}

kern_return_t control(TB4117USBDriver_IVars* state, uint8_t direction, uint8_t request,
                      uint16_t selector, uint8_t* bytes, uint16_t length,
                      uint16_t index = uvc::VideoStreamingInterface) {
    uint16_t transferred = 0;
    const auto status = transferControl(state, direction, request, selector, index, bytes, length, transferred);
    return status == kIOReturnSuccess && transferred != length ? kIOReturnUnderrun : status;
}

struct VideoProfile {
    uvc::Mode mode;
    uint16_t length;
    bool preload;
};

kern_return_t negotiate(TB4117USBDriver_IVars* state, const VideoProfile& profile, unsigned index) {
    const auto& mode = profile.mode;
    auto* info = state->info;
    uint8_t bytes[uvc::MaximumControlSize]{};
    info[TB4117InfoProfileIndex] = index;
    info[TB4117InfoControlLength] = profile.length;
    info[TB4117InfoFormat] = mode.format;
    info[TB4117InfoFrame] = mode.frame;
    info[TB4117InfoInterval] = mode.interval;
    info[TB4117InfoMaxPayload] = 0;
    if (profile.preload) {
        // UHikCamera's libuvc reads GET_MAX before asking for a format.
        uint16_t defaultsLength = 0;
        publishStage(state, TB4117StageProbeMaximum);
        const auto defaults = transferControl(state, ClassInterfaceIn, GetMaximum, Probe,
                                              uvc::VideoStreamingInterface, bytes, profile.length, defaultsLength);
        if (defaults == kIOReturnNotResponding || defaults == kIOReturnNoDevice) return defaults;
        if (defaults != kIOReturnSuccess || defaultsLength != profile.length) {
            memset(bytes, 0, sizeof(bytes));
        }
        bytes[0] = 1;
        bytes[1] = 0;
    }
    bytes[2] = mode.format;
    bytes[3] = mode.frame;
    uvc::writeLE32(bytes + 4, mode.interval);
    publishStage(state, TB4117StageProbeSet);
    auto status = control(state, ClassInterfaceOut, SetCurrent, Probe, bytes, profile.length);
    if (status != kIOReturnSuccess) {
        return status;
    }

    publishStage(state, TB4117StageProbeGet);
    uint16_t length = 0;
    status = transferControl(state, ClassInterfaceIn, GetCurrent, Probe, uvc::VideoStreamingInterface,
                             bytes, profile.length, length);
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (!uvc::isControlSize(length) || bytes[2] == 0 || bytes[3] == 0) {
        return kIOReturnBadMedia;
    }

    state->videoControlValidated = bytes[2] == mode.format && bytes[3] == mode.frame &&
        uvc::readLE32(bytes + 4) != 0 && uvc::readLE32(bytes + 22) != 0;

    info[TB4117InfoControlLength] = length;
    info[TB4117InfoFormat] = bytes[2];
    info[TB4117InfoFrame] = bytes[3];
    info[TB4117InfoInterval] = uvc::readLE32(bytes + 4);
    info[TB4117InfoMaxPayload] = uvc::readLE32(bytes + 22);
    publishStage(state, TB4117StageCommit);
    status = control(state, ClassInterfaceOut, SetCurrent, Commit, bytes, length);
    if (status == kIOReturnSuccess) {
        state->streamCommitted = true;
        info[TB4117InfoCommitted] = 1;
    }
    return status;
}

kern_return_t negotiateVideo(TB4117USBDriver_IVars* state, unsigned startingIndex) {
    const auto& descriptors = state->descriptors;
    const auto mjpeg = descriptors.mjpeg.format ? descriptors.mjpeg :
                       uvc::Mode{2, 2, uvc::Interval30FPS};
    kern_return_t status = kIOReturnUnsupported;
    if (startingIndex == 0) {
        // 26 bytes with no hint or GET_MAX matches the sequence tested on 2BDF:0101.
        status = negotiate(state, {mjpeg, uvc::LegacyControlSize, false}, 0);
        state->info[TB4117InfoFirstProbeError] = static_cast<uint32_t>(status);
        if (status == kIOReturnSuccess || status == kIOReturnNotResponding || status == kIOReturnNoDevice) {
            return status;
        }
    }

    if (state->standardProbeSize == 0) {
        uint8_t bytes[2]{};
        publishStage(state, TB4117StageProbeLength);
        const auto status = control(state, ClassInterfaceIn, GetLength, Probe, bytes, sizeof(bytes));
        if (status == kIOReturnNotResponding || status == kIOReturnNoDevice) return status;
        const auto reported = uvc::readLE16(bytes);
        state->standardProbeSize = status == kIOReturnSuccess && uvc::isControlSize(reported) ?
            reported : uvc::controlSizeForVersion(descriptors.version);
    }

    const auto standard = state->standardProbeSize;
    const VideoProfile profiles[] = {
        {mjpeg, uvc::LegacyControlSize, false},
        {mjpeg, standard, true},
        {descriptors.yuy2, standard, true},
        {descriptors.yuy2, uvc::LegacyControlSize, true},
        {descriptors.smallMJPEG, standard, true},
        {descriptors.smallMJPEG, uvc::LegacyControlSize, true},
    };
    static_assert(sizeof(profiles) / sizeof(profiles[0]) == TB4117VideoProfileCount);
    if (startingIndex != 0) {
        publishStage(state, TB4117StageNoVideoProfile);
    }
    for (unsigned index = startingIndex == 0 ? 1 : startingIndex; index < TB4117VideoProfileCount; ++index) {
        const auto& profile = profiles[index];
        if (profile.mode.frame == 0 ||
            (standard == uvc::LegacyControlSize && (index == 3 || index == 5))) {
            continue;
        }
        status = negotiate(state, profile, index);
        if (status == kIOReturnSuccess || status == kIOReturnNotResponding || status == kIOReturnNoDevice) {
            return status;
        }
    }
    return status;
}

kern_return_t prepareVideoInput(TB4117USBDriver_IVars* state) {
    auto* interface = state->interface;
    publishStage(state, TB4117StageFindEndpoint);
    auto status = interface->CopyPipe(state->descriptors.endpoint, &state->pipe);
    if (status != kIOReturnSuccess || state->pipe == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNotFound;
    }

    publishStage(state, TB4117StageAllocate);
    status = interface->CreateIOBuffer(kIOMemoryDirectionIn, TB4117PayloadCapacity, &state->buffer);
    if (status != kIOReturnSuccess || state->buffer == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    status = state->buffer->GetAddressRange(&state->range);
    if (status == kIOReturnSuccess) {
        status = state->range.address && state->range.length >= TB4117PayloadCapacity ?
            state->buffer->SetLength(TB4117PayloadCapacity) : kIOReturnNoSpace;
    }
    return status;
}

void closeUSBDevice(TB4117USBDriver_IVars* state, IOService* client) {
    if (__atomic_exchange_n(&state->deviceOpened, false, __ATOMIC_ACQ_REL)) {
        state->device->Close(client, 0);
    }
}

kern_return_t configureUSBDevice(TB4117USBDriver_IVars* state, IOService* client) {
    auto* device = state->device;
    auto* info = state->info;
    publishStage(state, TB4117StageOpenDevice);
    auto status = device->Open(client, 0, 0);
    if (status != kIOReturnSuccess) {
        return status;
    }
    __atomic_store_n(&state->deviceOpened, true, __ATOMIC_RELEASE);
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        closeUSBDevice(state, client);
        return kIOReturnNoDevice;
    }

    publishStage(state, TB4117StageReadConfigurations);
    const auto* descriptor = device->CopyDeviceDescriptor();
    const unsigned count = descriptor ? descriptor->bNumConfigurations : 0;
    // The standard USB device descriptor's bcdDevice field is at byte offset 12.
    const uint16_t revision = descriptor ? uvc::readLE16(reinterpret_cast<const uint8_t*>(descriptor) + 12) : 0;
    if (descriptor != nullptr) {
        IOUSBHostFreeDescriptor(descriptor);
    }
    uint8_t selected = 0;
    for (unsigned index = 0; index < count; ++index) {
        const auto* configuration = device->CopyConfigurationDescriptor(static_cast<uint8_t>(index));
        if (configuration == nullptr) {
            continue;
        }
        const auto* bytes = reinterpret_cast<const uint8_t*>(configuration);
        const auto modes = uvc::parseConfiguration(bytes, uvc::readLE16(bytes + 2));
        if (modes.hasVideoStreamingInterface && (selected == 0 || modes.endpoint != 0)) {
            selected = configuration->bConfigurationValue;
            state->descriptors = modes;
        }
        IOUSBHostFreeDescriptor(configuration);
        if (selected != 0 && state->descriptors.endpoint != 0) {
            break;
        }
    }
    if (selected == 0) {
        closeUSBDevice(state, client);
        return kIOReturnUnsupported;
    }
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        closeUSBDevice(state, client);
        return kIOReturnNoDevice;
    }

    publishStage(state, TB4117StageSetConfiguration);
    // This device-level driver manages its own interfaces.
    status = device->SetConfiguration(selected, false);
    if (status != kIOReturnSuccess) {
        closeUSBDevice(state, client);
        return status;
    }
    info[TB4117InfoConfiguration] = selected;
    IOLockLock(state->progressLock);
    state->publishedDescriptors = state->descriptors;
    state->publishedDeviceRevision = revision;
    IOLockUnlock(state->progressLock);
    return kIOReturnSuccess;
}

kern_return_t findUVCInterface(IOUSBHostDevice* device, IOUSBHostInterface** found, uint8_t number, uint8_t subclass) {
    uintptr_t iterator = 0;
    auto status = device->CreateInterfaceIterator(&iterator);
    if (status != kIOReturnSuccess) {
        return status;
    }

    status = kIOReturnNotFound;
    for (unsigned index = 0; index < 32; ++index) {
        IOUSBHostInterface* candidate = nullptr;
        const auto next = device->CopyInterface(iterator, &candidate);
        if (next != kIOReturnSuccess) {
            status = next;
            OSSafeReleaseNULL(candidate);
            break;
        }
        if (candidate == nullptr) {
            break;
        }

        const auto* configuration = candidate->CopyConfigurationDescriptor();
        const auto* descriptor = configuration ? candidate->GetInterfaceDescriptor(configuration) : nullptr;
        const bool matched = descriptor && descriptor->bInterfaceNumber == number &&
                             descriptor->bInterfaceClass == 14 && descriptor->bInterfaceSubClass == subclass;
        if (configuration != nullptr) {
            IOUSBHostFreeDescriptor(configuration);
        }
        if (matched) {
            *found = candidate;
            status = kIOReturnSuccess;
            break;
        }
        candidate->release();
    }
    device->DestroyInterfaceIterator(iterator);
    return status;
}

void closeThermalInterface(TB4117USBDriver_IVars* state) {
    __atomic_store_n(&state->thermalUsesInterface, false, __ATOMIC_RELEASE);
    if (state->progressLock == nullptr) return;
    IOLockLock(state->progressLock);
    auto* interface = state->thermalInterface;
    state->thermalInterface = nullptr;
    IOLockUnlock(state->progressLock);
    if (interface != nullptr) {
        interface->Close(state->owner, 0);
        interface->release();
    }
}

bool hasThermalInterface(TB4117USBDriver_IVars* state) {
    IOLockLock(state->progressLock);
    const bool open = state->thermalInterface != nullptr;
    IOLockUnlock(state->progressLock);
    return open;
}

void openThermalInterface(TB4117USBDriver_IVars* state) {
    if (hasThermalInterface(state) || !state->descriptors.hasThermalExtensionUnit ||
        __atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) return;
    state->thermalProbe[TB4117ChannelFlags] |= TB4117ChannelTriedInterface;
    IOUSBHostInterface* interface = nullptr;
    auto status = findUVCInterface(state->device, &interface, uvc::VideoControlInterface, 1);
    if (status == kIOReturnSuccess && interface != nullptr) {
        status = interface->Open(state->owner, 0, nullptr);
        if (status == kIOReturnSuccess) {
            IOLockLock(state->progressLock);
            const bool stopping = __atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE);
            if (!stopping) state->thermalInterface = interface;
            IOLockUnlock(state->progressLock);
            if (stopping) { interface->Close(state->owner, 0); status = kIOReturnNoDevice; }
            else { interface = nullptr; } // Ownership is now in the driver state.
        }
    }
    OSSafeReleaseNULL(interface);
    state->thermalProbe[TB4117ChannelIndex] = ThermalUnitIndex | (uint64_t(static_cast<uint32_t>(status)) << 32);
}

void closeVideoInterface(TB4117USBDriver_IVars* state, IOService* client) {
    if (__atomic_exchange_n(&state->opened, false, __ATOMIC_ACQ_REL)) {
        state->interface->Close(client, 0);
    }
}

kern_return_t openVideoStream(TB4117USBDriver_IVars* state, unsigned startingIndex) {
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    auto* client = state->owner;
    if (!__atomic_load_n(&state->deviceOpened, __ATOMIC_ACQUIRE)) {
        const auto status = configureUSBDevice(state, client);
        if (status != kIOReturnSuccess) {
            return status;
        }
    }

    // Keep the interface claim used by the video setup. Extension-unit requests start only on demand.
    openThermalInterface(state);

    auto status = negotiateVideo(state, startingIndex);
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    if (state->pipe != nullptr) {
        publishStage(state, TB4117StageStreaming);
        return kIOReturnSuccess;
    }
    state->info[TB4117InfoEndpoint] = state->descriptors.endpoint;
    if (state->descriptors.endpoint == 0) {
        publishStage(state, TB4117StageFindEndpoint);
        return kIOReturnUnsupported;
    }
    if (state->interface == nullptr) {
        publishStage(state, TB4117StageFindInterface);
        status = findUVCInterface(state->device, &state->interface, uvc::VideoStreamingInterface, 2);
        if (status != kIOReturnSuccess) {
            return status;
        }
    }

    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    publishStage(state, TB4117StageOpen);
    status = state->interface->Open(client, 0, nullptr);
    if (status != kIOReturnSuccess) {
        return status;
    }
    __atomic_store_n(&state->opened, true, __ATOMIC_RELEASE);
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        closeVideoInterface(state, client);
        return kIOReturnNoDevice;
    }
    if (state->descriptors.endpointAlternate != 0) {
        publishStage(state, TB4117StageSelectAlternate);
        status = state->interface->SelectAlternateSetting(state->descriptors.endpointAlternate);
    }
    if (status == kIOReturnSuccess) {
        status = prepareVideoInput(state);
    }
    if (status == kIOReturnSuccess) {
        publishStage(state, TB4117StageStreaming);
    } else {
        closeVideoInterface(state, client);
        OSSafeReleaseNULL(state->buffer);
        OSSafeReleaseNULL(state->pipe);
    }
    return status;
}

constexpr uint8_t ImageCommandGroup = 2;
constexpr uint8_t ThermalCommandGroup = 3;
constexpr uint16_t ThermalChunkSize = 512;
constexpr uint8_t ThermalChunkHeader = 5;
constexpr uint8_t ThermalHeaderLimit = 32;
constexpr uint8_t SnapshotCommand = 9;

struct ThermalTrace {
    unsigned stage = TB4117SnapshotClient;
    uint32_t detail = 0;
};

struct CameraField {
    uint8_t group;
    uint8_t command;
    uint8_t offset;
    uint8_t wireSize;
    uint8_t limit;
    uint8_t width = 1;
};

constexpr CameraField CameraFields[TB4117SettingCount] = {
    {ImageCommandGroup, 1, 1, 2, 100}, // Brightness
    {ImageCommandGroup, 2, 1, 2, 100}, // Contrast
    {ImageCommandGroup, 5, 5, 24, 22}, // Image enhancement / palette
    {ImageCommandGroup, 6, 1, 29, 3},  // Video adjustment / flip
    {ThermalCommandGroup, 1, 2, 0, 1}, // Maximum overlay
    {ThermalCommandGroup, 1, 3, 0, 1}, // Minimum overlay
    {ThermalCommandGroup, 1, 4, 0, 1}, // Average overlay
    {}, // Manual correction has no configuration field.
    {}, // Background correction has no configuration field.
    {ThermalCommandGroup, 1, 31, 0, 1}, // byThermometryStreamOverlay
    {ThermalCommandGroup, 1, 44, 0, 1}, // byDisplayCenTempEnabled
    {ThermalCommandGroup, 5, 1, 2, 255}, // byVideoCodingType (read-only)
    {ThermalCommandGroup, 1, 1, 0, 1}, // byEnabled
    {ThermalCommandGroup, 1, 45, 0, 1}, // byBackcolorEnabled
    {ThermalCommandGroup, 1, 46, 0, 1}, // byShowAlarmColorEnabled
    {ThermalCommandGroup, 1, 16, 0, 100, 4}, // dwEmissivity (hundredths)
    {ThermalCommandGroup, 1, 6, 0, 255}, // byTemperatureRange (read-only)
    {ThermalCommandGroup, 2, 1, 3, 3}, // byThermometryMode and byThermometryROIEnabled
};

kern_return_t xu(TB4117USBDriver_IVars* state, uint8_t direction, uint8_t request,
                 uint8_t selector, uint8_t* bytes, uint16_t length) {
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    return control(state, direction, request, static_cast<uint16_t>(selector) << 8,
                   bytes, length, ThermalUnitIndex);
}

kern_return_t xuLength(TB4117USBDriver_IVars* state, uint8_t selector, uint32_t& length,
                       uint16_t requested = 0, uint16_t* received = nullptr) {
    uint8_t bytes[4]{};
    uint16_t transferred = 0;
    const uint16_t count = requested != 0 ? requested : (state->thermalLengthRequest == 2 ? 2 : 4);
    const auto status = transferControl(state, ClassInterfaceIn, GetLength, static_cast<uint16_t>(selector) << 8,
                                        ThermalUnitIndex, bytes, count, transferred);
    if (received != nullptr) *received = transferred;
    if (status != kIOReturnSuccess) return status;
    if (transferred != 2 && transferred != 4) return kIOReturnUnderrun;
    length = uvc::readLE32(bytes);
    return kIOReturnSuccess;
}

bool retryableThermalProbe(kern_return_t status) {
    return status == kIOReturnUnderrun || status == kUSBHostReturnPipeStalled;
}

void recordThermalAttempt(TB4117USBDriver_IVars* state, uint8_t direction, uint8_t request,
                          uint16_t selector, const uint8_t* bytes, uint16_t length, uint16_t count,
                          const ControlObservation& observation) {
    uint64_t data[2]{};
    const auto captured = direction == ClassInterfaceOut ? length : (count < length ? count : length);
    for (unsigned i = 0; i < captured && i < sizeof(data); ++i) data[i / 8] |= uint64_t(bytes[i]) << ((i % 8) * 8);
    IOLockLock(state->progressLock);
    auto* item = state->thermalAttempts[state->thermalAttemptCount++ % TB4117AttemptCapacity];
    item[TB4117AttemptRequest] = request | (uint64_t(direction) << 8) | (uint64_t(TB4117AttemptStreaming) << 16) |
        (uint64_t(observation.viaInterface) << 24) | (uint64_t(selector) << 32) | (uint64_t(length) << 48);
    item[TB4117AttemptWire] = count | (uint64_t(observation.updated) << 16) |
        (uint64_t(static_cast<uint32_t>(observation.usbStatus)) << 32);
    item[TB4117AttemptBytes] = data[0];
    item[TB4117AttemptMoreBytes] = data[1];
    IOLockUnlock(state->progressLock);
}

kern_return_t traceLegacyControl(TB4117USBDriver_IVars* state, uint8_t direction, uint8_t request, uint16_t selector,
                                 uint8_t* bytes, uint16_t size, uint16_t& transferred, uint32_t timeout = 250) {
    ControlObservation observation;
    const auto status = transferControl(state, direction, request, selector, ThermalUnitIndex,
                                        bytes, size, transferred, timeout, &observation);
    recordThermalAttempt(state, direction, request, selector, bytes, size, transferred, observation);
    return status;
}

kern_return_t legacySet(TB4117USBDriver_IVars* state, uint16_t selector, uint8_t* bytes,
                       uint16_t size, uint32_t* written = nullptr) {
    uint16_t transferred = 0;
    if (selector == 0x0300 && size == 2) state->thermalProbe[TB4117ChannelFlags] |= TB4117ChannelLegacyInitTried;
    const auto status = traceLegacyControl(state, ClassInterfaceOut, SetCurrent, selector, bytes, size, transferred);
    if (written != nullptr) *written = transferred;
    return status == kIOReturnSuccess && transferred != size ? kIOReturnUnderrun : status;
}

kern_return_t legacyInit(TB4117USBDriver_IVars* state) {
    return thermalxu::initializeLegacy(state->legacyControlsInitialized,
        [state](uint16_t selector, uint8_t* bytes, uint16_t size) { return legacySet(state, selector, bytes, size); });
}

kern_return_t legacyGet(TB4117USBDriver_IVars* state, uint8_t group, uint8_t command, bool channel,
                       uint8_t* bytes, uint16_t capacity, uint16_t& actual, uint8_t request = GetCurrent,
                       uint32_t timeout = 250) {
    return thermalxu::getLegacy(group, command, channel, request, bytes, capacity, actual, kIOReturnBadMedia,
        [state, timeout](uint8_t type, uint8_t action, uint16_t selector, uint8_t* data, uint16_t size, uint16_t& count) {
            return traceLegacyControl(state, type, action, selector, data, size, count, timeout);
        });
}

kern_return_t probeThermalVersion(TB4117USBDriver_IVars* state, uint16_t requested) {
    auto* report = state->thermalProbe;
    report[TB4117ChannelStage] = TB4117SnapshotCheckVersionLength;
    report[TB4117ChannelRequestSize] = requested;
    report[TB4117ChannelVersionWord] = 0;
    uint8_t bytes[4]{};
    uint16_t received = 0;
    ControlObservation lengthObservation;
    auto status = transferControl(state, ClassInterfaceIn, GetLength, 0x0400, ThermalUnitIndex,
                                  bytes, requested, received, ControlTimeoutMS, &lengthObservation);
    recordThermalAttempt(state, ClassInterfaceIn, GetLength, 0x0400, bytes, requested, received, lengthObservation);
    const uint32_t length = uvc::readLE32(bytes);
    report[TB4117ChannelTransferSize] = received | (uint64_t(static_cast<uint32_t>(lengthObservation.usbStatus)) << 32);
    report[TB4117ChannelAdvertisedSize] = length;
    if (status != kIOReturnSuccess) return status;
    if (received != 2 && received != 4) return kIOReturnUnderrun;
    if (length != 0 && length != 3 && length != 4) return kIOReturnUnsupported;
    if (length == 0) report[TB4117ChannelFlags] |= TB4117ChannelZeroLength;

    // Some firmware returns a zero length even after accepting the probe. The only fixed-size
    // read before identification is selector 4, whose response must still be the version signature.
    report[TB4117ChannelStage] = TB4117SnapshotCheckVersion;
    const auto requestSize = static_cast<uint16_t>(length == 0 ? 4 : length);
    uint8_t version[4]{};
    uint16_t read = 0;
    ControlObservation versionObservation;
    status = transferControl(state, ClassInterfaceIn, GetCurrent, 0x0400, ThermalUnitIndex,
                             version, requestSize, read, ControlTimeoutMS, &versionObservation);
    recordThermalAttempt(state, ClassInterfaceIn, GetCurrent, 0x0400, version, requestSize, read, versionObservation);
    report[TB4117ChannelRequestSize] |= (uint64_t(requestSize) << 32) | (uint64_t(read) << 48);
    report[TB4117ChannelVersionWord] = uvc::readLE32(version) | (uint64_t(static_cast<uint32_t>(versionObservation.usbStatus)) << 32);
    if (status != kIOReturnSuccess) return status;
    switch (thermalxu::version(version, read, versionObservation.updated)) {
        case thermalxu::Version::modern:
            state->thermalLengthRequest = static_cast<uint8_t>(requested);
            return kIOReturnSuccess;
        case thermalxu::Version::unrecognized:
            if (thermalxu::legacyWriteCandidate(version, read, versionObservation.updated, state->videoControlValidated)) {
                report[TB4117ChannelFlags] |= TB4117ChannelLegacyWriteCandidate;
            }
            return kIOReturnUnsupported;
        case thermalxu::Version::incomplete:
            return kIOReturnUnderrun;
    }
    return kIOReturnUnsupported;
}

kern_return_t initializeThermal(TB4117USBDriver_IVars* state, ThermalTrace* trace) {
    auto* report = state->thermalProbe;
    if (!state->thermalProbeComplete) {
        if (!__atomic_load_n(&state->videoFlowed, __ATOMIC_ACQUIRE)) return kIOReturnNotReady;
        if (!state->descriptors.hasThermalExtensionUnit) return kIOReturnUnsupported;
        report[TB4117ChannelIndex] |= ThermalUnitIndex;
        report[TB4117ChannelFlags] |= TB4117ChannelDeclaredUnit | TB4117ChannelWireDetails | TB4117ChannelTriedWhileStreaming;
        if (state->videoControlValidated) report[TB4117ChannelFlags] |= TB4117ChannelVerifiedVideoReply;
        if ((state->descriptors.thermalSelectors & 0x1e) == 0x1e) report[TB4117ChannelFlags] |= TB4117ChannelDeclaredSelectors;
        if (!(report[TB4117ChannelFlags] & TB4117ChannelTriedInterface)) openThermalInterface(state);
        const bool interfaceAvailable = hasThermalInterface(state);
        __atomic_store_n(&state->thermalUsesInterface, interfaceAvailable, __ATOMIC_RELEASE);
        auto status = probeThermalVersion(state, 4);
        report[TB4117ChannelFirstStatus] = static_cast<uint32_t>(status);
        if (retryableThermalProbe(status)) {
            status = probeThermalVersion(state, 2);
        }
        if (retryableThermalProbe(status) && interfaceAvailable) {
            __atomic_store_n(&state->thermalUsesInterface, false, __ATOMIC_RELEASE);
            status = probeThermalVersion(state, 4);
            if (retryableThermalProbe(status)) status = probeThermalVersion(state, 2);
        }
        report[TB4117ChannelStatus] = static_cast<uint32_t>(status);
        if (__atomic_load_n(&state->thermalUsesInterface, __ATOMIC_ACQUIRE)) {
            report[TB4117ChannelFlags] |= TB4117ChannelInterfaceTransport;
        }
        state->thermalReady = status == kIOReturnSuccess;
        state->thermalProbeComplete = true;
    }
    if (trace != nullptr && !state->thermalReady) {
        const auto stage = static_cast<unsigned>(report[TB4117ChannelStage]);
        const auto detail = stage == TB4117SnapshotCheckVersion ? report[TB4117ChannelVersionWord] :
                                                                report[TB4117ChannelAdvertisedSize];
        *trace = {stage, static_cast<uint32_t>(detail)};
    }
    return static_cast<kern_return_t>(report[TB4117ChannelStatus]);
}

kern_return_t selectThermalCommand(TB4117USBDriver_IVars* state, uint8_t group, uint8_t command,
                                   ThermalTrace* trace = nullptr) {
    const auto status = initializeThermal(state, trace);
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (trace != nullptr) {
        *trace = {TB4117SnapshotSelectCommand, command};
    }
    if (state->selectedThermalGroup == group && state->selectedThermalCommand == command) return kIOReturnSuccess;
    uint8_t length[4]{};
    uint16_t count = 0;
    // The SDK preflights the command register before selecting a different task.
    transferControl(state, ClassInterfaceIn, GetLength, 0x0500, ThermalUnitIndex, length,
                    state->thermalLengthRequest == 2 ? 2 : 4, count, 120);
    uint8_t selection[] = {group, command};
    const auto selected = xu(state, ClassInterfaceOut, SetCurrent, 5, selection, sizeof(selection));
    state->selectedThermalGroup = selected == kIOReturnSuccess ? group : 0;
    state->selectedThermalCommand = selected == kIOReturnSuccess ? command : 0;
    return selected;
}

kern_return_t readCameraField(TB4117USBDriver_IVars* state, CameraField field, uint8_t* bytes,
                              uint16_t& wireSize, bool& announced, uint64_t* result) {
    announced = false;
    ThermalTrace trace;
    auto status = selectThermalCommand(state, field.group, field.command, &trace);
    if (status != kIOReturnSuccess) {
        static_assert(static_cast<unsigned>(TB4117SnapshotSelectCommand) == static_cast<unsigned>(TB4117ControlSelect));
        result[TB4117ControlStage] = trace.stage;
        result[TB4117ControlDetail] = trace.detail;
        return status;
    }
    uint32_t length = 0;
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        status = xuLength(state, field.group, length);
        if ((status == kIOReturnSuccess && length != 0) ||
            (status != kIOReturnSuccess && status != kIOReturnUnderrun && status != kIOReturnTimeout)) {
            break;
        }
        if (attempt < 2) {
            IOSleep(25);
        }
    }
    result[TB4117ControlStage] = TB4117ControlLength;
    result[TB4117ControlDetail] = length;
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (length > 64) return kIOReturnUnsupported;
    announced = length != 0;
    if (!announced) length = field.wireSize;
    if (length == 0) return kIOReturnUnsupported;
    wireSize = static_cast<uint16_t>(length);
    result[TB4117ControlStage] = TB4117ControlRead;
    status = xu(state, ClassInterfaceIn, GetCurrent, field.group, bytes, wireSize);
    if (status == kIOReturnSuccess) {
        uint32_t sample = 0;
        for (unsigned i = 0; i < length && i < sizeof(sample); ++i) {
            sample |= static_cast<uint32_t>(bytes[i]) << (8 * i);
        }
        result[TB4117ControlSample] = sample;
    }
    return status;
}

bool isExposure(uint64_t setting) { return setting == TB4117Brightness || setting == TB4117Contrast; }

kern_return_t standardExposure(TB4117USBDriver_IVars* state, uint64_t setting, uint64_t request, uint64_t* out) {
    const bool signedValue = setting == TB4117Brightness;
    const uint8_t bit = signedValue ? 1 : 2;
    if (!state->descriptors.processingUnit || !(state->descriptors.processingControls & bit)) {
        return kIOReturnUnsupported;
    }
    const uint16_t index = (static_cast<uint16_t>(state->descriptors.processingUnit) << 8) | uvc::VideoControlInterface;
    const uint16_t controlSelector = static_cast<uint16_t>(signedValue ? 2 : 3) << 8;
    out[TB4117ControlTransport] = TB4117ControlUVC;
    out[TB4117ControlStage] = TB4117ControlLength;
    uint8_t capabilities = 0;
    auto status = control(state, ClassInterfaceIn, GetInformation, controlSelector, &capabilities, 1, index);
    out[TB4117ControlDetail] = capabilities;
    if (status == kIOReturnSuccess && (capabilities & 1) == 0) return kIOReturnUnsupported;
    if (status != kIOReturnSuccess) capabilities = 0;

    const auto get = [&](uint8_t code, int32_t& value) -> kern_return_t {
        uint8_t bytes[2]{};
        const auto got = control(state, ClassInterfaceIn, code, controlSelector, bytes, sizeof(bytes), index);
        const uint16_t word = uvc::readLE16(bytes);
        value = signedValue && word >= 32768 ? static_cast<int32_t>(word) - 65536 : word;
        return got;
    };
    out[TB4117ControlStage] = TB4117ControlRead;
    int32_t current = 0, minimum = 0, maximum = 0, step = 1;
    status = get(GetCurrent, current);
    if (status != kIOReturnSuccess) {
        return status;
    }
    const bool hasRange = (capabilities & 6) == 2 && get(GetMinimum, minimum) == kIOReturnSuccess &&
                          get(GetMaximum, maximum) == kIOReturnSuccess &&
                          maximum > minimum && current >= minimum && current <= maximum;
    if (hasRange) {
        // Some UVC processing units stall GET_RES. A missing step allows read-only operation.
        uint8_t bytes[2]{};
        status = control(state, ClassInterfaceIn, GetResolution, controlSelector, bytes, sizeof(bytes), index);
        step = status == kIOReturnSuccess ? uvc::readLE16(bytes) : 0;
        out[TB4117ControlMinimum] = static_cast<uint32_t>(minimum);
        out[TB4117ControlMaximum] = static_cast<uint32_t>(maximum);
        out[TB4117ControlIncrement] = step;
    }
    const bool writable = hasRange && step > 0 && (capabilities & 6) == 2;
    out[TB4117ControlWritable] = writable;
    out[TB4117ControlValue] = static_cast<uint32_t>(current);
    if (request != UINT64_MAX) {
        if (!writable) return kIOReturnUnsupported;
        if (request > UINT32_MAX) return kIOReturnBadArgument;
        const int32_t desired = static_cast<int32_t>(static_cast<uint32_t>(request));
        if (desired < minimum || desired > maximum || (desired - minimum) % step != 0) {
            return kIOReturnBadArgument;
        }
        if (desired != current) {
            out[TB4117ControlStage] = TB4117ControlWrite;
            uint8_t bytes[] = {static_cast<uint8_t>(desired), static_cast<uint8_t>(static_cast<uint16_t>(desired) >> 8)};
            status = control(state, ClassInterfaceOut, SetCurrent, controlSelector, bytes, sizeof(bytes), index);
            if (status != kIOReturnSuccess) return status;
            out[TB4117ControlStage] = TB4117ControlReadback;
            status = get(GetCurrent, current);
            if (status != kIOReturnSuccess) return status;
            out[TB4117ControlValue] = static_cast<uint32_t>(current);
            if (desired != current) return kIOReturnIOError;
        }
    }
    out[TB4117ControlStage] = TB4117ControlComplete;
    return kIOReturnSuccess;
}

kern_return_t vendorCorrection(TB4117USBDriver_IVars* state, bool background, uint64_t request, uint64_t* out) {
    ThermalTrace trace;
    auto status = selectThermalCommand(state, ImageCommandGroup, background ? 3 : 4, &trace);
    if (status != kIOReturnSuccess) {
        out[TB4117ControlStage] = trace.stage;
        out[TB4117ControlDetail] = trace.detail;
        return status;
    }
    uint32_t length = 0;
    status = xuLength(state, ImageCommandGroup, length);
    out[TB4117ControlStage] = TB4117ControlLength;
    out[TB4117ControlDetail] = length;
    if (status != kIOReturnSuccess || length != 1) return status != kIOReturnSuccess ? status : kIOReturnUnsupported;
    out[TB4117ControlWritable] = TB4117WriteOnly;
    if (request == UINT64_MAX) {
        out[TB4117ControlStage] = TB4117ControlWriteOnlyAvailable;
        return kIOReturnSuccess;
    }
    if (request != 1) return kIOReturnBadArgument;
    out[TB4117ControlStage] = TB4117ControlWrite;
    uint8_t channel = 1;
    status = xu(state, ClassInterfaceOut, SetCurrent, ImageCommandGroup, &channel, sizeof(channel));
    if (status == kIOReturnSuccess) out[TB4117ControlStage] = TB4117ControlSent;
    return status;
}

class ExclusiveAccess {
public:
    explicit ExclusiveAccess(bool& flag) : flag(flag),
        acquired(!__atomic_exchange_n(&flag, true, __ATOMIC_ACQUIRE)) {}
    ~ExclusiveAccess() {
        if (acquired) {
            __atomic_store_n(&flag, false, __ATOMIC_RELEASE);
        }
    }
    explicit operator bool() const { return acquired; }

private:
    bool& flag;
    bool acquired;
};
} // namespace

bool TB4117USBDriver::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(TB4117USBDriver_IVars, 1);
    return ivars != nullptr;
}

void TB4117USBDriver::free() {
    if (ivars != nullptr) {
        OSSafeReleaseNULL(ivars->setupQueue);
        if (ivars->progressLock != nullptr) {
            IOLockFree(ivars->progressLock);
        }
        OSSafeReleaseNULL(ivars->buffer);
        OSSafeReleaseNULL(ivars->pipe);
        OSSafeReleaseNULL(ivars->interface);
        OSSafeReleaseNULL(ivars->device);
        IOSafeDeleteNULL(ivars, TB4117USBDriver_IVars, 1);
    }
    super::free();
}

kern_return_t TB4117USBDriver::Start_Impl(IOService* provider) {
    const auto start = Start(provider, SUPERDISPATCH);
    if (start != kIOReturnSuccess) {
        return start;
    }

    auto* device = OSDynamicCast(IOUSBHostDevice, provider);
    if (device == nullptr) {
        return kIOReturnUnsupported;
    }
    ivars->progressLock = IOLockAlloc();
    if (ivars->progressLock == nullptr) {
        return kIOReturnNoMemory;
    }
    const auto queueStatus = IODispatchQueue::Create("TB4117VideoSetup", 0, 0, &ivars->setupQueue);
    if (queueStatus != kIOReturnSuccess) {
        return queueStatus;
    }
    device->retain();
    ivars->owner = this;
    ivars->device = device;
    ivars->info[TB4117InfoVersion] = TB4117DriverProtocolVersion;

    const auto status = configureUSBDevice(ivars, this);
    ivars->info[TB4117InfoStatus] = static_cast<uint32_t>(status);
    publishVideoStatus(ivars);
    const auto stage = static_cast<unsigned>(ivars->info[TB4117InfoStage]);
    SetName(TB4117_DRIVER_NAME);
    const auto published = RegisterService();
    os_log(OS_LOG_DEFAULT, "TB4117: USB startup stage %u, error 0x%08x, register 0x%08x",
           stage, static_cast<unsigned>(status), static_cast<unsigned>(published));
    if (published != kIOReturnSuccess) {
        closeUSBDevice(ivars, this);
    }
    return published;
}

kern_return_t TB4117USBDriver::Stop_Impl(IOService* provider) {
    __atomic_store_n(&ivars->stopping, true, __ATOMIC_RELEASE);
    closeThermalInterface(ivars);
    closeVideoInterface(ivars, this);
    closeUSBDevice(ivars, this);
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t TB4117USBDriver::NewUserClient_Impl(uint32_t type, IOUserClient** userClient) {
    if (type != 0 || userClient == nullptr) {
        return kIOReturnBadArgument;
    }
    *userClient = nullptr;
    IOService* service = nullptr;
    const auto status = Create(this, "UserClientProperties", &service);
    if (status != kIOReturnSuccess) {
        return status;
    }
    auto* client = OSDynamicCast(TB4117USBClient, service);
    if (client == nullptr) {
        OSSafeReleaseNULL(service);
        return kIOReturnUnsupported;
    }
    *userClient = client;
    return kIOReturnSuccess;
}

kern_return_t TB4117USBDriver::StartVideo(unsigned startingIndex) {
    IOLockLock(ivars->progressLock);
    if (__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) {
        IOLockUnlock(ivars->progressLock);
        return kIOReturnNoDevice;
    }
    auto* progress = ivars->publishedInfo;
    if (progress[TB4117InfoSetupState] == TB4117SetupRunning) {
        IOLockUnlock(ivars->progressLock);
        return kIOReturnBusy;
    }
    progress[TB4117InfoSetupState] = TB4117SetupRunning;
    progress[TB4117InfoStage] = TB4117StageVideoQueued;
    progress[TB4117InfoOperation] = TB4117OperationNone;
    progress[TB4117InfoStatus] = kIOReturnSuccess;
    IOLockUnlock(ivars->progressLock);

    retain();
    ivars->setupQueue->DispatchAsync(^{
        RunVideoSetup(startingIndex);
        release();
    });
    return kIOReturnSuccess;
}

kern_return_t TB4117USBDriver::RequestVideoLinkReset() {
    IOLockLock(ivars->progressLock);
    auto* progress = ivars->publishedInfo;
    if (__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE) ||
        ivars->videoLinkResetRequested || progress[TB4117InfoSetupState] != TB4117SetupFinished ||
        progress[TB4117InfoStatus] != static_cast<uint32_t>(kIOReturnNotResponding)) {
        IOLockUnlock(ivars->progressLock);
        return kIOReturnNotReady;
    }
    ivars->videoLinkResetRequested = true;
    progress[TB4117InfoSetupState] = TB4117SetupRunning;
    progress[TB4117InfoStage] = TB4117StageResetVideoLink;
    progress[TB4117InfoOperation] = TB4117OperationNone;
    IOLockUnlock(ivars->progressLock);

    retain();
    ivars->setupQueue->DispatchAsync(^{
        RunVideoLinkReset();
        release();
    });
    return kIOReturnSuccess;
}

void TB4117USBDriver::RunVideoLinkReset() {
    ExclusiveAccess control(ivars->controlling);
    ExclusiveAccess read(ivars->reading);
    auto status = kIOReturnBusy;
    if (control && read && !__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) {
        closeThermalInterface(ivars);
        closeVideoInterface(ivars, this);
        // Reset terminates this provider. Dispatch from the setup queue so it can reenumerate.
        status = ivars->device->Reset();
    }
    if (status != kIOReturnSuccess && !__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) {
        ivars->info[TB4117InfoStatus] = static_cast<uint32_t>(status);
        ivars->info[TB4117InfoSetupState] = TB4117SetupFinished;
        publishStage(ivars, TB4117StageResetVideoLink);
    }
}

void TB4117USBDriver::CopyVideoStatus(uint64_t* output) {
    IOLockLock(ivars->progressLock);
    memcpy(output, ivars->publishedInfo, sizeof(ivars->publishedInfo));
    IOLockUnlock(ivars->progressLock);
}

kern_return_t TB4117USBDriver::CopyUVCDescriptor(uint64_t index, uint64_t* output) {
    IOLockLock(ivars->progressLock);
    const auto& parsed = ivars->publishedDescriptors;
    if (!parsed.hasVideoStreamingInterface || (index != 0 && index >= parsed.extensionUnitCount)) {
        IOLockUnlock(ivars->progressLock);
        return kIOReturnNotFound;
    }
    output[TB4117DescriptorDevice] = ivars->publishedDeviceRevision | (uint64_t(parsed.version) << 16) |
        (uint64_t(parsed.processingUnit) << 32) | (uint64_t(parsed.processingControls) << 40) |
        (uint64_t(parsed.extensionUnitCount) << 48);
    const auto& unit = parsed.extensionUnits[index];
    output[TB4117DescriptorUnit] = unit.id | (uint64_t(unit.declaredControls) << 8) | (uint64_t(unit.controlBytes) << 16);
    output[TB4117DescriptorSelectors] = unit.selectors;
    output[TB4117DescriptorGUIDFirst] = unit.guidFirst;
    output[TB4117DescriptorGUIDLast] = unit.guidLast;
    IOLockUnlock(ivars->progressLock);
    return kIOReturnSuccess;
}

void TB4117USBDriver::RunVideoSetup(unsigned startingIndex) {
    ivars->info[TB4117InfoSetupState] = TB4117SetupRunning;
    ivars->info[TB4117InfoStatus] = kIOReturnSuccess;
    kern_return_t status = kIOReturnBusy;
    {
        ExclusiveAccess control(ivars->controlling);
        ExclusiveAccess read(ivars->reading);
        if (control && read) {
            ivars->streamReady = false;
            __atomic_store_n(&ivars->videoFlowed, false, __ATOMIC_RELEASE);
            closeThermalInterface(ivars);
            ivars->thermalProbeComplete = false;
            ivars->thermalReady = false;
            ivars->legacyControlsInitialized = false;
            ivars->legacyFlipLength = 0;
            ivars->legacyThermometryLength = 0;
            ivars->legacyStreamLength = 0;
            ivars->legacyMeasurementModeLength = 0;
            ivars->legacyImageAvailable = 0;
            ivars->videoControlValidated = false;
            ivars->thermalLengthRequest = 0;
            ivars->selectedThermalGroup = 0;
            ivars->selectedThermalCommand = 0;
            memset(ivars->thermalProbe, 0, sizeof(ivars->thermalProbe));
            IOLockLock(ivars->progressLock);
            ivars->thermalAttemptCount = 0;
            IOLockUnlock(ivars->progressLock);
            status = openVideoStream(ivars, startingIndex);
            if (__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) status = kIOReturnNoDevice;
            ivars->streamReady = status == kIOReturnSuccess;
        }
    }

    ivars->info[TB4117InfoStatus] = static_cast<uint32_t>(status);
    ivars->info[TB4117InfoSetupState] = TB4117SetupFinished;
    os_log(OS_LOG_DEFAULT, "TB4117: USB stage %u, error 0x%08x",
           static_cast<unsigned>(ivars->info[TB4117InfoStage]), static_cast<unsigned>(status));
    publishVideoStatus(ivars);
}

kern_return_t TB4117USBDriver::ReadPayload(void* output, uint32_t* length) {
    *length = 0;
    if (__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    ExclusiveAccess read(ivars->reading);
    if (!read) {
        return kIOReturnBusy;
    }
    if (!ivars->streamReady) {
        return kIOReturnNotReady;
    }

    uint32_t transferred = 0;
    auto status = ivars->pipe->IO(ivars->buffer, TB4117PayloadCapacity, &transferred, ReadTimeoutMS);
    if (transferred > TB4117PayloadCapacity) {
        status = kIOReturnOverrun;
    } else if (transferred != 0 && (status == kIOReturnSuccess || status == kIOReturnUnderrun)) {
        memcpy(output, reinterpret_cast<const void*>(ivars->range.address), transferred);
        *length = transferred;
        __atomic_store_n(&ivars->videoFlowed, true, __ATOMIC_RELEASE);
        status = kIOReturnSuccess;
    }
    return status;
}

namespace {
kern_return_t legacySharedSetting(TB4117USBDriver_IVars* state, uint64_t setting, uint64_t request, uint64_t* out) {
    const auto field = thermalxu::legacyBlock(setting);
    out[TB4117ControlStage] = TB4117ControlRead;
    if (field.wireSize == 0) return kIOReturnUnsupported;
    uint8_t* bytes = field.group == 2 ? state->legacyFlip :
        (field.command == 1 ? state->legacyThermometry :
            (setting == TB4117MeasurementMode ? state->legacyMeasurementMode : state->legacyStream));
    auto& size = field.group == 2 ? state->legacyFlipLength :
        (field.command == 1 ? state->legacyThermometryLength :
            (setting == TB4117MeasurementMode ? state->legacyMeasurementModeLength : state->legacyStreamLength));

    const auto read = [&] {
        size = 0;
        auto status = legacyInit(state);
        if (status != kIOReturnSuccess) return status;
        status = legacyGet(state, field.group, field.command, true, bytes, field.wireSize, size);
        out[TB4117ControlDetail] = size;
        if (status == kIOReturnSuccess && !thermalxu::validatedBlock(field, bytes, size)) {
            // Another switch can still be present in a shorter thermometry reply.
            if (field.group != 3 || field.command != 1 ||
                !thermalxu::validatedBlock(thermalxu::legacyBlock(TB4117OverlayMax), bytes, size)) size = 0;
            return kIOReturnUnsupported;
        }
        return status;
    };
    if (request == TB4117_LEGACY_READ_CURRENT) {
        const auto status = read();
        if (status != kIOReturnSuccess) return status;
    }
    uint32_t value = 0;
    if (!thermalxu::validatedBlock(field, bytes, size) || !thermalxu::blockValue(field, bytes, size, value)) {
        return kIOReturnNotReady;
    }
    out[TB4117ControlValue] = value;
    out[TB4117ControlMinimum] = setting == TB4117Emissivity || setting == TB4117MeasurementMode ? 1 : 0;
    out[TB4117ControlMaximum] = field.maximum;
    out[TB4117ControlIncrement] = 1;
    out[TB4117ControlWritable] = setting != TB4117StreamCoding && setting != TB4117TemperatureRange && size == field.wireSize;
    out[TB4117ControlStage] = TB4117ControlComplete;
    if (request == TB4117_LEGACY_READ_CURRENT || request == UINT64_MAX) return kIOReturnSuccess;
    if (!out[TB4117ControlWritable]) return kIOReturnUnsupported;
    if (request < out[TB4117ControlMinimum] || request > field.maximum) return kIOReturnBadArgument;
    if (out[TB4117ControlValue] == request) return kIOReturnSuccess;

    // Preserve the complete thermometry block, including its calibration fields.
    uint8_t packet[thermalxu::LegacyHeaderSize + thermalxu::LegacyBlockCapacity];
    if (!thermalxu::editLegacyBlock(field, bytes, size, request, packet)) return kIOReturnBadMedia;
    out[TB4117ControlStage] = TB4117ControlWrite;
    uint32_t written = 0;
    const auto status = legacySet(state, static_cast<uint16_t>(field.group) << 8, packet,
                                  size + thermalxu::LegacyHeaderSize, &written);
    out[TB4117ControlDetail] = written;
    size = 0;
    if (status != kIOReturnSuccess) return status;
    const auto readback = read();
    if (readback != kIOReturnSuccess) {
        out[TB4117ControlStage] = TB4117ControlSent;
        out[TB4117ControlWritable] = TB4117WriteOnly;
        out[TB4117ControlDetail] = static_cast<uint32_t>(readback);
        return kIOReturnSuccess;
    }
    if (!thermalxu::blockValue(field, bytes, size, value)) return kIOReturnBadMedia;
    out[TB4117ControlValue] = value;
    out[TB4117ControlStage] = out[TB4117ControlValue] == request ? TB4117ControlComplete : TB4117ControlReadback;
    return out[TB4117ControlValue] == request ? kIOReturnSuccess : kIOReturnIOError;
}

kern_return_t legacyCameraSetting(TB4117USBDriver_IVars* state, uint64_t setting, uint64_t request, uint64_t* out) {
    const auto layout = thermalxu::legacySetting(setting);
    out[TB4117ControlTransport] = TB4117ControlThermalLegacy;
    if (!(state->thermalProbe[TB4117ChannelFlags] & TB4117ChannelLegacyWriteCandidate)) {
        out[TB4117ControlStage] = TB4117ControlLayout;
        return kIOReturnUnsupported;
    }
    if (layout.size == 0) return legacySharedSetting(state, setting, request, out);
    out[TB4117ControlWritable] = TB4117WriteOnly;
    out[TB4117ControlMinimum] = layout.minimum;
    out[TB4117ControlMaximum] = layout.maximum;
    out[TB4117ControlIncrement] = 1;
    out[TB4117ControlStage] = TB4117ControlWriteOnlyAvailable;
    const uint8_t imageBit = setting <= TB4117Palette ? static_cast<uint8_t>(1U << setting) : 0;
    const auto readImageValue = [&]() -> kern_return_t {
        if (imageBit == 0) return kIOReturnUnsupported;
        state->legacyImageAvailable &= ~imageBit;
        out[TB4117ControlStage] = TB4117ControlRead;
        auto status = legacyInit(state);
        if (status != kIOReturnSuccess) return status;
        const auto field = thermalxu::legacyBlock(setting);
        uint8_t bytes[24]{};
        uint16_t size = 0;
        status = legacyGet(state, field.group, field.command, true, bytes, field.wireSize, size);
        out[TB4117ControlDetail] = size;
        if (status != kIOReturnSuccess) return status;
        if (!thermalxu::validatedBlock(field, bytes, size)) return kIOReturnBadMedia;
        state->legacyImageValues[setting] = bytes[field.offset];
        state->legacyImageAvailable |= imageBit;
        out[TB4117ControlValue] = bytes[field.offset];
        out[TB4117ControlWritable] = 1;
        out[TB4117ControlStage] = TB4117ControlComplete;
        return kIOReturnSuccess;
    };
    if (request == TB4117_LEGACY_READ_CURRENT) return readImageValue();
    const bool confirmed = (state->legacyImageAvailable & imageBit) != 0;
    const bool sendPalette = setting == TB4117Palette && request != UINT64_MAX;
    if (confirmed && !sendPalette) {
        out[TB4117ControlValue] = state->legacyImageValues[setting];
        out[TB4117ControlWritable] = 1;
        out[TB4117ControlStage] = TB4117ControlComplete;
        if (request == out[TB4117ControlValue]) return kIOReturnSuccess;
    }
    if (request == UINT64_MAX) return kIOReturnSuccess;

    const auto send = [state, out](uint16_t selector, uint8_t* bytes, uint16_t size) -> kern_return_t {
        const bool initialization = selector == 0x0300;
        out[TB4117ControlStage] = initialization ? TB4117ControlLegacyInitialize : TB4117ControlWrite;
        if (initialization) state->thermalProbe[TB4117ChannelFlags] |= TB4117ChannelLegacyInitTried;
        uint32_t transferred = 0;
        const auto status = legacySet(state, selector, bytes, size, &transferred);
        out[TB4117ControlDetail] = transferred;
        return status;
    };
    const auto status = thermalxu::sendLegacySetting(state->legacyControlsInitialized, setting, request,
                                                     kIOReturnBadArgument, send);
    if (status != kIOReturnSuccess) return status;
    if (sendPalette) {
        // The legacy palette setter can change the video while its getter returns a stale value.
        state->legacyImageAvailable &= ~imageBit;
    } else if (confirmed) {
        const auto readback = readImageValue();
        if (readback == kIOReturnSuccess) {
            if (out[TB4117ControlValue] == request) return kIOReturnSuccess;
            out[TB4117ControlStage] = TB4117ControlReadback;
            return kIOReturnIOError;
        }
        out[TB4117ControlDetail] = static_cast<uint32_t>(readback);
    }
    out[TB4117ControlWritable] = TB4117WriteOnly;
    out[TB4117ControlStage] = TB4117ControlSent;
    return kIOReturnSuccess;
}

kern_return_t decodeCameraField(uint64_t setting, CameraField field, const uint8_t* bytes,
                                uint16_t size, uint64_t* out) {
    out[TB4117ControlStage] = TB4117ControlLayout;
    const bool known = field.wireSize != 0 ? size == field.wireSize : size == 32 || size == 47;
    uint32_t value = 0;
    if (known && field.offset + field.width <= size) {
        if (setting == TB4117MeasurementMode) {
            if (!thermalxu::readMeasurementMode(bytes, size, value)) return kIOReturnUnsupported;
        } else {
            value = thermalxu::fieldValue(bytes + field.offset, field.width);
        }
        out[TB4117ControlWritable] = 1;
    } else if (isExposure(setting) && (size == 4 || size == 5)) {
        // Five bytes carry the channel and a LE32 value. The four-byte response has no channel.
        value = uvc::readLE32(bytes + (size == 5 ? 1 : 0));
        out[TB4117ControlWritable] = size == 5;
    } else {
        return kIOReturnUnsupported;
    }
    if (setting == TB4117StreamCoding || setting == TB4117TemperatureRange) out[TB4117ControlWritable] = 0;
    if (value > field.limit && setting != TB4117Palette) {
        out[TB4117ControlWritable] = 0;
        return kIOReturnUnsupported;
    }
    out[TB4117ControlValue] = value;
    out[TB4117ControlMinimum] = setting == TB4117Palette || setting == TB4117Emissivity || setting == TB4117MeasurementMode ? 1 : 0;
    if (value < out[TB4117ControlMinimum]) {
        out[TB4117ControlWritable] = 0;
        return kIOReturnUnsupported;
    }
    out[TB4117ControlMaximum] = field.limit;
    out[TB4117ControlIncrement] = 1;
    return kIOReturnSuccess;
}

kern_return_t vendorSetting(TB4117USBDriver_IVars* state, uint64_t setting, uint64_t request,
                            uint32_t transport, uint64_t* out) {
    ThermalTrace trace;
    const auto ready = initializeThermal(state, &trace);
    out[TB4117ControlTransport] = TB4117ControlThermalXU;
    if (ready != kIOReturnSuccess) {
        out[TB4117ControlStage] = trace.stage;
        out[TB4117ControlDetail] = trace.detail;
        return ready;
    }
    if (transport != 0 && transport != TB4117ControlThermalXU) return kIOReturnNotReady;
    if (setting == TB4117CalibrateManually || setting == TB4117CalibrateBackground) {
        return vendorCorrection(state, setting == TB4117CalibrateBackground, request, out);
    }
    const auto field = CameraFields[setting];
    uint8_t bytes[64]{};
    uint16_t size = 0;
    bool announced = false;
    auto status = readCameraField(state, field, bytes, size, announced, out);
    // UHikCamera sets the palette with a fresh enhancement block. The firmware
    // must first advertise the matching SET layout.
    const bool getterUnavailable = status == kUSBHostReturnPipeStalled || status == kIOReturnUnsupported ||
        status == kIOReturnUnderrun || status == kIOReturnBadMedia;
    const bool canSendPalette = setting == TB4117Palette && getterUnavailable &&
        announced && size == field.wireSize && out[TB4117ControlStage] == TB4117ControlRead;
    if (canSendPalette) {
        out[TB4117ControlWritable] = TB4117WriteOnly;
        out[TB4117ControlMaximum] = field.limit;
        out[TB4117ControlMinimum] = 1;
        out[TB4117ControlIncrement] = 1;
        out[TB4117ControlStage] = TB4117ControlWriteOnlyAvailable;
        if (request == UINT64_MAX) return kIOReturnSuccess;
        if (request > UINT32_MAX || !thermalxu::knownPalette(static_cast<uint32_t>(request))) return kIOReturnBadArgument;
        memset(bytes, 0, sizeof(bytes));
        bytes[0] = 1;
        bytes[field.offset] = static_cast<uint8_t>(request);
        out[TB4117ControlStage] = TB4117ControlWrite;
        status = xu(state, ClassInterfaceOut, SetCurrent, field.group, bytes, field.wireSize);
        if (status == kIOReturnSuccess) out[TB4117ControlStage] = TB4117ControlSent;
        return status;
    }
    if (status != kIOReturnSuccess) return status;
    status = decodeCameraField(setting, field, bytes, size, out);
    if (status != kIOReturnSuccess) return status;
    if (!announced) out[TB4117ControlWritable] = 0;
    if (request != UINT64_MAX) {
        if (!out[TB4117ControlWritable]) return kIOReturnUnsupported;
        if (request < out[TB4117ControlMinimum] || request > field.limit) return kIOReturnBadArgument;
        if (setting == TB4117Palette && !thermalxu::knownPalette(static_cast<uint32_t>(request))) return kIOReturnBadArgument;
        if (out[TB4117ControlValue] != request) {
            out[TB4117ControlStage] = TB4117ControlWrite;
            bytes[0] = 1;
            if (setting == TB4117MeasurementMode) {
                if (!thermalxu::writeMeasurementMode(bytes, size, request)) return kIOReturnBadArgument;
            } else if (isExposure(setting) && size == 5) {
                uvc::writeLE32(bytes + field.offset, static_cast<uint32_t>(request));
            } else {
                thermalxu::setFieldValue(bytes + field.offset, field.width, static_cast<uint32_t>(request));
            }
            status = xu(state, ClassInterfaceOut, SetCurrent, field.group, bytes, size);
            if (status != kIOReturnSuccess) return status;
            const uint16_t writtenSize = size;
            status = readCameraField(state, field, bytes, size, announced, out);
            if (status != kIOReturnSuccess) {
                out[TB4117ControlStage] = TB4117ControlSent;
                out[TB4117ControlDetail] = static_cast<uint32_t>(status);
                out[TB4117ControlWritable] = TB4117WriteOnly;
                out[TB4117ControlValue] = 0;
                return kIOReturnSuccess;
            }
            if (status == kIOReturnSuccess) status = decodeCameraField(setting, field, bytes, size, out);
            if (!announced) out[TB4117ControlWritable] = 0;
            out[TB4117ControlStage] = TB4117ControlReadback;
            if (status != kIOReturnSuccess) return status;
            if (size != writtenSize || out[TB4117ControlValue] != request) return kIOReturnIOError;
        }
    }
    out[TB4117ControlStage] = TB4117ControlComplete;
    return kIOReturnSuccess;
}
}

void TB4117USBDriver::ProbeThermalChannel(bool retry, uint64_t* output) {
    memset(output, 0, TB4117ChannelResultCount * sizeof(uint64_t));
    ExclusiveAccess access(ivars->controlling);
    if (!access || !ivars->streamReady) {
        output[TB4117ChannelStatus] = static_cast<uint32_t>(access ? kIOReturnNotReady : kIOReturnBusy);
        return;
    }
    if (retry && ivars->thermalProbeComplete && !ivars->thermalReady &&
        !(ivars->thermalProbe[TB4117ChannelFlags] & TB4117ChannelLegacyWriteCandidate)) {
        const auto interface = ivars->thermalProbe[TB4117ChannelIndex];
        const auto triedInterface = ivars->thermalProbe[TB4117ChannelFlags] & TB4117ChannelTriedInterface;
        memset(ivars->thermalProbe, 0, sizeof(ivars->thermalProbe));
        if (hasThermalInterface(ivars)) {
            ivars->thermalProbe[TB4117ChannelFlags] = triedInterface;
            ivars->thermalProbe[TB4117ChannelIndex] = interface;
        }
        ivars->thermalProbeComplete = false;
    }
    const auto status = initializeThermal(ivars, nullptr);
    memcpy(output, ivars->thermalProbe, sizeof(ivars->thermalProbe));
    output[TB4117ChannelStatus] = static_cast<uint32_t>(status);
}

kern_return_t TB4117USBDriver::CopyThermalAttempt(uint64_t index, uint64_t* output) {
    IOLockLock(ivars->progressLock);
    const auto total = ivars->thermalAttemptCount;
    const auto available = total < TB4117AttemptCapacity ? total : static_cast<unsigned>(TB4117AttemptCapacity);
    if (index >= available) {
        IOLockUnlock(ivars->progressLock);
        return kIOReturnNotFound;
    }
    memcpy(output, ivars->thermalAttempts[(total - available + index) % TB4117AttemptCapacity],
           TB4117AttemptResultCount * sizeof(uint64_t));
    IOLockUnlock(ivars->progressLock);
    return kIOReturnSuccess;
}

void TB4117USBDriver::ReadWriteCameraSetting(uint64_t setting, uint64_t request, uint64_t* out) {
    memset(out, 0, TB4117ControlResultCount * sizeof(uint64_t));
    out[TB4117ControlDeviceError] = UINT32_MAX;
    if (setting >= TB4117SettingCount) {
        out[TB4117ControlStatus] = static_cast<uint32_t>(kIOReturnBadArgument);
        return;
    }
    ExclusiveAccess access(ivars->controlling);
    if (!access || !ivars->streamCommitted) {
        out[TB4117ControlStatus] = static_cast<uint32_t>(access ? kIOReturnNotReady : kIOReturnBusy);
        return;
    }
    const bool readOnly = request == UINT64_MAX;
    const uint32_t transport = readOnly ? 0 : static_cast<uint32_t>(request >> 32);
    const uint64_t value = readOnly ? UINT64_MAX : static_cast<uint32_t>(request);
    if (transport == TB4117ControlThermalLegacy ||
        (readOnly && (ivars->thermalProbe[TB4117ChannelFlags] & TB4117ChannelLegacyWriteCandidate))) {
        out[TB4117ControlStatus] = static_cast<uint32_t>(legacyCameraSetting(ivars, setting, value, out));
        return;
    }
    kern_return_t status = kIOReturnUnsupported;
    uint64_t standardReadOnly[TB4117ControlResultCount]{};
    bool haveStandardReadOnly = false;
    if (isExposure(setting) && (readOnly || transport == TB4117ControlUVC)) {
        status = standardExposure(ivars, setting, value, out);
        haveStandardReadOnly = readOnly && status == kIOReturnSuccess && !out[TB4117ControlWritable];
        if (haveStandardReadOnly) memcpy(standardReadOnly, out, sizeof(standardReadOnly));
    }
    // A write must go through the same transport that supplied the editable value.
    if ((!readOnly && transport == TB4117ControlUnknown) || transport == TB4117ControlThermalXU ||
        (readOnly && (status != kIOReturnSuccess || haveStandardReadOnly))) {
        memset(out, 0, TB4117ControlResultCount * sizeof(uint64_t));
        out[TB4117ControlDeviceError] = UINT32_MAX;
        status = vendorSetting(ivars, setting, value, transport, out);
        if (haveStandardReadOnly && (status != kIOReturnSuccess || !out[TB4117ControlWritable])) {
            memcpy(out, standardReadOnly, sizeof(standardReadOnly));
            status = kIOReturnSuccess;
        }
        if (status != kIOReturnSuccess && out[TB4117ControlStage] >= TB4117ControlSelect &&
            ivars->thermalReady && out[TB4117ControlDeviceError] == UINT32_MAX) {
            uint8_t cameraError = 0;
            if (xu(ivars, ClassInterfaceIn, GetCurrent, 6, &cameraError, sizeof(cameraError)) == kIOReturnSuccess) {
                out[TB4117ControlDeviceError] = cameraError;
            }
        }
    }
    out[TB4117ControlStatus] = static_cast<uint32_t>(status);
}

kern_return_t TB4117USBDriver::CameraSetting(uint64_t setting, uint64_t request, uint64_t* value) {
    if (request != UINT64_MAX && request > UINT32_MAX) return kIOReturnBadArgument;
    uint64_t result[TB4117ControlResultCount]{};
    ReadWriteCameraSetting(setting, request, result);
    if (result[TB4117ControlStatus] == 0) *value = result[TB4117ControlValue];
    return static_cast<kern_return_t>(static_cast<uint32_t>(result[TB4117ControlStatus]));
}

// System maintenance uses a closed set of SDK commands.
kern_return_t TB4117USBDriver::RunMaintenance(uint64_t action, uint64_t value, uint8_t* output,
                                              uint32_t* length, uint64_t* details) {
    *length = 0;
    if (action >= TB4117MaintenanceCommandCount || (action != TB4117MaintenanceWriteClock && value != 0)) {
        return kIOReturnBadArgument;
    }
    ExclusiveAccess access(ivars->controlling);
    if (!access) return kIOReturnBusy;
    if (!ivars->streamReady) return kIOReturnNotReady;
    ThermalTrace trace;
    const auto detected = initializeThermal(ivars, &trace);
    const bool legacy = (ivars->thermalProbe[TB4117ChannelFlags] & TB4117ChannelLegacyWriteCandidate) != 0;
    details[TB4117SnapshotStage] = trace.stage;
    details[TB4117SnapshotDetail] = trace.detail;
    if (!legacy && detected != kIOReturnSuccess) return detected;

    constexpr uint8_t System = 1;
    uint8_t command = action == TB4117MaintenanceReadInfo ? 1 : 5;
    if (action == TB4117MaintenanceReboot) command = 2;
    if (action == TB4117MaintenanceRestoreDefaults) command = 3;
    const bool reading = action == TB4117MaintenanceReadInfo || action == TB4117MaintenanceReadClock;
    const uint16_t expected = action == TB4117MaintenanceReadInfo ? 484 : 10;
    uint8_t clock[10]{};
    if (action == TB4117MaintenanceWriteClock && !thermalxu::encodeClock(value, clock)) return kIOReturnBadArgument;

    details[TB4117SnapshotStage] = TB4117SnapshotSelectCommand;
    auto status = legacy ? legacyInit(ivars) : selectThermalCommand(ivars, System, command);
    if (status != kIOReturnSuccess) return status;
    if (reading) {
        details[TB4117SnapshotStage] = TB4117SnapshotReadHeader;
        uint16_t received = 0;
        if (legacy) {
            status = legacyGet(ivars, System, command, false, output, expected, received);
        } else {
            uint32_t advertised = 0;
            status = xuLength(ivars, System, advertised);
            if (status != kIOReturnSuccess) return status;
            if (advertised != expected) return kIOReturnBadMedia;
            status = transferControl(ivars, ClassInterfaceIn, GetCurrent, 0x0100, ThermalUnitIndex,
                                     output, expected, received);
        }
        details[TB4117SnapshotDetail] = received;
        if (status != kIOReturnSuccess) return status;
        if (received != expected) return kIOReturnBadMedia;
        *length = received;
        details[TB4117SnapshotStage] = TB4117SnapshotComplete;
        return kIOReturnSuccess;
    }

    details[TB4117SnapshotStage] = TB4117SnapshotSendRequest;
    const uint16_t payloadSize = action == TB4117MaintenanceWriteClock ? sizeof(clock) : 0;
    if (legacy) {
        uint8_t packet[thermalxu::LegacyHeaderSize + sizeof(clock)] = {3, 1, command};
        memcpy(packet + thermalxu::LegacyHeaderSize, clock, payloadSize);
        status = legacySet(ivars, 0x0100, packet, payloadSize + thermalxu::LegacyHeaderSize);
    } else {
        uint32_t advertised = 0;
        status = xuLength(ivars, System, advertised);
        if (status != kIOReturnSuccess) return status;
        if (advertised != payloadSize) return kIOReturnBadMedia;
        status = xu(ivars, ClassInterfaceOut, SetCurrent, System, clock, payloadSize);
    }
    if (action == TB4117MaintenanceReboot || action == TB4117MaintenanceRestoreDefaults) {
        ivars->legacyControlsInitialized = false;
        ivars->legacyFlipLength = 0;
        ivars->legacyThermometryLength = 0;
        ivars->legacyStreamLength = 0;
        ivars->legacyMeasurementModeLength = 0;
        ivars->legacyImageAvailable = 0;
        ivars->selectedThermalGroup = 0;
        ivars->selectedThermalCommand = 0;
    }
    return status;
}

namespace {
kern_return_t legacyDoubleGet(TB4117USBDriver_IVars* state, uint8_t command, const uint8_t* request, uint16_t requestSize,
                              uint8_t* output, uint32_t capacity, uint32_t* length, ThermalTrace& trace) {
    *length = 0;
    trace = {TB4117SnapshotSelectCommand, command};
    const auto init = legacyInit(state);
    if (init != kIOReturnSuccess) return init;
    if (requestSize == 0 || requestSize > thermalxu::RegionRequestSize) return kIOReturnBadArgument;
    uint8_t packet[thermalxu::LegacyHeaderSize + thermalxu::RegionRequestSize] = {thermalxu::LegacyHeaderSize, 0, command};
    memcpy(packet + thermalxu::LegacyHeaderSize, request, requestSize);
    const auto receive = [&](uint8_t phase, uint8_t* target, uint16_t size, uint16_t& received) {
        return thermalxu::exchangeLegacy(ThermalCommandGroup, phase, packet, requestSize + thermalxu::LegacyHeaderSize,
                                         target, size, received, kIOReturnBadMedia,
            [state](uint8_t type, uint8_t action, uint16_t selector, uint8_t* data, uint16_t count, uint16_t& actual) {
                return traceLegacyControl(state, type, action, selector, data, count, actual, 5000);
            });
    };
    // The legacy reply length includes the three-byte header. Each chunk repeats the request.
    uint8_t header[4]{};
    uint16_t received = 0;
    trace = {TB4117SnapshotReadHeader, sizeof(header)};
    auto status = receive(thermalxu::LegacySnapshotLengthRequest, header, sizeof(header), received);
    trace.detail = received;
    if (status != kIOReturnSuccess) return status;
    if (received != sizeof(header)) return kIOReturnBadMedia;
    const uint32_t declared = (uint32_t(header[0]) << 24) | (uint32_t(header[1]) << 16) |
        (uint32_t(header[2]) << 8) | header[3];
    if (declared <= thermalxu::LegacyHeaderSize || declared - thermalxu::LegacyHeaderSize > capacity) {
        trace.detail = declared;
        return kIOReturnBadMedia;
    }
    const uint32_t total = declared - thermalxu::LegacyHeaderSize;
    constexpr auto chunk = thermalxu::LegacyPacketSize - thermalxu::LegacyHeaderSize;
    for (uint32_t offset = 0; offset < total; offset += received) {
        trace = {TB4117SnapshotReadChunks, offset};
        const uint16_t count = total - offset < chunk ? static_cast<uint16_t>(total - offset) : chunk;
        status = receive(GetCurrent, output + offset, count, received);
        if (status != kIOReturnSuccess) return status;
        if (received != count) return kIOReturnUnderrun;
    }
    *length = total;
    trace = {TB4117SnapshotComplete, total};
    return kIOReturnSuccess;
}

kern_return_t waitForThermalHeader(TB4117USBDriver_IVars* state, uint8_t command, uint16_t requestSize,
                                   uint32_t& headerLength) {
    // The camera can echo the request length until the radiometric capture is ready.
    if (command == SnapshotCommand) {
        IOSleep(50);
    }
    constexpr unsigned attempts = 6;
    for (unsigned attempt = 0; attempt < attempts; ++attempt) {
        if (attempt != 0) {
            IOSleep(45);
        }
        const auto status = xuLength(state, ThermalCommandGroup, headerLength);
        if (status != kIOReturnSuccess) {
            if ((status == kIOReturnTimeout || status == kIOReturnUnderrun) && attempt + 1 < attempts) {
                continue;
            }
            return status;
        }
        if (headerLength == 0 || (headerLength == requestSize && attempt + 1 < attempts)) {
            continue;
        }
        return headerLength >= ThermalChunkHeader && headerLength <= ThermalHeaderLimit ?
            kIOReturnSuccess : kIOReturnUnsupported;
    }
    if (headerLength == 0) {
        // A verified ThermalV2 command has a five-byte header even when GET_LEN is unreliable.
        // The caller requires the envelope marker and checks its size and every subsequent chunk.
        headerLength = ThermalChunkHeader;
        return kIOReturnSuccess;
    }
    return kIOReturnUnsupported;
}

kern_return_t thermalDoubleGet(TB4117USBDriver_IVars* state, uint8_t command, uint8_t* request,
                               uint16_t requestSize, uint8_t* output, uint32_t capacity, uint32_t* length,
                               ThermalTrace& trace) {
    *length = 0;
    auto status = selectThermalCommand(state, ThermalCommandGroup, command, &trace);
    if (status != kIOReturnSuccess) {
        return status;
    }
    trace = {TB4117SnapshotSendRequest, requestSize};
    status = xu(state, ClassInterfaceOut, SetCurrent, ThermalCommandGroup, request, requestSize);
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint32_t headerLength = 0;
    status = waitForThermalHeader(state, command, requestSize, headerLength);
    trace = {TB4117SnapshotWaitHeader, headerLength};
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint8_t chunk[ThermalChunkSize]{};
    trace = {TB4117SnapshotReadHeader, headerLength};
    status = xu(state, ClassInterfaceIn, GetCurrent, ThermalCommandGroup, chunk, static_cast<uint16_t>(headerLength));
    if (status != kIOReturnSuccess || chunk[0] != 1) {
        return status != kIOReturnSuccess ? status : kIOReturnBadMedia;
    }

    const auto total = uvc::readLE32(chunk + 1);
    trace.detail = total;
    if (total == 0 || total > capacity) {
        return kIOReturnNoSpace;
    }
    uint32_t expectedSequence = 0;
    for (uint32_t offset = 0; offset < total; ++expectedSequence) {
        trace = {TB4117SnapshotReadChunks, offset};
        const auto remaining = total - offset;
        uint16_t transferred = 0;
        const uint16_t selector = static_cast<uint16_t>(ThermalCommandGroup) << 8;
        status = transferControl(state, ClassInterfaceIn, GetCurrent, selector, ThermalUnitIndex,
                                 chunk, sizeof(chunk), transferred);
        if (status != kIOReturnSuccess) {
            return status;
        }
        if (transferred <= ThermalChunkHeader) {
            return kIOReturnUnderrun;
        }
        const uint32_t chunkBody = transferred - ThermalChunkHeader;
        const auto body = chunkBody > remaining ? remaining : chunkBody;
        const auto sequence = uvc::readLE32(chunk + 1);
        // Firmware revisions can number the first packet 0 or 1.
        if (offset == 0 && sequence == 1) {
            expectedSequence = 1;
        }
        if (chunk[0] != 2 || sequence != expectedSequence) {
            return kIOReturnBadMedia;
        }
        memcpy(output + offset, chunk + ThermalChunkHeader, body);
        offset += body;
    }
    *length = total;
    trace = {TB4117SnapshotComplete, total};
    return kIOReturnSuccess;
}
}

kern_return_t TB4117USBDriver::CaptureThermal(uint8_t* output, uint32_t* length, uint64_t* details) {
    *length = 0;
    ExclusiveAccess access(ivars->controlling);
    if (!access) {
        return kIOReturnBusy;
    }
    if (!ivars->streamCommitted) {
        return kIOReturnNotReady;
    }

    // Channel 1 is the thermal channel. A nonzero year is sufficient for this request.
    uint8_t request[13]{1};
    request[8] = 0xea;
    request[9] = 0x07;
    ThermalTrace trace;
    const auto detected = initializeThermal(ivars, &trace);
    const bool legacy = (ivars->thermalProbe[TB4117ChannelFlags] & TB4117ChannelLegacyWriteCandidate) != 0;
    const auto status = legacy ? legacyDoubleGet(ivars, SnapshotCommand, request, 1, output, TB4117ThermalCapacity, length, trace) :
        (detected == kIOReturnSuccess ?
         thermalDoubleGet(ivars, SnapshotCommand, request, sizeof(request), output, TB4117ThermalCapacity, length, trace) : detected);
    if (details != nullptr) {
        details[TB4117SnapshotStage] = trace.stage;
        details[TB4117SnapshotDetail] = trace.detail;
        if (!legacy && status != kIOReturnSuccess && trace.stage >= TB4117SnapshotSelectCommand) {
            uint8_t deviceError = 0;
            if (xu(ivars, ClassInterfaceIn, GetCurrent, 6, &deviceError, sizeof(deviceError)) == kIOReturnSuccess) {
                details[TB4117SnapshotDeviceError] = deviceError;
            }
        }
    }
    return status;
}

kern_return_t TB4117USBDriver::ReadHotspot(uint64_t* output) {
    uint64_t values[TB4117TemperatureResultCount]{};
    const auto status = ReadTemperatures(TB4117MeasureMaximum, values);
    if (status != kIOReturnSuccess) return status;
    output[0] = values[TB4117MaximumX];
    output[1] = values[TB4117MaximumY];
    output[2] = values[TB4117MaximumTenths];
    return kIOReturnSuccess;
}

namespace {
constexpr uint16_t RegionReplyCapacity = ThermalChunkSize - ThermalChunkHeader;

kern_return_t queryTemperatureRegions(TB4117USBDriver_IVars* state, const thermalxu::Region* regions, uint8_t count,
                                      bool allowLegacy, uint8_t (&result)[RegionReplyCapacity], uint32_t& length) {
    uint8_t request[thermalxu::RegionRequestSize];
    if (!thermalxu::regionRequest(regions, count, request)) return kIOReturnBadArgument;
    constexpr uint8_t command = 10;
    ThermalTrace trace;
    const auto status = initializeThermal(state, &trace);
    if (state->thermalProbe[TB4117ChannelFlags] & TB4117ChannelLegacyWriteCandidate) {
        return allowLegacy ? legacyDoubleGet(state, command, request, sizeof(request), result, sizeof(result), &length, trace) :
            kIOReturnUnsupported;
    }
    return status == kIOReturnSuccess ? thermalDoubleGet(state, command, request, sizeof(request), result, sizeof(result), &length, trace) :
        status;
}
}

kern_return_t TB4117USBDriver::ReadRegion(const uint64_t* bounds, uint64_t* output) {
    for (unsigned index = 0; index < 4; ++index) {
        if (bounds[index] > UINT32_MAX) return kIOReturnBadArgument;
    }
    const thermalxu::Region region{static_cast<uint32_t>(bounds[0]), static_cast<uint32_t>(bounds[1]),
                                   static_cast<uint32_t>(bounds[2]), static_cast<uint32_t>(bounds[3])};
    if (!region.isValid()) return kIOReturnBadArgument;
    ExclusiveAccess access(ivars->controlling);
    if (!access || !ivars->streamCommitted) return access ? kIOReturnNotReady : kIOReturnBusy;
    uint8_t result[RegionReplyCapacity]{};
    uint32_t length = 0;
    const auto status = queryTemperatureRegions(ivars, &region, 1, true, result, length);
    if (status != kIOReturnSuccess) return status;
    thermalxu::RegionReading reading{};
    if (!thermalxu::regionReading(region, 0, result, length, reading)) return kIOReturnBadMedia;
    output[0] = reading.x;
    output[1] = reading.y;
    output[2] = reading.tenths;
    return kIOReturnSuccess;
}

kern_return_t TB4117USBDriver::ReadTemperatures(uint64_t mask, uint64_t* output) {
    constexpr uint64_t Supported = TB4117MeasureMaximum | TB4117MeasureCenter;
    if (mask == 0 || (mask & ~Supported) != 0) return kIOReturnBadArgument;
    memset(output, 0, TB4117TemperatureResultCount * sizeof(uint64_t));
    ExclusiveAccess access(ivars->controlling);
    if (!access) {
        return kIOReturnBusy;
    }
    if (!ivars->streamCommitted) {
        return kIOReturnNotReady;
    }

    // One query carries both requested regions without changing device configuration.
    thermalxu::Region regions[2]{};
    uint8_t count = 0;
    const bool wantMaximum = (mask & TB4117MeasureMaximum) != 0;
    if (wantMaximum) regions[count++] = {0, 0, TB4117HotspotWidth, TB4117HotspotHeight};
    if (mask & TB4117MeasureCenter) regions[count++] = {TB4117HotspotWidth / 2, TB4117HotspotHeight / 2, 1, 1};

    uint8_t result[RegionReplyCapacity]{};
    uint32_t length = 0;
    const auto status = queryTemperatureRegions(ivars, regions, count, false, result, length);
    if (status != kIOReturnSuccess) {
        return status;
    }
    for (uint8_t index = 0; index < count; ++index) {
        thermalxu::RegionReading reading{};
        if (!thermalxu::regionReading(regions[index], index, result, length, reading)) continue;
        if (index == 0 && wantMaximum) {
            output[TB4117MaximumX] = reading.x;
            output[TB4117MaximumY] = reading.y;
            output[TB4117MaximumTenths] = reading.tenths;
            output[TB4117TemperatureMask] |= TB4117MeasureMaximum;
        } else {
            output[TB4117CenterTenths] = reading.tenths;
            output[TB4117TemperatureMask] |= TB4117MeasureCenter;
        }
    }
    return output[TB4117TemperatureMask] != 0 ? kIOReturnSuccess : kIOReturnBadMedia;
}

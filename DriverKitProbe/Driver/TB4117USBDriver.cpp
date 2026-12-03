#include "TB4117USBDriver.h"
#include "TB4117USBClient.h"
#include "UVCMode.h"
#include "../Shared/ProbeProtocol.h"

#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IOLib.h>
#include <USBDriverKit/IOUSBHostDevice.h>
#include <USBDriverKit/IOUSBHostInterface.h>
#include <USBDriverKit/IOUSBHostPipe.h>
#include <USBDriverKit/USBDriverKit.h>
#include <string.h>
#include <os/log.h>

struct TB4117USBDriver_IVars {
    IOUSBHostInterface* interface;
    IOUSBHostDevice* device;
    IOUSBHostPipe* pipe;
    IOBufferMemoryDescriptor* buffer;
    IOAddressSegment range;
    uint64_t info[TB4117InfoCount];
    bool deviceOpened;
    bool opened;
    bool preparing;
    bool streamReady;
    bool stopping;
    bool reading;
    bool controlling;
    bool thermalReady;
};

namespace {
constexpr uint8_t ClassInterfaceIn = 0xa1;
constexpr uint8_t ClassInterfaceOut = 0x21;
constexpr uint8_t SetCurrent = 0x01;
constexpr uint8_t GetCurrent = 0x81;
constexpr uint8_t GetLength = 0x85;
constexpr uint16_t Probe = 0x0100;
constexpr uint16_t Commit = 0x0200;
constexpr uint16_t LegacyProbeSize = 26;
constexpr uint16_t MaximumProbeSize = 48;
constexpr uint32_t ControlTimeoutMS = 750;
constexpr uint32_t ReadTimeoutMS = 250;

kern_return_t control(IOUSBHostInterface* interface, uint8_t direction, uint8_t request,
                      uint16_t selector, uint8_t* bytes, uint16_t length,
                      uint16_t index = uvc::VideoStreamingInterface) {
    const bool input = direction == ClassInterfaceIn;
    IOBufferMemoryDescriptor* buffer = nullptr;
    auto status = interface->CreateIOBuffer(input ? kIOMemoryDirectionIn : kIOMemoryDirectionOut,
                                            length, &buffer);
    if (status != kIOReturnSuccess || buffer == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    IOAddressSegment range{};
    status = buffer->GetAddressRange(&range);
    if (status == kIOReturnSuccess) {
        status = range.address && range.length >= length ? buffer->SetLength(length) : kIOReturnNoSpace;
    }
    if (status == kIOReturnSuccess) {
        auto* mapped = reinterpret_cast<uint8_t*>(range.address);
        if (!input) {
            memcpy(mapped, bytes, length);
        }
        uint16_t transferred = 0;
        status = interface->DeviceRequest(direction, request, selector, index,
                                          length, buffer, &transferred, ControlTimeoutMS);
        if (status == kIOReturnSuccess && transferred != length) {
            status = kIOReturnUnderrun;
        }
        if (status == kIOReturnSuccess && input) {
            memcpy(bytes, mapped, length);
        }
    }
    buffer->release();
    return status;
}

kern_return_t negotiate(IOUSBHostInterface* interface, const uvc::Mode& mode,
                        uint16_t length, uint64_t* info) {
    uint8_t bytes[MaximumProbeSize]{};
    bytes[0] = 1; // bmHint: use the requested frame interval
    bytes[2] = mode.format;
    bytes[3] = mode.frame;
    uvc::writeLE32(bytes + 4, mode.interval);

    info[TB4117InfoStage] = TB4117StageProbeSet;
    info[TB4117InfoFormat] = mode.format;
    info[TB4117InfoFrame] = mode.frame;
    info[TB4117InfoInterval] = mode.interval;
    auto status = control(interface, ClassInterfaceOut, SetCurrent, Probe, bytes, length);
    if (status == kIOReturnSuccess) {
        info[TB4117InfoStage] = TB4117StageProbeGet;
        status = control(interface, ClassInterfaceIn, GetCurrent, Probe, bytes, length);
    }
    if (status == kIOReturnSuccess) {
        info[TB4117InfoStage] = TB4117StageCommit;
        info[TB4117InfoFormat] = bytes[2];
        info[TB4117InfoFrame] = bytes[3];
        info[TB4117InfoInterval] = uvc::readLE32(bytes + 4);
        info[TB4117InfoMaxPayload] = uvc::readLE32(bytes + 22);
        status = control(interface, ClassInterfaceOut, SetCurrent, Commit, bytes, length);
    }
    return status;
}

kern_return_t prepareStream(TB4117USBDriver_IVars* state) {
    auto* interface = state->interface;
    auto* info = state->info;
    uvc::Descriptors descriptors{};
    if (const auto* config = interface->CopyConfigurationDescriptor()) {
        const auto* bytes = reinterpret_cast<const uint8_t*>(config);
        descriptors = uvc::parseConfiguration(bytes, uvc::readLE16(bytes + 2));
        info[TB4117InfoConfiguration] = bytes[5];
        IOUSBHostFreeDescriptor(config);
    }

    info[TB4117InfoStage] = TB4117StageFindEndpoint;
    if (!descriptors.hasVideoStreamingInterface) {
        return kIOReturnUnsupported;
    }
    const auto endpoint = descriptors.endpoint ? descriptors.endpoint : uvc::KnownBulkEndpoint;
    info[TB4117InfoEndpoint] = endpoint;
    auto status = interface->CopyPipe(endpoint, &state->pipe);
    if (status != kIOReturnSuccess || state->pipe == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNotFound;
    }

    uint8_t lengthBytes[2]{};
    const auto lengthStatus = control(interface, ClassInterfaceIn, GetLength, Probe, lengthBytes, 2);
    auto length = uvc::readLE16(lengthBytes);
    if (lengthStatus != kIOReturnSuccess || (length != 26 && length != 34 && length != 48)) {
        length = LegacyProbeSize;
    }
    // The first two candidates come from this unit's descriptors. 2/2 is the
    // sequence reported to work on another TB-4117 with the same VID/PID.
    const uvc::Mode candidates[] = {descriptors.yuy2, descriptors.mjpeg, {2, 2, uvc::Interval30FPS}};
    for (const auto& mode : candidates) {
        if (mode.format == 0 || mode.frame == 0) {
            continue;
        }
        status = negotiate(interface, mode, length, info);
        if (status != kIOReturnSuccess && length != LegacyProbeSize) {
            status = negotiate(interface, mode, LegacyProbeSize, info);
        }
        if (status == kIOReturnSuccess) {
            break;
        }
    }
    if (status != kIOReturnSuccess) {
        return status;
    }

    info[TB4117InfoStage] = TB4117StageAllocate;
    status = interface->CreateIOBuffer(kIOMemoryDirectionIn, TB4117PayloadCapacity, &state->buffer);
    if (status != kIOReturnSuccess || state->buffer == nullptr) {
        return status != kIOReturnSuccess ? status : kIOReturnNoMemory;
    }
    status = state->buffer->GetAddressRange(&state->range);
    if (status == kIOReturnSuccess) {
        status = state->range.address && state->range.length >= TB4117PayloadCapacity ?
            state->buffer->SetLength(TB4117PayloadCapacity) : kIOReturnNoSpace;
    }
    if (status == kIOReturnSuccess) {
        info[TB4117InfoStage] = TB4117StageStreaming;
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
    info[TB4117InfoStage] = TB4117StageOpenDevice;
    auto status = device->Open(client, 0, 0);
    if (status != kIOReturnSuccess) {
        return status;
    }
    __atomic_store_n(&state->deviceOpened, true, __ATOMIC_RELEASE);
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        closeUSBDevice(state, client);
        return kIOReturnNoDevice;
    }

    info[TB4117InfoStage] = TB4117StageReadConfigurations;
    const auto* descriptor = device->CopyDeviceDescriptor();
    const unsigned count = descriptor ? descriptor->bNumConfigurations : 0;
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
        if (modes.hasVideoStreamingInterface) {
            selected = configuration->bConfigurationValue;
        }
        IOUSBHostFreeDescriptor(configuration);
        if (selected != 0) {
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

    info[TB4117InfoStage] = TB4117StageSetConfiguration;
    // This device-level driver manages its own interfaces.
    status = device->SetConfiguration(selected, false);
    if (status != kIOReturnSuccess) {
        closeUSBDevice(state, client);
        return status;
    }
    info[TB4117InfoConfiguration] = selected;
    return kIOReturnSuccess;
}

kern_return_t findVideoInterface(IOUSBHostDevice* device, IOUSBHostInterface** found) {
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
        const bool video = descriptor && descriptor->bInterfaceNumber == uvc::VideoStreamingInterface &&
                           descriptor->bInterfaceClass == 14 && descriptor->bInterfaceSubClass == 2;
        if (configuration != nullptr) {
            IOUSBHostFreeDescriptor(configuration);
        }
        if (video) {
            *found = candidate;
            status = kIOReturnSuccess;
            break;
        }
        candidate->release();
    }
    device->DestroyInterfaceIterator(iterator);
    return status;
}

void closeVideoInterface(TB4117USBDriver_IVars* state, IOService* client) {
    if (__atomic_exchange_n(&state->opened, false, __ATOMIC_ACQ_REL)) {
        state->interface->Close(client, 0);
    }
}

kern_return_t openVideoStream(TB4117USBDriver_IVars* state, IOService* client) {
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    if (!__atomic_load_n(&state->deviceOpened, __ATOMIC_ACQUIRE)) {
        const auto status = configureUSBDevice(state, client);
        if (status != kIOReturnSuccess) {
            return status;
        }
    }
    if (state->interface == nullptr) {
        state->info[TB4117InfoStage] = TB4117StageFindInterface;
        const auto status = findVideoInterface(state->device, &state->interface);
        if (status != kIOReturnSuccess) {
            return status;
        }
    }

    state->info[TB4117InfoStage] = TB4117StageOpen;
    auto status = state->interface->Open(client, 0, nullptr);
    if (status != kIOReturnSuccess) {
        return status;
    }
    __atomic_store_n(&state->opened, true, __ATOMIC_RELEASE);
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        closeVideoInterface(state, client);
        return kIOReturnNoDevice;
    }
    status = prepareStream(state);
    if (status != kIOReturnSuccess) {
        closeVideoInterface(state, client);
        OSSafeReleaseNULL(state->buffer);
        OSSafeReleaseNULL(state->pipe);
    }
    return status;
}

constexpr uint16_t ThermalUnitIndex = 0x0a00;
constexpr uint8_t ImageCommandGroup = 2;
constexpr uint8_t ThermalCommandGroup = 3;
constexpr uint16_t ThermalChunkSize = 512;
constexpr uint8_t ThermalChunkHeader = 5;

struct CameraField {
    uint8_t group;
    uint8_t command;
    uint8_t offset;
    uint8_t wireSize;
    uint8_t limit;
};

constexpr CameraField CameraFields[TB4117SettingCount] = {
    {ImageCommandGroup, 1, 1, 2, 100}, // Brightness
    {ImageCommandGroup, 2, 1, 2, 100}, // Contrast
    {ImageCommandGroup, 5, 5, 24, 22}, // Image enhancement / palette
    {ImageCommandGroup, 6, 1, 29, 3},  // Video adjustment / flip
    {ThermalCommandGroup, 1, 2, 0, 1}, // Maximum overlay
    {ThermalCommandGroup, 1, 3, 0, 1}, // Minimum overlay
    {ThermalCommandGroup, 1, 4, 0, 1}, // Average overlay
};

kern_return_t xu(TB4117USBDriver_IVars* state, uint8_t direction, uint8_t request,
                 uint8_t selector, uint8_t* bytes, uint16_t length) {
    if (__atomic_load_n(&state->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    return control(state->interface, direction, request, static_cast<uint16_t>(selector) << 8,
                   bytes, length, ThermalUnitIndex);
}

kern_return_t xuLength(TB4117USBDriver_IVars* state, uint8_t selector, uint32_t& length) {
    uint8_t bytes[4]{};
    const auto status = xu(state, ClassInterfaceIn, GetLength, selector, bytes, sizeof(bytes));
    if (status == kIOReturnSuccess) {
        length = uvc::readLE32(bytes);
    }
    return status;
}

kern_return_t initializeThermal(TB4117USBDriver_IVars* state) {
    if (state->thermalReady) {
        return kIOReturnSuccess;
    }
    uint32_t length = 0;
    const auto query = xuLength(state, 4, length);
    if (query != kIOReturnSuccess || length != 4) {
        return query != kIOReturnSuccess ? query : kIOReturnUnsupported;
    }
    uint8_t version[4]{};
    const auto status = xu(state, ClassInterfaceIn, GetCurrent, 4, version, sizeof(version));
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (memcmp(version, "2.0", sizeof(version)) != 0) {
        return kIOReturnUnsupported;
    }
    state->thermalReady = true;
    return kIOReturnSuccess;
}

kern_return_t selectThermalCommand(TB4117USBDriver_IVars* state, uint8_t group, uint8_t command) {
    const auto status = initializeThermal(state);
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint8_t selection[] = {group, command};
    return xu(state, ClassInterfaceOut, SetCurrent, 5, selection, sizeof(selection));
}

kern_return_t readCameraField(TB4117USBDriver_IVars* state, CameraField field,
                              uint8_t* bytes, uint16_t& wireSize) {
    auto status = selectThermalCommand(state, field.group, field.command);
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint32_t length = 0;
    status = xuLength(state, field.group, length);
    if (status != kIOReturnSuccess) {
        return status;
    }
    // ThermalV2 reports either the full 47-byte basic-thermometry block or
    // the 32-byte layout observed on TB-4117-3/S.
    const bool knownLayout = field.wireSize != 0 ? length == field.wireSize :
        (length == 32 || length == 47);
    if (!knownLayout) {
        return kIOReturnUnsupported;
    }
    wireSize = static_cast<uint16_t>(length);
    return xu(state, ClassInterfaceIn, GetCurrent, field.group, bytes, wireSize);
}

kern_return_t calibrate(TB4117USBDriver_IVars* state, bool background) {
    // ThermalV2 places background and manual correction in image commands 3 and 4.
    auto status = selectThermalCommand(state, ImageCommandGroup, background ? 3 : 4);
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint32_t length = 0;
    status = xuLength(state, ImageCommandGroup, length);
    if (status != kIOReturnSuccess || length != 1) {
        return status != kIOReturnSuccess ? status : kIOReturnUnsupported;
    }
    uint8_t channel = 1;
    status = xu(state, ClassInterfaceOut, SetCurrent, ImageCommandGroup, &channel, sizeof(channel));
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint8_t cameraError = 0;
    status = xu(state, ClassInterfaceIn, GetCurrent, 6, &cameraError, sizeof(cameraError));
    return status == kIOReturnSuccess && cameraError != 0 ? kIOReturnIOError : status;
}

class ControlAccess {
public:
    explicit ControlAccess(TB4117USBDriver_IVars* state) : state(state),
        acquired(!__atomic_exchange_n(&state->controlling, true, __ATOMIC_ACQUIRE)) {}
    ~ControlAccess() {
        if (acquired) {
            __atomic_store_n(&state->controlling, false, __ATOMIC_RELEASE);
        }
    }
    explicit operator bool() const { return acquired; }

private:
    TB4117USBDriver_IVars* state;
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
    device->retain();
    ivars->device = device;

    const auto status = configureUSBDevice(ivars, this);
    ivars->info[TB4117InfoStatus] = static_cast<uint32_t>(status);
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

void TB4117USBDriver::CopyStreamInfo(uint64_t* output) {
    if (__atomic_exchange_n(&ivars->preparing, true, __ATOMIC_ACQUIRE)) {
        memset(output, 0, sizeof(ivars->info));
        output[TB4117InfoStatus] = static_cast<uint32_t>(kIOReturnBusy);
        return;
    }

    if (!__atomic_load_n(&ivars->streamReady, __ATOMIC_ACQUIRE)) {
        const auto status = openVideoStream(ivars, this);
        ivars->info[TB4117InfoStatus] = static_cast<uint32_t>(status);
        __atomic_store_n(&ivars->streamReady, status == kIOReturnSuccess, __ATOMIC_RELEASE);
        os_log(OS_LOG_DEFAULT, "TB4117: USB stage %u, error 0x%08x",
               static_cast<unsigned>(ivars->info[TB4117InfoStage]), static_cast<unsigned>(status));
    }
    memcpy(output, ivars->info, sizeof(ivars->info));
    __atomic_store_n(&ivars->preparing, false, __ATOMIC_RELEASE);
}

kern_return_t TB4117USBDriver::ReadPayload(void* output, uint32_t* length) {
    *length = 0;
    if (__atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE)) {
        return kIOReturnNoDevice;
    }
    if (!__atomic_load_n(&ivars->streamReady, __ATOMIC_ACQUIRE)) {
        return kIOReturnNotReady;
    }
    if (__atomic_exchange_n(&ivars->reading, true, __ATOMIC_ACQUIRE)) {
        return kIOReturnBusy;
    }

    uint32_t transferred = 0;
    auto status = ivars->pipe->IO(ivars->buffer, TB4117PayloadCapacity, &transferred, ReadTimeoutMS);
    if (transferred > TB4117PayloadCapacity) {
        status = kIOReturnOverrun;
    } else if (transferred != 0 && (status == kIOReturnSuccess || status == kIOReturnUnderrun)) {
        memcpy(output, reinterpret_cast<const void*>(ivars->range.address), transferred);
        *length = transferred;
        status = kIOReturnSuccess;
    }
    __atomic_store_n(&ivars->reading, false, __ATOMIC_RELEASE);
    return status;
}

kern_return_t TB4117USBDriver::CameraSetting(uint64_t setting, uint64_t request, uint64_t* value) {
    if (setting > TB4117CalibrateBackground) {
        return kIOReturnBadArgument;
    }
    if (!__atomic_load_n(&ivars->streamReady, __ATOMIC_ACQUIRE)) {
        return kIOReturnNotReady;
    }
    ControlAccess access(ivars);
    if (!access) {
        return kIOReturnBusy;
    }
    if (setting >= TB4117SettingCount) {
        if (request != 1) {
            return kIOReturnBadArgument;
        }
        return calibrate(ivars, setting == TB4117CalibrateBackground);
    }

    const auto field = CameraFields[setting];
    const bool readOnly = request == UINT64_MAX;
    if (!readOnly && (request > field.limit || (setting == TB4117Palette && request == 0))) {
        return kIOReturnBadArgument;
    }
    uint8_t bytes[47]{};
    uint16_t wireSize = 0;
    auto status = readCameraField(ivars, field, bytes, wireSize);
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (!readOnly && bytes[field.offset] != request) {
        // The first byte of a GET is not the channel byte expected by SET.
        bytes[0] = 1;
        bytes[field.offset] = static_cast<uint8_t>(request);
        status = xu(ivars, ClassInterfaceOut, SetCurrent, field.group, bytes, wireSize);
        if (status == kIOReturnSuccess) {
            status = readCameraField(ivars, field, bytes, wireSize);
        }
    }
    if (status == kIOReturnSuccess) {
        *value = bytes[field.offset];
    }
    return status;
}

kern_return_t TB4117USBDriver::CaptureThermal(uint8_t* output, uint32_t* length) {
    *length = 0;
    if (!__atomic_load_n(&ivars->streamReady, __ATOMIC_ACQUIRE)) {
        return kIOReturnNotReady;
    }
    ControlAccess access(ivars);
    if (!access) {
        return kIOReturnBusy;
    }

    auto status = selectThermalCommand(ivars, ThermalCommandGroup, 9);
    if (status != kIOReturnSuccess) {
        return status;
    }
    // Channel 1 is the thermal channel. A nonzero year is sufficient for this request.
    uint8_t request[13]{1, 0xea, 0x07};
    status = xu(ivars, ClassInterfaceOut, SetCurrent, ThermalCommandGroup, request, sizeof(request));
    if (status != kIOReturnSuccess) {
        return status;
    }
    uint32_t headerLength = 0;
    status = xuLength(ivars, ThermalCommandGroup, headerLength);
    if (status != kIOReturnSuccess || headerLength != ThermalChunkHeader) {
        return status != kIOReturnSuccess ? status : kIOReturnUnsupported;
    }
    uint8_t chunk[ThermalChunkSize]{};
    status = xu(ivars, ClassInterfaceIn, GetCurrent, ThermalCommandGroup, chunk, ThermalChunkHeader);
    if (status != kIOReturnSuccess || chunk[0] != 1) {
        return status != kIOReturnSuccess ? status : kIOReturnBadMedia;
    }

    const auto total = uvc::readLE32(chunk + 1);
    if (total < 27 || total > TB4117ThermalCapacity) {
        return kIOReturnNoSpace;
    }
    uint32_t expectedSequence = 0;
    for (uint32_t offset = 0; offset < total; ++expectedSequence) {
        const auto remaining = total - offset;
        const uint16_t maxBody = ThermalChunkSize - ThermalChunkHeader;
        const uint16_t body = remaining > maxBody ? maxBody : static_cast<uint16_t>(remaining);
        status = xu(ivars, ClassInterfaceIn, GetCurrent, ThermalCommandGroup, chunk, body + ThermalChunkHeader);
        if (status != kIOReturnSuccess) {
            return status;
        }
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
    return kIOReturnSuccess;
}

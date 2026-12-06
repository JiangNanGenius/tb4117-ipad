#ifndef TB4117_UVC_MODE_H
#define TB4117_UVC_MODE_H

#include <stddef.h>
#include <stdint.h>

namespace uvc {
constexpr uint8_t VideoControlInterface = 0;
constexpr uint8_t ThermalExtensionUnit = 10;
constexpr uint8_t VideoStreamingInterface = 1;
constexpr uint32_t Interval25FPS = 400000;
constexpr uint32_t Interval30FPS = 333333; // 100 ns units
constexpr uint8_t KnownBulkEndpoint = 0x81;
constexpr uint16_t LegacyControlSize = 26;
constexpr uint16_t MaximumControlSize = 48;
constexpr unsigned MaximumExtensionUnits = 8;

struct Mode {
    uint8_t format;
    uint8_t frame;
    uint32_t interval;
};

struct ExtensionUnit {
    uint64_t guidFirst;
    uint64_t guidLast;
    uint64_t selectors;
    uint8_t id;
    uint8_t declaredControls;
    uint8_t controlBytes;
};

struct Descriptors {
    Mode yuy2;
    Mode mjpeg;
    Mode smallMJPEG;
    uint16_t version;
    uint8_t endpoint;
    uint8_t endpointAlternate;
    uint8_t processingUnit;
    uint8_t processingControls;
    uint8_t thermalSelectors;
    uint8_t extensionUnitCount;
    ExtensionUnit extensionUnits[MaximumExtensionUnits];
    bool hasThermalExtensionUnit;
    bool hasVideoStreamingInterface;
};

inline uint16_t readLE16(const uint8_t* bytes) {
    return static_cast<uint16_t>(bytes[0] | (bytes[1] << 8));
}

inline uint32_t readLE32(const uint8_t* bytes) {
    return readLE16(bytes) | (static_cast<uint32_t>(readLE16(bytes + 2)) << 16);
}

inline uint64_t readLE64(const uint8_t* bytes) {
    return readLE32(bytes) | (static_cast<uint64_t>(readLE32(bytes + 4)) << 32);
}

inline void writeLE32(uint8_t* bytes, uint32_t value) {
    for (unsigned index = 0; index < 4; ++index) {
        bytes[index] = static_cast<uint8_t>(value >> (8 * index));
    }
}

inline uint16_t controlSizeForVersion(uint16_t version) {
    if (version >= 0x0150) {
        return MaximumControlSize;
    }
    return version >= 0x0110 ? 34 : LegacyControlSize;
}

inline bool isControlSize(uint16_t length) {
    return length == LegacyControlSize || length == 34 || length == MaximumControlSize;
}

inline bool supportsInterval(const uint8_t* descriptor, size_t length, uint32_t interval) {
    const uint8_t count = descriptor[25];
    if (count == 0) {
        if (length < 38) {
            return false;
        }
        const auto minimum = readLE32(descriptor + 26);
        const auto maximum = readLE32(descriptor + 30);
        const auto step = readLE32(descriptor + 34);
        return minimum <= interval && interval <= maximum &&
               (step == 0 || (interval - minimum) % step == 0);
    }
    if (count > (length - 26) / 4) {
        return false;
    }
    for (unsigned index = 0; index < count; ++index) {
        if (readLE32(descriptor + 26 + 4 * index) == interval) {
            return true;
        }
    }
    return false;
}

inline Descriptors parseConfiguration(const uint8_t* bytes, size_t length) {
    Descriptors result{};
    bool control = false;
    bool streaming = false;
    uint8_t alternate = 0;
    uint8_t formatIndex = 0;
    uint8_t frameSubtype = 0;

    for (size_t offset = 0; length - offset >= 2;) {
        const auto* descriptor = bytes + offset;
        const size_t size = descriptor[0];
        if (size < 2 || size > length - offset) {
            break;
        }
        offset += size;

        if (descriptor[1] == 4) { // Standard interface descriptor
            control = size >= 9 && descriptor[2] == VideoControlInterface &&
                      descriptor[5] == 14 && descriptor[6] == 1;
            streaming = size >= 9 && descriptor[2] == VideoStreamingInterface &&
                        descriptor[5] == 14 && descriptor[6] == 2;
            if (streaming) {
                alternate = descriptor[3];
                result.hasVideoStreamingInterface = true;
            }
            formatIndex = 0;
            frameSubtype = 0;
            continue;
        }
        if (control && descriptor[1] == 0x24) {
            if (size >= 5 && descriptor[2] == 1) {
                result.version = readLE16(descriptor + 3);
            }
            if (size >= 9 && descriptor[2] == 5 && descriptor[7] > 0 && descriptor[7] <= size - 8) {
                result.processingUnit = descriptor[3];
                result.processingControls = descriptor[8];
            }
            if (size >= 24 && descriptor[2] == 6) {
                const size_t controlSizeOffset = 22 + descriptor[21];
                if (controlSizeOffset < size && descriptor[controlSizeOffset] > 0 &&
                    descriptor[controlSizeOffset] < size - controlSizeOffset - 1) {
                    const uint8_t maskSize = descriptor[controlSizeOffset];
                    const auto* mask = descriptor + controlSizeOffset + 1;
                    if (result.extensionUnitCount < MaximumExtensionUnits) {
                        auto& unit = result.extensionUnits[result.extensionUnitCount++];
                        unit = {readLE64(descriptor + 4), readLE64(descriptor + 12), 0,
                                descriptor[3], descriptor[20], maskSize};
                        for (unsigned byte = 0; byte < maskSize && byte < sizeof(unit.selectors); ++byte) {
                            unit.selectors |= static_cast<uint64_t>(mask[byte]) << (8 * byte);
                        }
                    }
                    if (descriptor[3] == ThermalExtensionUnit) {
                        result.hasThermalExtensionUnit = true;
                        result.thermalSelectors = mask[0];
                    }
                }
            }
        }
        if (!streaming) {
            continue;
        }
        if (descriptor[1] == 5 && size >= 7 && (descriptor[2] & 0x80) &&
            (descriptor[3] & 3) == 2) { // Standard bulk IN endpoint
            if (result.endpoint == 0 || alternate < result.endpointAlternate ||
                (alternate == result.endpointAlternate && descriptor[2] == KnownBulkEndpoint)) {
                result.endpoint = descriptor[2];
                result.endpointAlternate = alternate;
            }
        }
        if (alternate != 0 || descriptor[1] != 0x24 || size < 4) { // Class-specific interface descriptor
            continue;
        }

        const auto subtype = descriptor[2];
        if (subtype == 4 || subtype == 6) { // Uncompressed or MJPEG format
            formatIndex = descriptor[3];
            const bool yuy2 = subtype == 4 && size >= 27 && descriptor[5] == 'Y' &&
                              descriptor[6] == 'U' && descriptor[7] == 'Y' && descriptor[8] == '2';
            frameSubtype = yuy2 ? 5 : (subtype == 6 ? 7 : 0);
            continue;
        }
        if (frameSubtype == 0 || subtype != frameSubtype || size < 26) {
            continue;
        }

        const auto width = readLE16(descriptor + 5);
        const auto height = readLE16(descriptor + 7);
        if (width == 240 && height == 320 && supportsInterval(descriptor, size, Interval30FPS)) {
            auto& mode = frameSubtype == 5 ? result.yuy2 : result.mjpeg;
            if (mode.frame == 0) {
                mode = {formatIndex, descriptor[3], Interval30FPS};
            }
        } else if (frameSubtype == 7 && width == 120 && height == 160 &&
                   result.smallMJPEG.frame == 0 && supportsInterval(descriptor, size, Interval25FPS)) {
            result.smallMJPEG = {formatIndex, descriptor[3], Interval25FPS};
        }
    }
    return result;
}
} // namespace uvc

#endif

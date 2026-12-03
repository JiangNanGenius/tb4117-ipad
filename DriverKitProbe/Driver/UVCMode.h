#ifndef TB4117_UVC_MODE_H
#define TB4117_UVC_MODE_H

#include <stddef.h>
#include <stdint.h>

namespace uvc {
constexpr uint8_t VideoStreamingInterface = 1;
constexpr uint32_t Interval30FPS = 333333; // 100 ns units
constexpr uint8_t KnownBulkEndpoint = 0x81;

struct Mode {
    uint8_t format;
    uint8_t frame;
    uint32_t interval;
};

struct Descriptors {
    Mode yuy2;
    Mode mjpeg;
    uint8_t endpoint;
    bool hasVideoStreamingInterface;
};

inline uint16_t readLE16(const uint8_t* bytes) {
    return static_cast<uint16_t>(bytes[0] | (bytes[1] << 8));
}

inline uint32_t readLE32(const uint8_t* bytes) {
    return readLE16(bytes) | (static_cast<uint32_t>(readLE16(bytes + 2)) << 16);
}

inline void writeLE32(uint8_t* bytes, uint32_t value) {
    for (unsigned index = 0; index < 4; ++index) {
        bytes[index] = static_cast<uint8_t>(value >> (8 * index));
    }
}

inline bool supports30FPS(const uint8_t* descriptor, size_t length) {
    const uint8_t count = descriptor[25];
    if (count == 0) {
        if (length < 38) {
            return false;
        }
        const auto minimum = readLE32(descriptor + 26);
        const auto maximum = readLE32(descriptor + 30);
        const auto step = readLE32(descriptor + 34);
        return minimum <= Interval30FPS && Interval30FPS <= maximum &&
               (step == 0 || (Interval30FPS - minimum) % step == 0);
    }
    if (count > (length - 26) / 4) {
        return false;
    }
    for (unsigned index = 0; index < count; ++index) {
        if (readLE32(descriptor + 26 + 4 * index) == Interval30FPS) {
            return true;
        }
    }
    return false;
}

inline Descriptors parseConfiguration(const uint8_t* bytes, size_t length) {
    Descriptors result{};
    bool streaming = false;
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
            streaming = size >= 9 && descriptor[2] == VideoStreamingInterface &&
                        descriptor[3] == 0 && descriptor[5] == 14 && descriptor[6] == 2;
            if (streaming) {
                result.hasVideoStreamingInterface = true;
            }
            formatIndex = 0;
            frameSubtype = 0;
            continue;
        }
        if (!streaming) {
            continue;
        }
        if (descriptor[1] == 5 && size >= 7 && (descriptor[2] & 0x80) &&
            (descriptor[3] & 3) == 2) { // Standard bulk IN endpoint
            if (result.endpoint == 0 || descriptor[2] == KnownBulkEndpoint) {
                result.endpoint = descriptor[2];
            }
        }
        if (descriptor[1] != 0x24 || size < 4) { // Class-specific interface descriptor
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
        if (frameSubtype == 0 || subtype != frameSubtype || size < 26 ||
            readLE16(descriptor + 5) != 240 || readLE16(descriptor + 7) != 320 ||
            !supports30FPS(descriptor, size)) {
            continue;
        }

        auto& mode = frameSubtype == 5 ? result.yuy2 : result.mjpeg;
        if (mode.frame == 0) {
            mode = {formatIndex, descriptor[3], Interval30FPS};
        }
    }
    return result;
}
} // namespace uvc

#endif

#ifndef TB4117_THERMAL_XU_H
#define TB4117_THERMAL_XU_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "../Shared/ProbeProtocol.h"

namespace thermalxu {
enum class Version { incomplete, modern, unrecognized };

inline uint8_t sentinel(size_t index) { return static_cast<uint8_t>(0xa5 ^ (index * 29)); }

inline void markReceive(uint8_t* bytes, size_t count) {
    for (size_t i = 0; i < count; ++i) bytes[i] = sentinel(i);
}

inline bool received(const uint8_t* bytes, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        if (bytes[i] != sentinel(i)) return true;
    }
    return false;
}

inline Version version(const uint8_t* bytes, size_t count, bool transferred) {
    if (!transferred || (count != 3 && count != 4)) return Version::incomplete;
    if (memcmp(bytes, "2.0", 3) == 0 && (count == 3 || bytes[3] == 0)) return Version::modern;
    return Version::unrecognized;
}

inline bool knownPalette(uint32_t value) { return value == 1 || value == 2 || (value >= 10 && value <= 22); }

inline bool legacyWriteCandidate(const uint8_t* bytes, size_t count, bool transferred, bool videoReplyVerified) {
    return videoReplyVerified && count == 4 && version(bytes, count, transferred) == Version::unrecognized &&
        (memcmp(bytes, "\0\0\0\0", 4) == 0 || memcmp(bytes, "1.0", 4) == 0);
}

struct LegacySetting {
    uint8_t command;
    uint8_t operation;
    uint8_t size;
    uint8_t valueOffset;
    uint8_t minimum;
    uint8_t maximum;
};

constexpr LegacySetting legacySetting(uint64_t setting) {
    switch (setting) {
        case TB4117Brightness: return {1, 0x88, 5, 4, 0, 100};
        case TB4117Contrast: return {2, 0x88, 5, 4, 0, 100};
        case TB4117Palette: return {5, 0x88, 27, 8, 1, 22};
        case TB4117CalibrateBackground: return {3, 0x01, 4, 3, 1, 1};
        case TB4117CalibrateManually: return {4, 0x01, 4, 3, 1, 1};
        default: return {};
    }
}

// UHikCamera's Uvc10 path sends the command and its payload in a single SET_CUR.
// Controls that update a shared settings block require a verified read before writing.
template <typename SetCurrent>
int32_t sendLegacySetting(bool& initialized, uint64_t setting, uint64_t value, int32_t invalid, SetCurrent set) {
    const auto layout = legacySetting(setting);
    if (layout.size == 0 || value < layout.minimum || value > layout.maximum ||
        (setting == TB4117Palette && !knownPalette(static_cast<uint32_t>(value)))) return invalid;
    if (!initialized) {
        uint8_t setup[] = {0, 5};
        const auto status = set(0x0300, setup, sizeof(setup));
        if (status != 0) return status;
        initialized = true;
    }
    uint8_t bytes[27] = {3, layout.operation, layout.command, 1};
    bytes[layout.valueOffset] = static_cast<uint8_t>(value);
    return set(0x0200, bytes, layout.size);
}

}

#endif

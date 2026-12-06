#ifndef TB4117_THERMAL_XU_H
#define TB4117_THERMAL_XU_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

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

}

#endif

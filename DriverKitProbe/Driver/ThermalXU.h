#ifndef TB4117_THERMAL_XU_H
#define TB4117_THERMAL_XU_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace thermalxu {
constexpr uint8_t LegacyPrefixSize = 3;
constexpr uint16_t PacketLimit = 512;
constexpr uint8_t LegacyInit[] = {0, 5};

enum class Version { incomplete, modern, legacyCandidate };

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
    if (!transferred) return Version::incomplete;
    if ((count == 3 || (count == 4 && bytes[3] == 0)) && memcmp(bytes, "2.0", 3) == 0) return Version::modern;
    return count == 4 ? Version::legacyCandidate : Version::incomplete;
}

inline bool knownPalette(uint32_t value) { return value == 1 || value == 2 || (value >= 10 && value <= 22); }

template <typename Transfer>
int32_t legacyRead(Transfer transfer, uint8_t group, uint8_t command, bool channel,
                   uint8_t* buffer, uint16_t capacity, uint16_t& receivedCount, int32_t malformed) {
    receivedCount = 0;
    if (capacity == 0 || capacity > PacketLimit - LegacyPrefixSize) return malformed;
    const uint16_t selector = static_cast<uint16_t>(group) << 8;
    // Uvc10 uses a class-directed OUT request carrying GET_CUR before reading the response.
    uint8_t request[] = {LegacyPrefixSize, 0, command, 1};
    const uint16_t requestSize = channel ? sizeof(request) : LegacyPrefixSize;
    uint16_t transferred = 0;
    auto status = transfer(0x21, 0x81, selector, request, requestSize, transferred);
    if (status != 0 || transferred != requestSize) return status != 0 ? status : malformed;
    uint8_t packet[PacketLimit]{};
    status = transfer(0xa1, 0x81, selector, packet, capacity + LegacyPrefixSize, transferred);
    if (status != 0) return status;
    if (transferred <= LegacyPrefixSize || transferred > capacity + LegacyPrefixSize ||
        packet[0] != LegacyPrefixSize || packet[2] != command) return malformed;
    receivedCount = transferred - LegacyPrefixSize;
    memcpy(buffer, packet + LegacyPrefixSize, receivedCount);
    return 0;
}

template <typename Transfer>
int32_t legacyWrite(Transfer transfer, uint8_t group, uint8_t command,
                    const uint8_t* bytes, uint16_t count, int32_t malformed) {
    if (count == 0 || count > PacketLimit - LegacyPrefixSize) return malformed;
    uint8_t packet[PacketLimit] = {LegacyPrefixSize, 0x88, command};
    memcpy(packet + LegacyPrefixSize, bytes, count);
    uint16_t transferred = 0;
    const auto status = transfer(0x21, 0x01, static_cast<uint16_t>(group) << 8, packet,
                                 count + LegacyPrefixSize, transferred);
    return status != 0 || transferred == count + LegacyPrefixSize ? status : malformed;
}
}

#endif

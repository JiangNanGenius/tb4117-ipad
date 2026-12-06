#ifndef TB4117_THERMAL_XU_H
#define TB4117_THERMAL_XU_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "../Shared/ProbeProtocol.h"

namespace thermalxu {
constexpr uint8_t LegacyHeaderSize = 3;
constexpr uint16_t LegacyPacketSize = 512;
constexpr size_t LegacyBlockCapacity = 47;
constexpr uint8_t LegacySnapshotLengthRequest = 0x85;

struct Region {
    uint32_t x, y, width, height;

    bool isValid() const {
        return x < TB4117HotspotWidth && y < TB4117HotspotHeight && width > 0 && height > 0 &&
            width <= TB4117HotspotWidth - x && height <= TB4117HotspotHeight - y;
    }
};

struct RegionReading {
    uint32_t x, y, tenths;
};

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

struct LegacyBlock {
    uint8_t group;
    uint8_t command;
    uint8_t wireSize;
    uint8_t offset;
    uint8_t maximum;
    uint8_t width = 1;
};

constexpr LegacyBlock legacyBlock(uint64_t setting) {
    switch (setting) {
        case TB4117Brightness: return {2, 1, 2, 1, 100};
        case TB4117Contrast: return {2, 2, 2, 1, 100};
        case TB4117Palette: return {2, 5, 24, 5, 22};
        case TB4117Flip: return {2, 6, 29, 1, 3};
        case TB4117OverlayMax: return {3, 1, 47, 2, 1};
        case TB4117OverlayMin: return {3, 1, 47, 3, 1};
        case TB4117OverlayAverage: return {3, 1, 47, 4, 1};
        case TB4117OverlayStream: return {3, 1, 47, 31, 1};
        case TB4117OverlayCenter: return {3, 1, 47, 44, 1};
        case TB4117StreamCoding: return {3, 5, 2, 1, 255};
        case TB4117ThermometryEnabled: return {3, 1, 47, 1, 1};
        case TB4117OverlayBackground: return {3, 1, 47, 45, 1};
        case TB4117OverlayAlarmColor: return {3, 1, 47, 46, 1};
        case TB4117Emissivity: return {3, 1, 47, 16, 100, 4};
        case TB4117TemperatureRange: return {3, 1, 47, 6, 255};
        case TB4117MeasurementMode: return {3, 2, 3, 1, 3};
        default: return {};
    }
}

inline uint32_t fieldValue(const uint8_t* bytes, uint8_t width) {
    uint32_t value = bytes[0];
    if (width == 4) value |= (uint32_t(bytes[1]) << 8) | (uint32_t(bytes[2]) << 16) | (uint32_t(bytes[3]) << 24);
    return value;
}

inline void setFieldValue(uint8_t* bytes, uint8_t width, uint32_t value) {
    for (uint8_t index = 0; index < width; ++index) bytes[index] = static_cast<uint8_t>(value >> (8 * index));
}

constexpr uint16_t RegionRequestSize = 234;
constexpr uint16_t RegionResultSize = 236;

inline bool regionRequest(const Region* regions, uint8_t count, uint8_t (&request)[RegionRequestSize]) {
    if (count == 0 || count > 10) return false;
    memset(request, 0, sizeof(request));
    request[0] = 1;
    request[8] = 0xea;
    request[9] = 0x07;
    request[13] = count;
    for (uint8_t index = 0; index < count; ++index) {
        const auto& bounds = regions[index];
        if (!bounds.isValid()) return false;
        auto* region = request + 14 + index * 22;
        region[0] = index + 1;
        region[1] = 1;
        setFieldValue(region + 2, 4, bounds.x);
        setFieldValue(region + 6, 4, bounds.y);
        setFieldValue(region + 10, 4, bounds.width);
        setFieldValue(region + 14, 4, bounds.height);
        setFieldValue(region + 18, 4, 100);
    }
    return true;
}

inline bool regionReading(const Region& requested, uint8_t index, const uint8_t* reply, uint32_t size, RegionReading& value) {
    constexpr uint32_t first = 26, stride = 21;
    const uint32_t offset = first + index * stride;
    if (!requested.isValid() || index >= 10 || size < offset + stride || reply[offset] != index + 1) return false;
    const auto* region = reply + offset;
    value = {fieldValue(region + 13, 4), fieldValue(region + 17, 4), fieldValue(region + 1, 4)};
    return value.x >= requested.x && value.x - requested.x < requested.width &&
        value.y >= requested.y && value.y - requested.y < requested.height &&
        (value.tenths <= 15000 || value.tenths >= UINT32_MAX - 799);
}

inline bool readMeasurementMode(const uint8_t* bytes, uint16_t size, uint32_t& value) {
    if (size != 3 || bytes[0] > 1 || bytes[1] < 1 || bytes[1] > 2 || bytes[2] > 1) return false;
    value = bytes[2] != 0 ? 3 : bytes[1];
    return true;
}

inline bool writeMeasurementMode(uint8_t* bytes, uint16_t size, uint64_t value) {
    uint32_t previous;
    if (!readMeasurementMode(bytes, size, previous) || value < 1 || value > 3) return false;
    bytes[0] = 1;
    if (value < 3) bytes[1] = static_cast<uint8_t>(value);
    bytes[2] = value == 3;
    return true;
}

inline bool blockValue(LegacyBlock field, const uint8_t* bytes, uint16_t size, uint32_t& value) {
    if (field.group == 3 && field.command == 2) return readMeasurementMode(bytes, size, value);
    if (field.offset + field.width > size) return false;
    value = fieldValue(bytes + field.offset, field.width);
    return value <= field.maximum;
}

inline bool validatedBlock(LegacyBlock field, const uint8_t* bytes, uint16_t size) {
    if (size != field.wireSize && !(field.group == 3 && field.command == 1 && size == 32)) return false;
    uint32_t value;
    if (!blockValue(field, bytes, size, value)) return false;
    if (field.group == 2 && field.command == 5 && !knownPalette(bytes[field.offset])) return false;
    if (field.group != 3 || field.command != 1) return true;
    // Empty or echoed settings cannot provide the unchanged measurement fields for a write.
    const auto emissivity = fieldValue(bytes + 16, 4);
    return 1 <= emissivity && emissivity <= 100 &&
        bytes[1] <= 1 && bytes[2] <= 1 && bytes[3] <= 1 && bytes[4] <= 1 && bytes[31] <= 1 &&
        (size == 32 || bytes[44] <= 1);
}

inline bool editLegacyBlock(LegacyBlock field, const uint8_t* bytes, uint16_t size,
                            uint64_t value, uint8_t (&packet)[LegacyHeaderSize + LegacyBlockCapacity]) {
    if (size == 0 || size != field.wireSize || size > LegacyBlockCapacity ||
        value > field.maximum || (field.group == 3 && field.command == 1 && field.offset == 16 && value == 0) ||
        !validatedBlock(field, bytes, size)) return false;
    const uint8_t header[] = {LegacyHeaderSize, 0x88, field.command};
    memcpy(packet, header, sizeof(header));
    memcpy(packet + LegacyHeaderSize, bytes, size);
    packet[LegacyHeaderSize] = 1;
    if (field.group == 3 && field.command == 2) return writeMeasurementMode(packet + LegacyHeaderSize, size, value);
    setFieldValue(packet + LegacyHeaderSize + field.offset, field.width, static_cast<uint32_t>(value));
    return true;
}

struct LocalClock {
    uint16_t year;
    uint8_t month, day, hour, minute, second;
};

inline bool validClock(LocalClock clock) {
    if (clock.year < 2000 || clock.year > 2099 || clock.month < 1 || clock.month > 12 ||
        clock.hour > 23 || clock.minute > 59 || clock.second > 59) return false;
    const uint8_t days[] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
    return clock.day >= 1 && clock.day <= days[clock.month - 1] + (clock.month == 2 && clock.year % 4 == 0);
}

inline bool encodeClock(uint64_t value, uint8_t (&bytes)[10]) {
    const LocalClock clock = {static_cast<uint16_t>(value), static_cast<uint8_t>(value >> 16),
        static_cast<uint8_t>(value >> 24), static_cast<uint8_t>(value >> 32), static_cast<uint8_t>(value >> 40),
        static_cast<uint8_t>(value >> 48)};
    if (!validClock(clock) || (value >> 56) > 1) return false;
    const uint8_t wire[] = {static_cast<uint8_t>(clock.year), static_cast<uint8_t>(clock.year >> 8),
        clock.month, clock.day, clock.hour, clock.minute, clock.second, 0, 0, static_cast<uint8_t>(value >> 56)};
    memcpy(bytes, wire, sizeof(wire));
    return true;
}

template <typename SetCurrent>
int32_t initializeLegacy(bool& initialized, SetCurrent set) {
    if (initialized) return 0;
    uint8_t setup[] = {0, 5};
    const auto status = set(0x0300, setup, sizeof(setup));
    initialized = status == 0;
    return status;
}

// UHikCamera's Uvc10 path sends the command and its payload in a single SET_CUR.
// Controls that update a shared settings block require a verified read before writing.
template <typename SetCurrent>
int32_t sendLegacySetting(bool& initialized, uint64_t setting, uint64_t value, int32_t invalid, SetCurrent set) {
    const auto layout = legacySetting(setting);
    if (layout.size == 0 || value < layout.minimum || value > layout.maximum ||
        (setting == TB4117Palette && !knownPalette(static_cast<uint32_t>(value)))) return invalid;
    const auto status = initializeLegacy(initialized, set);
    if (status != 0) return status;
    uint8_t bytes[27] = {3, layout.operation, layout.command, 1};
    bytes[layout.valueOffset] = static_cast<uint8_t>(value);
    return set(0x0200, bytes, layout.size);
}

template <typename Request>
int32_t exchangeLegacy(uint8_t group, uint8_t request, uint8_t* prefix, uint16_t sent, uint8_t* output,
                       uint16_t capacity, uint16_t& actual, int32_t malformed, Request transfer) {
    actual = 0;
    if (sent < LegacyHeaderSize || sent > LegacyPacketSize || capacity == 0 ||
        capacity > LegacyPacketSize - LegacyHeaderSize) return malformed;
    const uint16_t selector = static_cast<uint16_t>(group) << 8;
    uint16_t transferred = 0;
    auto status = transfer(0x21, request, selector, prefix, sent, transferred);
    if (status != 0 || transferred != sent) return status != 0 ? status : malformed;
    uint8_t response[LegacyPacketSize]{};
    status = transfer(0xa1, request, selector, response, capacity + LegacyHeaderSize, transferred);
    if (status != 0) return status;
    if (transferred <= LegacyHeaderSize || transferred > capacity + LegacyHeaderSize ||
        response[0] != LegacyHeaderSize || response[2] != prefix[2]) return malformed;
    actual = transferred - LegacyHeaderSize;
    memcpy(output, response + LegacyHeaderSize, actual);
    return 0;
}

template <typename Request>
int32_t getLegacy(uint8_t group, uint8_t command, bool channel, uint8_t request, uint8_t* output,
                  uint16_t capacity, uint16_t& actual, int32_t malformed, Request transfer) {
    uint8_t prefix[] = {LegacyHeaderSize, 0, command, 1};
    return exchangeLegacy(group, request, prefix, channel ? sizeof(prefix) : LegacyHeaderSize,
                          output, capacity, actual, malformed, transfer);
}

}

#endif

#include "../Driver/ThermalXU.h"
#include "../Driver/UVCMode.h"

#include <assert.h>
#include <stdio.h>

static void verifyLegacyWrites() {
    using namespace thermalxu;
    bool initialized = false;
    unsigned packets = 0;
    uint8_t latest[27]{};
    uint16_t length = 0;
    auto capture = [&](uint16_t selector, const uint8_t* bytes, uint16_t count) -> int32_t {
        if (packets++ == 0) {
            const uint8_t setup[] = {0, 5};
            assert(selector == 0x0300 && count == sizeof(setup) && memcmp(bytes, setup, count) == 0);
        } else {
            assert(selector == 0x0200 && count <= sizeof(latest));
            memcpy(latest, bytes, count);
            length = count;
        }
        return 0;
    };
    assert(sendLegacySetting(initialized, TB4117OverlayMax, 1, -1, capture) == -1);
    assert(sendLegacySetting(initialized, TB4117OverlayCenter, 0, -1, capture) == -1);
    assert(sendLegacySetting(initialized, TB4117Flip, 2, -1, capture) == -1);
    assert(sendLegacySetting(initialized, TB4117Palette, 9, -1, capture) == -1);
    assert(sendLegacySetting(initialized, TB4117Brightness, 101, -1, capture) == -1);
    assert(packets == 0 && !initialized);

    const uint8_t palettes[] = {1, 2, 1, 22};
    for (uint8_t palette : palettes) {
        const uint8_t expected[27] = {3, 0x88, 5, 1, 0, 0, 0, 0, palette};
        assert(sendLegacySetting(initialized, TB4117Palette, palette, -1, capture) == 0);
        assert(initialized && length == sizeof(expected) && memcmp(latest, expected, length) == 0);
    }
    const uint8_t brightness[] = {3, 0x88, 1, 1, 50};
    assert(sendLegacySetting(initialized, TB4117Brightness, 50, -1, capture) == 0);
    assert(length == sizeof(brightness) && memcmp(latest, brightness, length) == 0);
    const uint8_t contrast[] = {3, 0x88, 2, 1, 64};
    assert(sendLegacySetting(initialized, TB4117Contrast, 64, -1, capture) == 0);
    assert(length == sizeof(contrast) && memcmp(latest, contrast, length) == 0);
    const uint8_t background[] = {3, 1, 3, 1};
    assert(sendLegacySetting(initialized, TB4117CalibrateBackground, 1, -1, capture) == 0);
    assert(length == sizeof(background) && memcmp(latest, background, length) == 0);
    const uint8_t manual[] = {3, 1, 4, 1};
    assert(sendLegacySetting(initialized, TB4117CalibrateManually, 1, -1, capture) == 0);
    assert(length == sizeof(manual) && memcmp(latest, manual, length) == 0 && packets == 9);

    initialized = false;
    assert(sendLegacySetting(initialized, TB4117Palette, 1, -1,
        [](uint16_t selector, const uint8_t*, uint16_t) { assert(selector == 0x0300); return -2; }) == -2);
    assert(!initialized);
    printf("Legacy initialization, white/black/white, exposure and shutter packets passed\n");
}

static void verifyLegacyReads() {
    using namespace thermalxu;
    auto field = legacyBlock(TB4117OverlayCenter);
    uint8_t payload[LegacyBlockCapacity]{};
    payload[2] = 1;
    payload[12] = 34;
    payload[16] = 97;
    payload[31] = 1;
    uint8_t output[LegacyBlockCapacity]{};
    uint16_t actual = 0;
    const uint16_t replyLengths[] = {32, sizeof(payload)};
    for (const uint16_t length : replyLengths) {
        unsigned transfers = 0;
        auto exchange = [&](uint8_t type, uint8_t request, uint16_t selector, uint8_t* bytes,
                            uint16_t size, uint16_t& count) -> int32_t {
            assert(request == 0x81 && selector == 0x0300);
            if (transfers++ == 0) {
                const uint8_t expected[] = {3, 0, 1, 1};
                assert(type == 0x21 && size == sizeof(expected) && memcmp(bytes, expected, size) == 0);
                count = size;
            } else {
                assert(type == 0xa1 && size == sizeof(payload) + LegacyHeaderSize);
                const uint8_t header[] = {3, 0, 1};
                memcpy(bytes, header, sizeof(header));
                memcpy(bytes + sizeof(header), payload, length);
                count = sizeof(header) + length;
            }
            return 0;
        };
        assert(getLegacy(3, 1, true, 0x81, output, sizeof(output), actual, -1, exchange) == 0);
        assert(transfers == 2 && actual == length && memcmp(payload, output, length) == 0);
        assert(validatedBlock(legacyBlock(TB4117OverlayMax), output, actual));
        assert(validatedBlock(field, output, actual) == (length == sizeof(payload)));
        uint8_t packet[LegacyHeaderSize + LegacyBlockCapacity]{};
        assert(editLegacyBlock(field, output, actual, 1, packet) == (length == sizeof(payload)));
        if (length == sizeof(payload)) {
            const uint8_t header[] = {3, 0x88, 1, 1};
            assert(memcmp(packet, header, sizeof(header)) == 0);
            for (size_t index = 1; index < sizeof(payload); ++index) {
                assert(packet[LegacyHeaderSize + index] == (index == field.offset ? 1 : payload[index]));
            }
            assert(!editLegacyBlock(field, output, actual, 2, packet));
            const auto epsilon = legacyBlock(TB4117Emissivity);
            assert(epsilon.width == 4 && fieldValue(output + epsilon.offset, epsilon.width) == 97);
            assert(editLegacyBlock(epsilon, output, actual, 85, packet));
            assert(fieldValue(packet + LegacyHeaderSize + epsilon.offset, epsilon.width) == 85);
            assert(packet[LegacyHeaderSize + 12] == 34 && packet[LegacyHeaderSize + 31] == 1);
            assert(!editLegacyBlock(epsilon, output, actual, 0, packet));
        }
    }
    output[16] = 0;
    assert(!validatedBlock(field, output, sizeof(output)));
    assert(getLegacy(1, 5, false, 0x81, output, 10, actual, -1,
        [](uint8_t type, uint8_t request, uint16_t selector, uint8_t* bytes, uint16_t size, uint16_t& count) {
            assert(request == 0x81 && selector == 0x0100);
            if (type == 0x21) {
                const uint8_t expected[] = {3, 0, 5};
                assert(size == sizeof(expected) && memcmp(bytes, expected, size) == 0);
            } else {
                assert(type == 0xa1);
                // A real but zero-filled reply is not a validated device clock.
                memset(bytes, 0, size);
            }
            count = size;
            return 0;
        }) == -1 && actual == 0);
    assert(getLegacy(3, 9, true, LegacySnapshotLengthRequest, output, 4, actual, -1,
        [](uint8_t type, uint8_t request, uint16_t selector, uint8_t* bytes, uint16_t size, uint16_t& count) {
            assert(request == 0x85 && selector == 0x0300);
            if (type == 0x21) {
                const uint8_t expected[] = {3, 0, 9, 1};
                assert(size == sizeof(expected) && memcmp(bytes, expected, size) == 0);
            } else {
                const uint8_t reply[] = {3, 0, 9, 0, 1, 0x69, 0x4a};
                assert(type == 0xa1 && size == sizeof(reply));
                memcpy(bytes, reply, size);
            }
            count = size;
            return 0;
        }) == 0 && actual == 4 && output[1] == 1 && output[3] == 0x4a);
    const auto leapDate = uint64_t(2028) | (uint64_t(2) << 16) | (uint64_t(29) << 24) |
        (uint64_t(23) << 32) | (uint64_t(59) << 40) | (uint64_t(58) << 48);
    uint8_t clock[10]{};
    const uint8_t expectedClock[] = {0xec, 0x07, 2, 29, 23, 59, 58, 0, 0, 0};
    assert(encodeClock(leapDate, clock) && memcmp(clock, expectedClock, sizeof(clock)) == 0);
    assert(!encodeClock(leapDate - 1, clock));
    printf("Legacy read packet bounds, guarded OSD writes and clock encoding passed\n");
}

static void verifyImageReadback() {
    using namespace thermalxu;
    const auto bright = legacyBlock(TB4117Brightness);
    uint8_t output[24]{};
    uint16_t actual = 0;
    assert(getLegacy(bright.group, bright.command, true, 0x81, output, bright.wireSize, actual, -1,
        [](uint8_t type, uint8_t request, uint16_t selector, uint8_t* bytes, uint16_t size, uint16_t& count) {
            assert(request == 0x81 && selector == 0x0200);
            if (type == 0x21) {
                const uint8_t command[] = {3, 0, 1, 1};
                assert(size == sizeof(command) && memcmp(bytes, command, size) == 0);
            } else {
                const uint8_t reply[] = {3, 0, 1, 0, 62};
                assert(type == 0xa1 && size == sizeof(reply));
                memcpy(bytes, reply, size);
            }
            count = size;
            return 0;
        }) == 0);
    assert(validatedBlock(bright, output, actual) && output[bright.offset] == 62);
    output[bright.offset] = 101;
    assert(!validatedBlock(bright, output, actual));
    const auto palette = legacyBlock(TB4117Palette);
    output[palette.offset] = 2;
    assert(validatedBlock(palette, output, sizeof(output)));
    output[palette.offset] = 9;
    assert(!validatedBlock(palette, output, sizeof(output)));
    printf("Legacy brightness readback and palette validation passed\n");
}

static void verifyMeasurementControls() {
    using namespace thermalxu;
    const auto mode = legacyBlock(TB4117MeasurementMode);
    const uint8_t stored[] = {0, 2, 0};
    uint32_t value = 0;
    assert(mode.wireSize == sizeof(stored) && blockValue(mode, stored, sizeof(stored), value) && value == 2);
    uint8_t packet[LegacyHeaderSize + LegacyBlockCapacity]{};
    assert(editLegacyBlock(mode, stored, sizeof(stored), 3, packet));
    const uint8_t expected[] = {3, 0x88, 2, 1, 2, 1};
    assert(memcmp(packet, expected, sizeof(expected)) == 0);
    assert(blockValue(mode, packet + LegacyHeaderSize, sizeof(stored), value) && value == 3);
    assert(writeMeasurementMode(packet + LegacyHeaderSize, sizeof(stored), 1));
    assert(packet[3] == 1 && packet[4] == 1 && packet[5] == 0);
    assert(!editLegacyBlock(mode, stored, 2, 1, packet));
    assert(!editLegacyBlock(mode, stored, sizeof(stored), 0, packet));
    assert(!editLegacyBlock(mode, stored, sizeof(stored), 4, packet));
    const uint8_t invalidFlag[] = {0, 1, 3};
    assert(!validatedBlock(mode, invalidFlag, sizeof(invalidFlag)));

    Region area{40, 45, 60, 80};
    uint8_t command[RegionRequestSize]{};
    assert(regionRequest(&area, 1, command));
    assert(command[0] == 1 && command[10] == 0 && command[13] == 1 && command[14] == 1 && command[15] == 1);
    assert(fieldValue(command + 16, 4) == 40 && fieldValue(command + 20, 4) == 45);
    assert(fieldValue(command + 24, 4) == 60 && fieldValue(command + 28, 4) == 80);
    const Region invalidRegion{479, 0, 2, 1};
    uint8_t ignored[RegionRequestSize];
    assert(!regionRequest(&invalidRegion, 1, ignored));

    uint8_t legacyPacket[LegacyHeaderSize + RegionRequestSize] = {3, 0, 10};
    memcpy(legacyPacket + LegacyHeaderSize, command, sizeof(command));
    uint8_t body[RegionResultSize]{};
    body[26] = 1;
    setFieldValue(body + 27, 4, static_cast<uint32_t>(-37));
    setFieldValue(body + 39, 4, 58);
    setFieldValue(body + 43, 4, 50);
    unsigned phase = 0;
    const auto transfer = [&](uint8_t type, uint8_t request, uint16_t selector, uint8_t* bytes,
                              uint16_t size, uint16_t& transferred) {
        assert(selector == 0x0300 && (phase < 2 ? request == 0x85 : request == 0x81));
        if (phase++ % 2 == 0) {
            assert(type == 0x21 && size == sizeof(legacyPacket) && memcmp(bytes + 3, command, sizeof(command)) == 0);
        } else {
            const uint8_t header[] = {3, 0, 10};
            memcpy(bytes, header, sizeof(header));
            if (request == 0x85) {
                assert(size == 7);
                const uint8_t length[] = {0, 0, 0, RegionResultSize + LegacyHeaderSize};
                memcpy(bytes + 3, length, sizeof(length));
            } else {
                assert(size == RegionResultSize + LegacyHeaderSize);
                memcpy(bytes + 3, body, sizeof(body));
            }
        }
        transferred = size;
        return 0;
    };
    uint8_t count[4]{};
    uint16_t actual = 0;
    assert(exchangeLegacy(3, 0x85, legacyPacket, sizeof(legacyPacket), count, sizeof(count), actual, -1, transfer) == 0);
    assert(actual == sizeof(count) && count[3] == RegionResultSize + LegacyHeaderSize);
    uint8_t reply[RegionResultSize]{};
    assert(exchangeLegacy(3, 0x81, legacyPacket, sizeof(legacyPacket), reply, sizeof(reply), actual, -1, transfer) == 0);
    RegionReading reading{};
    assert(phase == 4 && regionReading(area, 0, reply, actual, reading));
    assert(reading.x == 58 && reading.y == 50 && reading.tenths == static_cast<uint32_t>(-37));
    assert(!regionReading(area, 0, reply, 46, reading));
    setFieldValue(reply + 39, 4, 100);
    assert(!regionReading(area, 0, reply, actual, reading));
    printf("Read-modify-write measurement modes and Android-style region queries passed\n");
}

int main() {
    assert(TB4117MinimumSettingProtocol(TB4117Palette, 0) == 7);
    assert(TB4117MinimumSettingProtocol(TB4117Palette, 1) == 12);
    assert(TB4117MinimumSettingProtocol(TB4117Emissivity, 0) == 12);
    assert(TB4117MinimumSettingProtocol(TB4117MeasurementMode, 0) == 13);
    using namespace thermalxu;
    verifyMeasurementControls();
    uint8_t bytes[4]{};
    markReceive(bytes, sizeof(bytes));
    assert(version(bytes, sizeof(bytes), received(bytes, sizeof(bytes))) == Version::incomplete);

    // This is the four-byte response observed on the module that stopped streaming.
    memset(bytes, 0, sizeof(bytes));
    assert(received(bytes, sizeof(bytes)));
    assert(version(bytes, sizeof(bytes), received(bytes, sizeof(bytes))) == Version::unrecognized);
    assert(legacyWriteCandidate(bytes, 4, true, true));
    assert(!legacyWriteCandidate(bytes, 4, false, true));
    assert(!legacyWriteCandidate(bytes, 4, true, false));

    memcpy(bytes, "1.0", sizeof(bytes));
    assert(version(bytes, 4, true) == Version::unrecognized);
    assert(version(bytes, 3, true) == Version::unrecognized);
    assert(legacyWriteCandidate(bytes, 4, true, true));
    assert(!legacyWriteCandidate(bytes, 3, true, true));
    memcpy(bytes, "3.0", sizeof(bytes));
    assert(!legacyWriteCandidate(bytes, 4, true, true));
    memcpy(bytes, "2.0", sizeof(bytes));
    assert(version(bytes, 0, true) == Version::incomplete);
    assert(version(bytes, 2, true) == Version::incomplete);
    assert(version(bytes, 4, false) == Version::incomplete);
    assert(version(bytes, 3, true) == Version::modern && version(bytes, 4, true) == Version::modern);
    bytes[3] = sentinel(3);
    assert(version(bytes, 4, true) == Version::unrecognized);

    assert(knownPalette(1) && knownPalette(2) && knownPalette(22) && !knownPalette(3) && !knownPalette(23));
    verifyLegacyWrites();
    verifyLegacyReads();
    verifyImageReadback();
    // Two valid extension units, followed by a truncated control bitmap and a video interface.
    const uint8_t descriptors[] = {
        9, 4, 0, 0, 0, 14, 1, 0, 0,
        5, 0x24, 1, 0x10, 1,
        9, 0x24, 5, 3, 1, 0, 0, 1, 3,
        26, 0x24, 6, 10, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        7, 0, 2, 0x1e, 0x80, 0,
        25, 0x24, 6, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 0, 1, 0x01, 0,
        25, 0x24, 6, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        2, 0, 2, 0x01, 0,
        9, 4, 1, 0, 1, 14, 2, 0, 0,
        7, 5, 0x81, 2, 0, 2, 0,
    };
    const auto parsed = uvc::parseConfiguration(descriptors, sizeof(descriptors));
    assert(parsed.version == 0x110 && parsed.processingUnit == 3 && parsed.processingControls == 3);
    assert(parsed.hasThermalExtensionUnit && parsed.thermalSelectors == 0x1e && parsed.extensionUnitCount == 2);
    assert(parsed.extensionUnits[0].id == 10 && parsed.extensionUnits[0].declaredControls == 7);
    assert(parsed.extensionUnits[0].guidFirst == 0x0807060504030201 && parsed.extensionUnits[0].guidLast == 0x100f0e0d0c0b0a09);
    assert(parsed.extensionUnits[0].selectors == 0x801e && parsed.extensionUnits[1].id == 11);
    assert(parsed.hasVideoStreamingInterface && parsed.endpoint == 0x81);
    printf("Thermal XU version checks passed for zero, truncated, unknown and 2.0 responses\n");
    printf("Cached UVC descriptor metadata and truncated extension bounds passed\n");
}

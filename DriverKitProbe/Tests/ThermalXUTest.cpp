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

int main() {
    using namespace thermalxu;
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

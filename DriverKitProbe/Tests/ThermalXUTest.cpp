#include "../Driver/ThermalXU.h"

#include <assert.h>
#include <stdio.h>

int main() {
    using namespace thermalxu;
    uint8_t bytes[64]{};
    markReceive(bytes, 4);
    assert(!received(bytes, 4));
    assert(version(bytes, 4, false) == Version::incomplete);
    memset(bytes, 0, 4);
    assert(received(bytes, 4));
    assert(version(bytes, 4, true) == Version::legacyCandidate);
    assert(version(bytes, 2, true) == Version::incomplete);
    memcpy(bytes, "2.0", 4);
    assert(version(bytes, 4, true) == Version::modern);
    assert(LegacyInit[0] == 0 && LegacyInit[1] == 5);

    int calls = 0;
    uint16_t count = 0;
    const auto mockRead = [&calls](uint8_t type, uint8_t request, uint16_t value,
                                   uint8_t* packet, uint16_t size, uint16_t& transferred) -> int32_t {
        assert(request == 0x81 && value == 0x0200);
        if (calls++ == 0) {
            const uint8_t prefix[] = {3, 0, 1, 1};
            assert(type == 0x21 && size == sizeof(prefix) && memcmp(prefix, packet, size) == 0);
        } else {
            const uint8_t reply[] = {3, 0, 1, 1, 64};
            assert(type == 0xa1 && size == sizeof(reply));
            memcpy(packet, reply, size);
        }
        transferred = size;
        return 0;
    };
    assert(legacyRead(mockRead, 2, 1, true, bytes, 2, count, -12) == 0);
    assert(calls == 2 && count == 2 && bytes[1] == 64);

    calls = 0;
    const auto blankRead = [&calls](uint8_t, uint8_t, uint16_t, uint8_t*, uint16_t size, uint16_t& transferred) -> int32_t {
        ++calls;
        transferred = size;
        return 0;
    };
    assert(legacyRead(blankRead, 2, 5, true, bytes, 24, count, -12) == -12 && count == 0 && calls == 2);
    assert(knownPalette(1) && knownPalette(2) && knownPalette(22) && !knownPalette(3) && !knownPalette(23));

    // A write-only palette ends at the SDK's SET transaction. The app has no current read-back value.
    calls = 0;
    const auto mockWrite = [&calls](uint8_t type, uint8_t request, uint16_t value,
                                    uint8_t* packet, uint16_t size, uint16_t& transferred) -> int32_t {
        ++calls;
        assert(type == 0x21 && request == 1 && value == 0x0200 && size == 27);
        assert(packet[0] == 3 && packet[1] == 0x88 && packet[2] == 5 && packet[3] == 1 && packet[8] == 2);
        transferred = size;
        return 0;
    };
    memset(bytes, 0, sizeof(bytes));
    bytes[0] = 1;
    bytes[5] = 2;
    assert(legacyWrite(mockWrite, 2, 5, bytes, 24, -12) == 0 && calls == 1);
    printf("Thermal XU version detection, zero replies, legacy reads and write-only packet passed\n");
}

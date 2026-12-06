#include "../Driver/ThermalXU.h"

#include <assert.h>
#include <stdio.h>

int main() {
    using namespace thermalxu;
    uint8_t bytes[4]{};
    markReceive(bytes, sizeof(bytes));
    assert(version(bytes, sizeof(bytes), received(bytes, sizeof(bytes))) == Version::incomplete);

    // This is the four-byte response observed on the module that stopped streaming.
    memset(bytes, 0, sizeof(bytes));
    assert(received(bytes, sizeof(bytes)));
    assert(version(bytes, sizeof(bytes), received(bytes, sizeof(bytes))) == Version::unrecognized);

    memcpy(bytes, "1.0", sizeof(bytes));
    assert(version(bytes, 4, true) == Version::unrecognized);
    assert(version(bytes, 3, true) == Version::unrecognized);
    memcpy(bytes, "2.0", sizeof(bytes));
    assert(version(bytes, 0, true) == Version::incomplete);
    assert(version(bytes, 2, true) == Version::incomplete);
    assert(version(bytes, 4, false) == Version::incomplete);
    assert(version(bytes, 3, true) == Version::modern && version(bytes, 4, true) == Version::modern);
    bytes[3] = sentinel(3);
    assert(version(bytes, 4, true) == Version::unrecognized);

    assert(knownPalette(1) && knownPalette(2) && knownPalette(22) && !knownPalette(3) && !knownPalette(23));
    printf("Thermal XU version checks passed for zero, truncated, unknown and 2.0 responses\n");
}

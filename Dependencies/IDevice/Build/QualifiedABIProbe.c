#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "idevice.h"

typedef IdeviceFfiError *(*AppQuery)(InstallationProxyClientHandle *, const uint8_t *,
                                     size_t, uint32_t, IdeviceReadbackResult **);
typedef IdeviceFfiError *(*ProfileQuery)(MisagentClientHandle *, uint32_t, IdeviceReadbackResult **);
typedef size_t (*ReadbackCount)(const IdeviceReadbackResult *);
typedef bool (*ReadbackItem)(const IdeviceReadbackResult *, size_t, const uint8_t **, size_t *);

#define REQUIRE_ABI(function, type) _Static_assert(_Generic(&(function), type: 1, default: 0), #function)
REQUIRE_ABI(idevice_query_installed_apps, AppQuery);
REQUIRE_ABI(idevice_query_profiles, ProfileQuery);
REQUIRE_ABI(idevice_readback_count, ReadbackCount);
REQUIRE_ABI(idevice_readback_item, ReadbackItem);
REQUIRE_ABI(idevice_readback_free, void (*)(IdeviceReadbackResult *));
REQUIRE_ABI(idevice_readback_error_code, int32_t (*)(const IdeviceFfiError *));
REQUIRE_ABI(idevice_error_free, void (*)(IdeviceFfiError *));

_Static_assert(sizeof(void *) == 8, "expected arm64 consumer ABI");
_Static_assert(offsetof(IdeviceFfiError, code) == 0, "native error code ABI");
_Static_assert(offsetof(IdeviceFfiError, sub_code) == 4, "native error detail ABI");
_Static_assert(offsetof(IdeviceFfiError, message) == 8, "native error message ABI");
_Static_assert(sizeof(IdeviceFfiError) == 16, "native error ABI");

static bool release_query_error(IdeviceFfiError *error) {
    if (error == NULL) {
        return false;
    }
    const bool rejected = idevice_readback_error_code(error) != 0 &&
                          error->message != NULL && strcmp(error->message, "IDevice readback failed") == 0;
    idevice_error_free(error);
    return rejected;
}

int main(void) {
    const uint8_t sentinel = 0xff;
    for (unsigned index = 0; index < 64; ++index) {
        IdeviceReadbackResult *result = NULL;
        const uint8_t *bytes = &sentinel;
        size_t length = 1;
        if (!release_query_error(idevice_query_installed_apps(NULL, &sentinel, 1, 0, &result)) ||
            result != NULL ||
            !release_query_error(idevice_query_profiles(NULL, 0, &result)) ||
            result != NULL ||
            idevice_readback_count(result) != 0 ||
            idevice_readback_item(result, 0, &bytes, &length) ||
            bytes != NULL || length != 0) {
            return 1;
        }
        idevice_readback_free(result);
    }
    puts("PASS: exact archive query rejection, opaque result and allocator ABI");
    return 0;
}

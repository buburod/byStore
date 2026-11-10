#include <stddef.h>
#include <stdint.h>
#include "idevice.h"

_Static_assert(sizeof(void *) == 8, "IDevice baseline requires a 64-bit Apple ABI");
_Static_assert(sizeof(((IdeviceFfiError *)0)->code) == sizeof(int32_t), "error code ABI changed");
_Static_assert(sizeof(((IdeviceFfiError *)0)->sub_code) == sizeof(int32_t), "error sub-code ABI changed");
_Static_assert(offsetof(IdeviceFfiError, message) == 8, "error message pointer layout changed");
_Static_assert(sizeof(IdeviceFfiError) == 16, "error struct layout changed");

/* This call is linked but never executed by the qualification recipe. */
int main(void) {
    idevice_error_free((IdeviceFfiError *)0);
    return 0;
}

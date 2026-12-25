#ifndef BYSTORE_PROVISIONING_PROFILE_METADATA_H
#define BYSTORE_PROVISIONING_PROFILE_METADATA_H

#include <stddef.h>
#include <stdint.h>

// Copies embedded plist bytes from one bounded signed-data container. This is metadata
// extraction. It confers no profile, certificate or signing authority.
int bystore_profile_cms_plist(
    const uint8_t *input, size_t input_length,
    uint8_t *output, size_t output_capacity, size_t *written
);

#endif

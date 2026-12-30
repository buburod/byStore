#ifndef BYSTORE_PORTAL_CERTIFICATE_REQUEST_H
#define BYSTORE_PORTAL_CERTIFICATE_REQUEST_H

#include <stddef.h>
#include <stdint.h>

// Validate one bounded PKCS#10 request and fingerprint its public SubjectPublicKeyInfo.
// The request proves possession only. It confers no Portal or signing authority.
int bystore_portal_csr_public_key(
    const uint8_t *input, size_t input_length, uint8_t public_key_sha256[32]
);

#endif

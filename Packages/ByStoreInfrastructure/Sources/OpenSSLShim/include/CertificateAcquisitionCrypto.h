#ifndef BSTORE_CERTIFICATE_ACQUISITION_CRYPTO_H
#define BSTORE_CERTIFICATE_ACQUISITION_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

// Outputs use caller-owned buffers. Both lengths are zero on failure.
int bystore_create_certificate_request(const uint8_t *name, size_t name_length,
    uint8_t *csr, size_t csr_capacity, size_t *csr_length,
    uint8_t *key, size_t key_capacity, size_t *key_length);

int bystore_developer_certificate_matches_team(const uint8_t *der, size_t der_length,
    const uint8_t *team, size_t team_length);

#endif

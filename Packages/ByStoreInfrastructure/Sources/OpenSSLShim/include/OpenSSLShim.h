#ifndef BYSTORE_OPENSSL_SHIM_H
#define BYSTORE_OPENSSL_SHIM_H

#include <stddef.h>
#include <stdint.h>
#include "ProvisioningProfileMetadata.h"
#include "CodeSignatureCMS.h"
#include "PortalCertificateRequest.h"
#include "CertificateAcquisitionCrypto.h"

typedef int (*BStorePKCS12Check)(void *context);

enum {
    BSTORE_P12_OK = 0,
    BSTORE_P12_INVALID = 1,
    BSTORE_P12_AUTHENTICATION = 2,
    BSTORE_P12_UNSUPPORTED = 3,
    BSTORE_P12_CANCELLED = 4,
    BSTORE_P12_DEADLINE = 5,
    BSTORE_P12_CRYPTO_FAILURE = 6
};

int bystore_p12_verify_mac(
    const uint8_t *authenticated_safe, size_t authenticated_safe_length,
    const uint8_t *expected_mac, size_t expected_mac_length,
    const uint8_t *salt, size_t salt_length,
    uint64_t iterations, int use_sha256,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context
);

int bystore_pbe_decrypt(
    const uint8_t *algorithm_der, size_t algorithm_der_length,
    const uint8_t *ciphertext, size_t ciphertext_length,
    const uint8_t *password, size_t password_length,
    int allow_exact_legacy_oid,
    BStorePKCS12Check check, void *check_context,
    uint8_t **plaintext, size_t *plaintext_length
);

int bystore_pkcs8_validate(
    const uint8_t *private_key_der, size_t private_key_length,
    unsigned int *key_bits, int *is_rsa
);

int bystore_pkcs8_matches_certificate(
    const uint8_t *private_key_der, size_t private_key_length,
    const uint8_t *certificate_der, size_t certificate_length,
    int *matches, unsigned int *key_bits, int *is_rsa,
    BStorePKCS12Check check, void *check_context
);

int bystore_certificate_metadata(
    const uint8_t *certificate_der, size_t certificate_length,
    uint8_t certificate_sha256[32], uint8_t public_key_sha256[32],
    int64_t *not_before_unix, int64_t *not_after_unix,
    unsigned int *key_bits, int *is_rsa,
    BStorePKCS12Check check, void *check_context
);

/* Issuer relationship only; this does not establish trust or verify chain signatures. */
int bystore_certificate_issues(
    const uint8_t *issuer_der, size_t issuer_length,
    const uint8_t *child_der, size_t child_length,
    int *issues, BStorePKCS12Check check, void *check_context
);

int bystore_p12_export(
    const uint8_t *private_key_der, size_t private_key_length,
    const uint8_t *leaf_certificate_der, size_t leaf_certificate_length,
    const uint8_t *chain_frame, size_t chain_frame_length,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context,
    uint8_t **container, size_t *container_length
);

void bystore_p12_clear_free(void *memory, size_t length);

#endif

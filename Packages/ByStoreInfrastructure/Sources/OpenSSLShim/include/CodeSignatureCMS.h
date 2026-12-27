#ifndef BYSTORE_CODE_SIGNATURE_CMS_H
#define BYSTORE_CODE_SIGNATURE_CMS_H

#include <stddef.h>
#include <stdint.h>

// Verify detached binary CMS against the exact M06 certificate digest. Certificate
// issuance and device acceptance are separate from mathematical signature verification.
int bystore_verify_code_signature_cms(
    const uint8_t *cms, size_t cms_length, const uint8_t *directory, size_t directory_length,
    const uint8_t *certificate_digest, size_t certificate_digest_length,
    const uint8_t *team, size_t team_length
);

// Check the signature of the exact profile container already pinned by M07.
// An Apple issuer chain is an external trust result, separate from this check.
int bystore_verify_pinned_profile_cms(const uint8_t *input, size_t length);

#endif

#include "CodeSignatureCMS.h"

#include <openssl/cms.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/objects.h>
#include <openssl/x509.h>

int bystore_verify_code_signature_cms(
    const uint8_t *bytes, size_t length, const uint8_t *directory, size_t directory_length,
    const uint8_t *certificate_digest, size_t certificate_digest_length,
    const uint8_t *team, size_t team_length
) {
    const size_t limit = 8 * 1024 * 1024;
    if (bytes == NULL || directory == NULL || certificate_digest == NULL || length == 0 ||
        length > limit || directory_length == 0 || directory_length > limit || certificate_digest_length != 32 ||
        team == NULL || team_length == 0 || team_length > 128) {
        return 0;
    }

    ERR_clear_error();
    int verified = 0;
    const unsigned char *cursor = bytes;
    CMS_ContentInfo *cms = d2i_CMS_ContentInfo(NULL, &cursor, (long)length);
    BIO *content = NULL;
    STACK_OF(X509) *certificates = NULL;
    STACK_OF(X509) *trusted = NULL;

    if (cms == NULL || cursor != bytes + length ||
        OBJ_obj2nid(CMS_get0_type(cms)) != NID_pkcs7_signed ||
        OBJ_obj2nid(CMS_get0_eContentType(cms)) != NID_pkcs7_data || CMS_is_detached(cms) != 1) {
        goto finish;
    }

    STACK_OF(CMS_SignerInfo) *infos = CMS_get0_SignerInfos(cms);
    if (infos == NULL || sk_CMS_SignerInfo_num(infos) != 1) {
        goto finish;
    }
    CMS_SignerInfo *signer = sk_CMS_SignerInfo_value(infos, 0);
    X509_ALGOR *digest_algorithm = NULL;
    CMS_SignerInfo_get0_algs(signer, NULL, NULL, &digest_algorithm, NULL);
    if (digest_algorithm == NULL || OBJ_obj2nid(digest_algorithm->algorithm) != NID_sha256) {
        goto finish;
    }

    certificates = CMS_get1_certs(cms);
    int certificate_count = certificates == NULL ? 0 : sk_X509_num(certificates);
    if (certificate_count == 0 || certificate_count > 32) {
        goto finish;
    }
    X509 *selected = NULL;
    for (int i = 0; i < certificate_count; i++) {
        X509 *candidate = sk_X509_value(certificates, i);
        unsigned char actual[32];
        unsigned int written = 0;
        if (X509_digest(candidate, EVP_sha256(), actual, &written) == 1 && written == sizeof(actual) &&
            CRYPTO_memcmp(actual, certificate_digest, sizeof(actual)) == 0) {
            if (selected != NULL) {
                goto finish;
            }
            selected = candidate;
        }
    }
    if (selected == NULL || CMS_SignerInfo_cert_cmp(signer, selected) != 0) {
        goto finish;
    }
    EVP_PKEY *public_key = X509_get0_pubkey(selected);
    if (public_key == NULL || EVP_PKEY_is_a(public_key, "RSA") != 1 ||
        EVP_PKEY_get_bits(public_key) < 2048 || EVP_PKEY_get_bits(public_key) > 8192) {
        goto finish;
    }
    X509_NAME *subject = X509_get_subject_name(selected);
    int index = subject == NULL ? -1 : X509_NAME_get_index_by_NID(subject, NID_organizationalUnitName, -1);
    if (index < 0 || X509_NAME_get_index_by_NID(subject, NID_organizationalUnitName, index) >= 0) {
        goto finish;
    }
    ASN1_STRING *unit = X509_NAME_ENTRY_get_data(X509_NAME_get_entry(subject, index));
    if (unit == NULL || ASN1_STRING_length(unit) <= 0 || ASN1_STRING_length(unit) > 128) {
        goto finish;
    }
    unsigned char *name = NULL;
    int name_length = ASN1_STRING_to_UTF8(&name, unit);
    int matching_team = name != NULL && name_length == (int)team_length &&
        CRYPTO_memcmp(name, team, team_length) == 0;
    OPENSSL_free(name);
    if (!matching_team) {
        goto finish;
    }

    trusted = sk_X509_new_null();
    content = BIO_new_mem_buf(directory, (int)directory_length);
    // M06 supplied the exact certificate digest. Verify all content and signed
    // attributes with that certificate, and keep issuer trust a separate result.
    if (content != NULL && trusted != NULL && sk_X509_push(trusted, selected) > 0) {
        verified = CMS_verify(cms, trusted, NULL, content, NULL,
                              CMS_BINARY | CMS_NOINTERN | CMS_NO_SIGNER_CERT_VERIFY) == 1;
    }

finish:
    sk_X509_free(trusted);
    sk_X509_pop_free(certificates, X509_free);
    BIO_free(content);
    CMS_ContentInfo_free(cms);
    ERR_clear_error();
    return verified;
}

int bystore_verify_pinned_profile_cms(const uint8_t *input, size_t length) {
    if (input == NULL || length == 0 || length > 1024 * 1024) {
        return 0;
    }
    ERR_clear_error();
    const unsigned char *cursor = input;
    CMS_ContentInfo *cms = d2i_CMS_ContentInfo(NULL, &cursor, (long)length);
    int verified = cms != NULL && cursor == input + length &&
        OBJ_obj2nid(CMS_get0_type(cms)) == NID_pkcs7_signed &&
        OBJ_obj2nid(CMS_get0_eContentType(cms)) == NID_pkcs7_data &&
        CMS_is_detached(cms) == 0 &&
        CMS_verify(cms, NULL, NULL, NULL, NULL, CMS_BINARY | CMS_NO_SIGNER_CERT_VERIFY) == 1;
    CMS_ContentInfo_free(cms);
    ERR_clear_error();
    return verified;
}

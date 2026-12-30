#include "CertificateAcquisitionCrypto.h"

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509v3.h>
#include <string.h>

int bystore_create_certificate_request(const uint8_t *name, size_t name_length,
    uint8_t *csr, size_t csr_capacity, size_t *csr_length,
    uint8_t *key, size_t key_capacity, size_t *key_length) {
    if (csr_length == NULL || key_length == NULL) return 0;
    *csr_length = *key_length = 0;
    if (name == NULL || name_length == 0 || name_length > 128 || csr == NULL || key == NULL ||
        csr_capacity == 0 || key_capacity == 0 || csr_capacity > 65536 || key_capacity > 65536) return 0;

    ERR_clear_error();
    EVP_PKEY *pair = EVP_PKEY_Q_keygen(NULL, NULL, "RSA", (size_t)2048);
    X509_REQ *request = X509_REQ_new();
    BIO *pem = BIO_new(BIO_s_mem());
    PKCS8_PRIV_KEY_INFO *private_key = NULL;
    int success = 0;
    if (pair == NULL || request == NULL || pem == NULL || X509_REQ_set_version(request, 0) != 1) goto done;
    X509_NAME *subject = X509_REQ_get_subject_name(request);
    if (subject == NULL || X509_NAME_add_entry_by_NID(subject, NID_commonName, MBSTRING_UTF8,
            name, (int)name_length, -1, 0) != 1 ||
        X509_REQ_set_pubkey(request, pair) != 1 || X509_REQ_sign(request, pair, EVP_sha256()) <= 0 ||
        X509_REQ_verify(request, pair) != 1 || PEM_write_bio_X509_REQ(pem, request) != 1) goto done;

    private_key = EVP_PKEY2PKCS8(pair);
    if (private_key == NULL) goto done;
    int encoded = i2d_PKCS8_PRIV_KEY_INFO(private_key, NULL);
    size_t written = BIO_ctrl_pending(pem);
    if (encoded <= 0 || (size_t)encoded > key_capacity || written == 0 || written > csr_capacity) goto done;
    unsigned char *cursor = key;
    if (i2d_PKCS8_PRIV_KEY_INFO(private_key, &cursor) != encoded ||
        BIO_read(pem, csr, (int)written) != (int)written) goto done;

    *csr_length = written;
    *key_length = (size_t)encoded;
    success = 1;

done:
    if (!success) OPENSSL_cleanse(key, key_capacity);
    if (private_key != NULL) {
        const unsigned char *bytes = NULL;
        int length = 0;
        if (PKCS8_pkey_get0(NULL, &bytes, &length, NULL, private_key) == 1 && bytes != NULL && length > 0) {
            OPENSSL_cleanse((void *)bytes, (size_t)length);
        }
    }
    PKCS8_PRIV_KEY_INFO_free(private_key);
    BIO_free(pem);
    X509_REQ_free(request);
    EVP_PKEY_free(pair);
    ERR_clear_error();
    return success;
}

int bystore_developer_certificate_matches_team(const uint8_t *der, size_t der_length,
    const uint8_t *team, size_t team_length) {
    if (der == NULL || der_length == 0 || der_length > 1048576 ||
        team == NULL || team_length == 0 || team_length > 128) return 0;

    ERR_clear_error();
    const unsigned char *cursor = der;
    X509 *leaf = d2i_X509(NULL, &cursor, (long)der_length);
    int matched = 0;
    if (leaf == NULL || cursor != der + der_length || X509_check_ca(leaf) != 0 ||
        X509_get_ext_by_NID(leaf, NID_key_usage, -1) < 0 ||
        (X509_get_key_usage(leaf) & KU_DIGITAL_SIGNATURE) == 0 ||
        (X509_get_extended_key_usage(leaf) & XKU_CODE_SIGN) == 0 ||
        X509_get_ext_by_NID(leaf, NID_ext_key_usage, -1) < 0) goto done;

    X509_NAME *name = X509_get_subject_name(leaf);
    if (name == NULL) goto done;
    int index = X509_NAME_get_index_by_NID(name, NID_organizationalUnitName, -1);
    if (index < 0 || X509_NAME_get_index_by_NID(name, NID_organizationalUnitName, index) >= 0) goto done;
    X509_NAME_ENTRY *entry = X509_NAME_get_entry(name, index);
    if (entry == NULL) goto done;
    ASN1_STRING *unit = X509_NAME_ENTRY_get_data(entry);
    if (unit == NULL || ASN1_STRING_length(unit) != (int)team_length) goto done;
    matched = memcmp(ASN1_STRING_get0_data(unit), team, team_length) == 0;

done:
    X509_free(leaf);
    ERR_clear_error();
    return matched;
}

#include "PortalCertificateRequest.h"

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/x509.h>
#include <string.h>

int bystore_portal_csr_public_key(
    const uint8_t *input, size_t input_length, uint8_t public_key_sha256[32]
) {
    if (input == NULL || public_key_sha256 == NULL || input_length == 0 || input_length > 64 * 1024) {
        return 0;
    }

    ERR_clear_error();
    const unsigned char *cursor = input;
    X509_REQ *request = d2i_X509_REQ(NULL, &cursor, (long)input_length);
    EVP_PKEY *public_key = NULL;
    int result = 0;
    if (request == NULL || cursor != input + input_length || X509_REQ_get_version(request) != 0) {
        goto finish;
    }

    public_key = X509_REQ_get_pubkey(request);
    if (public_key == NULL || !EVP_PKEY_is_a(public_key, "RSA")) {
        goto finish;
    }
    int bits = EVP_PKEY_get_bits(public_key);
    if (bits < 2048 || bits > 8192 || X509_REQ_verify(request, public_key) != 1) {
        goto finish;
    }

    X509_PUBKEY *encoded_key = X509_REQ_get_X509_PUBKEY(request);
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int length = 0;
    if (encoded_key != NULL &&
        ASN1_item_digest(ASN1_ITEM_rptr(X509_PUBKEY), EVP_sha256(), encoded_key, digest, &length) == 1 &&
        length == 32) {
        memcpy(public_key_sha256, digest, length);
        result = 1;
    }

finish:
    EVP_PKEY_free(public_key);
    X509_REQ_free(request);
    ERR_clear_error();
    return result;
}

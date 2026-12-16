#include "OpenSSLShim.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <openssl/crypto.h>
#include <openssl/core_names.h>
#include <openssl/evp.h>
#include <openssl/objects.h>
#include <openssl/pkcs12.h>
#include <openssl/provider.h>
#include <openssl/rand.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

#define BSTORE_P12_MAX_BYTES (8U * 1024U * 1024U)
#define BSTORE_P12_EXPORT_ITERATIONS 600000
#define BSTORE_P12_KEY_SALT_LENGTH 16
#define BSTORE_P12_MAC_SALT_LENGTH 16

static int bystore_check(BStorePKCS12Check check, void *context)
{
    if (check == NULL)
        return BSTORE_P12_OK;
    int status = check(context);
    if (status == 1)
        return BSTORE_P12_CANCELLED;
    if (status == 2)
        return BSTORE_P12_DEADLINE;
    return status == 0 ? BSTORE_P12_OK : BSTORE_P12_INVALID;
}

/* A native operation is synchronous. Check again on return before starting another one. */
#define BSTORE_FENCE_OR_GOTO(check, context, result, label) do { \
    int fence_status = bystore_check((check), (context)); \
    if (fence_status != BSTORE_P12_OK) { (result) = fence_status; goto label; } \
} while (0)

static int bystore_input_valid(const uint8_t *bytes, size_t length, size_t maximum, int allow_empty)
{
    return (allow_empty || length != 0) && length <= maximum && (length == 0 || bytes != NULL);
}

static int bystore_password_valid(const uint8_t *password, size_t length)
{
    if (length > 256 || (length != 0 && password == NULL))
        return 0;
    if (length != 0 && memchr(password, 0, length) != NULL)
        return 0;
    return 1;
}

static void bystore_clear_pkcs8_private_key(PKCS8_PRIV_KEY_INFO *info)
{
    const unsigned char *private_octets = NULL;
    int private_length = 0;
    if (info != NULL
        && PKCS8_pkey_get0(NULL, &private_octets, &private_length, NULL, info) == 1
        && private_octets != NULL && private_length > 0) {
        OPENSSL_cleanse((void *)private_octets, (size_t)private_length);
    }
}

static int bystore_read_private_key(
    const uint8_t *der, size_t der_length,
    PKCS8_PRIV_KEY_INFO **private_info, EVP_PKEY **private_key,
    unsigned int *key_bits, int *is_rsa,
    BStorePKCS12Check check, void *check_context
)
{
    const unsigned char *cursor = der;
    PKCS8_PRIV_KEY_INFO *info = NULL;
    EVP_PKEY *key = NULL;
    EVP_PKEY_CTX *check_context_key = NULL;
    int result = BSTORE_P12_INVALID;

    if (!bystore_input_valid(der, der_length, 64U * 1024U, 0) || der_length > LONG_MAX)
        return BSTORE_P12_INVALID;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    info = d2i_PKCS8_PRIV_KEY_INFO(NULL, &cursor, (long)der_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (info == NULL || cursor != der + der_length)
        goto done;
    key = EVP_PKCS82PKEY(info);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (key == NULL)
        goto done;

    int rsa = EVP_PKEY_is_a(key, "RSA");
    int bits = EVP_PKEY_get_bits(key);
    if (!rsa || bits < 2048 || bits > 8192)
        goto done;

    /* Public component equality does not validate private or CRT values. */
    check_context_key = EVP_PKEY_CTX_new_from_pkey(NULL, key, NULL);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (check_context_key == NULL)
        goto done;
    int valid = EVP_PKEY_public_check(check_context_key);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (valid != 1)
        goto done;
    valid = EVP_PKEY_private_check(check_context_key);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (valid != 1)
        goto done;
    valid = EVP_PKEY_pairwise_check(check_context_key);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (valid != 1)
        goto done;

    *private_info = info;
    *private_key = key;
    *key_bits = (unsigned int)bits;
    *is_rsa = 1;
    EVP_PKEY_CTX_free(check_context_key);
    return BSTORE_P12_OK;

done:
    EVP_PKEY_CTX_free(check_context_key);
    EVP_PKEY_free(key);
    bystore_clear_pkcs8_private_key(info);
    PKCS8_PRIV_KEY_INFO_free(info);
    return result;
}

int bystore_p12_verify_mac(
    const uint8_t *authenticated_safe, size_t authenticated_safe_length,
    const uint8_t *expected_mac, size_t expected_mac_length,
    const uint8_t *salt, size_t salt_length,
    uint64_t iterations, int use_sha256,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context
)
{
    OSSL_LIB_CTX *libctx = NULL;
    OSSL_PROVIDER *provider = NULL;
    EVP_MD *digest = NULL;
    EVP_MAC *hmac = NULL;
    EVP_MAC_CTX *mac_context = NULL;
    int result = BSTORE_P12_CRYPTO_FAILURE;
    unsigned char derived_key[EVP_MAX_MD_SIZE] = {0};
    unsigned char actual_mac[EVP_MAX_MD_SIZE] = {0};
    size_t actual_mac_length = 0;
    const char empty_password[1] = {0};
    const char *password_text = password_length == 0 ? empty_password : (const char *)password;
    const char *digest_name = use_sha256 ? "SHA256" : "SHA1";

    if (!bystore_input_valid(authenticated_safe, authenticated_safe_length, BSTORE_P12_MAX_BYTES, 0)
        || !bystore_input_valid(expected_mac, expected_mac_length, EVP_MAX_MD_SIZE, 0)
        || !bystore_input_valid(salt, salt_length, 64, 0)
        || salt_length < 8 || iterations < 1 || iterations > 1200000
        || !bystore_password_valid(password, password_length) || password_length > INT_MAX
        || expected_mac_length != (use_sha256 ? 32U : 20U))
        return BSTORE_P12_INVALID;
    int initial_status = bystore_check(check, check_context);
    if (initial_status != BSTORE_P12_OK)
        return initial_status;
    libctx = OSSL_LIB_CTX_new();
    if (libctx == NULL)
        goto done;
    provider = OSSL_PROVIDER_load(libctx, "default");
    if (provider == NULL)
        goto done;
    digest = EVP_MD_fetch(libctx, digest_name, "provider=default");
    hmac = EVP_MAC_fetch(libctx, "HMAC", "provider=default");
    mac_context = hmac == NULL ? NULL : EVP_MAC_CTX_new(hmac);
    if (digest == NULL || hmac == NULL || mac_context == NULL)
        goto done;
    int digest_length = EVP_MD_get_size(digest);
    if (digest_length <= 0 || (size_t)digest_length != expected_mac_length)
        goto invalid;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (!PKCS12_key_gen_utf8_ex(password_text, (int)password_length,
            (unsigned char *)salt, (int)salt_length, PKCS12_MAC_ID,
            (int)iterations, digest_length, derived_key, digest, libctx, "provider=default")) {
        BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);

    OSSL_PARAM mac_parameters[] = {
        OSSL_PARAM_construct_utf8_string(OSSL_MAC_PARAM_DIGEST, (char *)digest_name, 0),
        OSSL_PARAM_construct_end()
    };
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    int mac_ok = EVP_MAC_init(mac_context, derived_key, (size_t)digest_length, mac_parameters);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (mac_ok != 1)
        goto done;
    mac_ok = EVP_MAC_update(mac_context, authenticated_safe, authenticated_safe_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (mac_ok != 1)
        goto done;
    mac_ok = EVP_MAC_final(mac_context, actual_mac, &actual_mac_length, sizeof(actual_mac));
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (mac_ok != 1)
        goto done;
    result = actual_mac_length == expected_mac_length
        && CRYPTO_memcmp(actual_mac, expected_mac, expected_mac_length) == 0
        ? BSTORE_P12_OK : BSTORE_P12_AUTHENTICATION;
    goto done;

invalid:
    result = BSTORE_P12_INVALID;

done:
    OPENSSL_cleanse(derived_key, sizeof(derived_key));
    OPENSSL_cleanse(actual_mac, sizeof(actual_mac));
    EVP_MAC_CTX_free(mac_context);
    EVP_MAC_free(hmac);
    EVP_MD_free(digest);
    OSSL_PROVIDER_unload(provider);
    OSSL_LIB_CTX_free(libctx);
    return result;
}

static int bystore_rc2_40_decrypt(
    OSSL_LIB_CTX *libctx,
    const X509_ALGOR *algorithm,
    const uint8_t *ciphertext, size_t ciphertext_length,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context,
    uint8_t **plaintext, size_t *plaintext_length
)
{
    PBEPARAM *parameters = NULL;
    EVP_CIPHER *cipher = NULL;
    EVP_CIPHER_CTX *cipher_context = NULL;
    unsigned char key[EVP_MAX_KEY_LENGTH] = {0};
    unsigned char iv[EVP_MAX_IV_LENGTH] = {0};
    unsigned char *output = NULL;
    uint64_t iterations = 1;
    int update_length = 0;
    int final_length = 0;
    int result = BSTORE_P12_CRYPTO_FAILURE;
    const uint8_t empty_password[1] = {0};
    const uint8_t *password_bytes = password_length == 0 ? empty_password : password;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    parameters = ASN1_TYPE_unpack_sequence(ASN1_ITEM_rptr(PBEPARAM), algorithm->parameter);
    if (parameters == NULL || parameters->salt == NULL
        || parameters->salt->length < 8 || parameters->salt->length > 64
        || parameters->salt->data == NULL)
        goto invalid;
    if (parameters->iter != NULL
        && (!ASN1_INTEGER_get_uint64(&iterations, parameters->iter)
            || iterations < 1 || iterations > 1200000))
        goto invalid;
    if (ciphertext_length == 0 || ciphertext_length > INT_MAX
        || ciphertext_length > BSTORE_P12_MAX_BYTES - EVP_MAX_BLOCK_LENGTH)
        goto invalid;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    cipher = EVP_CIPHER_fetch(libctx, "RC2-40-CBC", "provider=legacy");
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    cipher_context = EVP_CIPHER_CTX_new();
    if (cipher == NULL || cipher_context == NULL)
        goto done;
    int key_length = EVP_CIPHER_get_key_length(cipher);
    int iv_length = EVP_CIPHER_get_iv_length(cipher);
    if (key_length != 5 || iv_length != 8
        || key_length > (int)sizeof(key) || iv_length > (int)sizeof(iv))
        goto invalid;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (!PKCS12_key_gen_utf8_ex((const char *)password_bytes, (int)password_length,
            parameters->salt->data, parameters->salt->length, PKCS12_KEY_ID,
            (int)iterations, key_length, key, EVP_sha1(), libctx, "provider=default")) {
        BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (!PKCS12_key_gen_utf8_ex((const char *)password_bytes, (int)password_length,
            parameters->salt->data, parameters->salt->length, PKCS12_IV_ID,
            (int)iterations, iv_length, iv, EVP_sha1(), libctx, "provider=default")) {
        BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);

    output = OPENSSL_malloc(ciphertext_length + (size_t)EVP_CIPHER_get_block_size(cipher));
    if (output == NULL)
        goto done;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (EVP_DecryptInit_ex2(cipher_context, cipher, key, iv, NULL) != 1) {
        result = BSTORE_P12_AUTHENTICATION;
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (EVP_DecryptUpdate(cipher_context, output, &update_length,
                          ciphertext, (int)ciphertext_length) != 1) {
        result = BSTORE_P12_AUTHENTICATION;
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (EVP_DecryptFinal_ex(cipher_context, output + update_length, &final_length) != 1) {
        result = BSTORE_P12_AUTHENTICATION;
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (update_length < 0 || final_length < 0
        || (size_t)update_length + (size_t)final_length > BSTORE_P12_MAX_BYTES)
        goto invalid;
    *plaintext = output;
    *plaintext_length = (size_t)update_length + (size_t)final_length;
    output = NULL;
    result = BSTORE_P12_OK;
    goto done;

invalid:
    result = BSTORE_P12_INVALID;
done:
    OPENSSL_cleanse(key, sizeof(key));
    OPENSSL_cleanse(iv, sizeof(iv));
    OPENSSL_clear_free(output, output == NULL ? 0 : ciphertext_length + (size_t)EVP_CIPHER_get_block_size(cipher));
    EVP_CIPHER_CTX_free(cipher_context);
    EVP_CIPHER_free(cipher);
    PBEPARAM_free(parameters);
    return result;
}

static int bystore_cbc_decrypt(
    EVP_CIPHER *cipher,
    const unsigned char *key, size_t key_length,
    const unsigned char *iv, size_t iv_length,
    const uint8_t *ciphertext, size_t ciphertext_length,
    BStorePKCS12Check check, void *check_context,
    uint8_t **plaintext, size_t *plaintext_length
)
{
    EVP_CIPHER_CTX *cipher_context = NULL;
    unsigned char *output = NULL;
    int update_length = 0;
    int final_length = 0;
    int result = BSTORE_P12_CRYPTO_FAILURE;
    int block_size = EVP_CIPHER_get_block_size(cipher);
    if (cipher == NULL || key == NULL || iv == NULL || block_size <= 0
        || key_length != (size_t)EVP_CIPHER_get_key_length(cipher)
        || iv_length != (size_t)EVP_CIPHER_get_iv_length(cipher)
        || ciphertext_length == 0 || ciphertext_length > INT_MAX
        || ciphertext_length % (size_t)block_size != 0
        || ciphertext_length > BSTORE_P12_MAX_BYTES - (size_t)block_size)
        return BSTORE_P12_INVALID;

    cipher_context = EVP_CIPHER_CTX_new();
    output = OPENSSL_malloc(ciphertext_length + (size_t)block_size);
    if (cipher_context == NULL || output == NULL)
        goto done;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (EVP_DecryptInit_ex2(cipher_context, cipher, key, iv, NULL) != 1)
        goto authentication_failure;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (EVP_DecryptUpdate(cipher_context, output, &update_length,
            ciphertext, (int)ciphertext_length) != 1)
        goto authentication_failure;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (EVP_DecryptFinal_ex(cipher_context, output + update_length, &final_length) != 1)
        goto authentication_failure;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (update_length < 0 || final_length < 0
        || (size_t)update_length + (size_t)final_length > BSTORE_P12_MAX_BYTES) {
        result = BSTORE_P12_INVALID;
        goto done;
    }
    *plaintext = output;
    *plaintext_length = (size_t)update_length + (size_t)final_length;
    output = NULL;
    result = BSTORE_P12_OK;
    goto done;

authentication_failure:
    result = BSTORE_P12_AUTHENTICATION;
done:
    OPENSSL_clear_free(output, output == NULL ? 0 : ciphertext_length + (size_t)block_size);
    EVP_CIPHER_CTX_free(cipher_context);
    return result;
}

static int bystore_3des_decrypt(
    OSSL_LIB_CTX *libctx,
    const X509_ALGOR *algorithm,
    const uint8_t *ciphertext, size_t ciphertext_length,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context,
    uint8_t **plaintext, size_t *plaintext_length
)
{
    PBEPARAM *parameters = NULL;
    EVP_CIPHER *cipher = NULL;
    unsigned char key[24] = {0};
    unsigned char iv[8] = {0};
    uint64_t iterations = 1;
    int result = BSTORE_P12_CRYPTO_FAILURE;
    const uint8_t empty_password[1] = {0};
    const uint8_t *password_bytes = password_length == 0 ? empty_password : password;

    parameters = ASN1_TYPE_unpack_sequence(ASN1_ITEM_rptr(PBEPARAM), algorithm->parameter);
    if (parameters == NULL || parameters->salt == NULL
        || parameters->salt->length < 8 || parameters->salt->length > 64
        || parameters->salt->data == NULL)
        goto invalid;
    if (parameters->iter != NULL
        && (!ASN1_INTEGER_get_uint64(&iterations, parameters->iter)
            || iterations < 1 || iterations > 1200000))
        goto invalid;
    cipher = EVP_CIPHER_fetch(libctx, "DES-EDE3-CBC", "provider=default");
    if (cipher == NULL || EVP_CIPHER_get_key_length(cipher) != (int)sizeof(key)
        || EVP_CIPHER_get_iv_length(cipher) != (int)sizeof(iv))
        goto done;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (!PKCS12_key_gen_utf8_ex((const char *)password_bytes, (int)password_length,
            parameters->salt->data, parameters->salt->length, PKCS12_KEY_ID,
            (int)iterations, (int)sizeof(key), key, EVP_sha1(), libctx, "provider=default")) {
        BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (!PKCS12_key_gen_utf8_ex((const char *)password_bytes, (int)password_length,
            parameters->salt->data, parameters->salt->length, PKCS12_IV_ID,
            (int)iterations, (int)sizeof(iv), iv, EVP_sha1(), libctx, "provider=default")) {
        BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    result = bystore_cbc_decrypt(cipher, key, sizeof(key), iv, sizeof(iv), ciphertext,
            ciphertext_length, check, check_context, plaintext, plaintext_length);
    goto done;

invalid:
    result = BSTORE_P12_INVALID;
done:
    OPENSSL_cleanse(key, sizeof(key));
    OPENSSL_cleanse(iv, sizeof(iv));
    EVP_CIPHER_free(cipher);
    PBEPARAM_free(parameters);
    return result;
}

static int bystore_pbes2_decrypt(
    OSSL_LIB_CTX *libctx,
    const X509_ALGOR *algorithm, int allow_legacy,
    const uint8_t *ciphertext, size_t ciphertext_length,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context,
    uint8_t **plaintext, size_t *plaintext_length
)
{
    PBE2PARAM *parameters = NULL;
    PBKDF2PARAM *kdf = NULL;
    EVP_CIPHER *cipher = NULL;
    EVP_MD *digest = NULL;
    unsigned char key[EVP_MAX_KEY_LENGTH] = {0};
    uint64_t iterations = 0;
    const ASN1_OBJECT *function_object = NULL;
    const ASN1_OBJECT *cipher_object = NULL;
    const void *cipher_parameters = NULL;
    int function_parameter_type = V_ASN1_UNDEF;
    int cipher_parameter_type = V_ASN1_UNDEF;
    int key_length = 0;
    int result = BSTORE_P12_CRYPTO_FAILURE;
    const uint8_t empty_password[1] = {0};
    const uint8_t *password_bytes = password_length == 0 ? empty_password : password;
    const ASN1_OCTET_STRING *salt = NULL;
    const ASN1_OCTET_STRING *iv = NULL;
    const char *cipher_name = NULL;
    const char *digest_name = NULL;

    parameters = ASN1_TYPE_unpack_sequence(ASN1_ITEM_rptr(PBE2PARAM), algorithm->parameter);
    if (parameters == NULL || parameters->keyfunc == NULL || parameters->encryption == NULL)
        goto invalid;
    X509_ALGOR_get0(&function_object, &function_parameter_type, NULL, parameters->keyfunc);
    if (function_object == NULL || OBJ_obj2nid(function_object) != NID_id_pbkdf2
        || function_parameter_type != V_ASN1_SEQUENCE || parameters->keyfunc->parameter == NULL)
        goto unsupported;
    kdf = ASN1_TYPE_unpack_sequence(ASN1_ITEM_rptr(PBKDF2PARAM), parameters->keyfunc->parameter);
    if (kdf == NULL || kdf->salt == NULL || kdf->iter == NULL
        || kdf->salt->type != V_ASN1_OCTET_STRING || kdf->salt->value.octet_string == NULL)
        goto invalid;
    salt = kdf->salt->value.octet_string;
    if (salt->length < 8 || salt->length > 64 || salt->data == NULL
        || !ASN1_INTEGER_get_uint64(&iterations, kdf->iter)
        || iterations < 1 || iterations > 1200000)
        goto invalid;

    X509_ALGOR_get0(&cipher_object, &cipher_parameter_type, &cipher_parameters, parameters->encryption);
    if (cipher_object == NULL || cipher_parameter_type != V_ASN1_OCTET_STRING
        || cipher_parameters == NULL)
        goto invalid;
    iv = (const ASN1_OCTET_STRING *)cipher_parameters;
    if (iv->length != 16 || iv->data == NULL)
        goto invalid;
    switch (OBJ_obj2nid(cipher_object)) {
    case NID_aes_128_cbc:
        if (!allow_legacy) goto unsupported;
        cipher_name = "AES-128-CBC"; break;
    case NID_aes_256_cbc: cipher_name = "AES-256-CBC"; break;
    default: goto unsupported;
    }
    cipher = EVP_CIPHER_fetch(libctx, cipher_name, "provider=default");
    if (cipher == NULL)
        goto done;
    key_length = EVP_CIPHER_get_key_length(cipher);
    if (key_length <= 0 || key_length > (int)sizeof(key))
        goto invalid;
    if (kdf->keylength != NULL) {
        uint64_t encoded_key_length = 0;
        if (!ASN1_INTEGER_get_uint64(&encoded_key_length, kdf->keylength)
            || encoded_key_length != (uint64_t)key_length)
            goto invalid;
    }
    int prf_nid = kdf->prf == NULL ? NID_hmacWithSHA1 : OBJ_obj2nid(kdf->prf->algorithm);
    switch (prf_nid) {
    case NID_hmacWithSHA1:
        if (!allow_legacy) goto unsupported;
        digest_name = "SHA1"; break;
    case NID_hmacWithSHA256: digest_name = "SHA256"; break;
    default: goto unsupported;
    }
    digest = EVP_MD_fetch(libctx, digest_name, "provider=default");
    if (digest == NULL)
        goto done;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (!PKCS5_PBKDF2_HMAC((const char *)password_bytes, (int)password_length,
            salt->data, salt->length, (int)iterations, digest, key_length, key)) {
        BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    result = bystore_cbc_decrypt(cipher, key, (size_t)key_length, iv->data, (size_t)iv->length,
            ciphertext, ciphertext_length, check, check_context, plaintext, plaintext_length);
    goto done;

unsupported:
    result = BSTORE_P12_UNSUPPORTED;
    goto done;
invalid:
    result = BSTORE_P12_INVALID;
done:
    OPENSSL_cleanse(key, sizeof(key));
    EVP_MD_free(digest);
    EVP_CIPHER_free(cipher);
    PBKDF2PARAM_free(kdf);
    PBE2PARAM_free(parameters);
    return result;
}

int bystore_pbe_decrypt(
    const uint8_t *algorithm_der, size_t algorithm_der_length,
    const uint8_t *ciphertext, size_t ciphertext_length,
    const uint8_t *password, size_t password_length,
    int allow_exact_legacy_oid,
    BStorePKCS12Check check, void *check_context,
    uint8_t **plaintext, size_t *plaintext_length
)
{
    const unsigned char *cursor = algorithm_der;
    X509_ALGOR *algorithm = NULL;
    OSSL_LIB_CTX *libctx = NULL;
    OSSL_PROVIDER *default_provider = NULL;
    OSSL_PROVIDER *legacy_provider = NULL;
    int result = BSTORE_P12_CRYPTO_FAILURE;
    const uint8_t empty_password[1] = {0};
    const uint8_t *password_bytes = password_length == 0 ? empty_password : password;
    char oid[96];

    if (plaintext == NULL || plaintext_length == NULL)
        return BSTORE_P12_INVALID;
    *plaintext = NULL;
    *plaintext_length = 0;
    if (!bystore_input_valid(algorithm_der, algorithm_der_length, 4096, 0)
        || algorithm_der_length > LONG_MAX
        || !bystore_input_valid(ciphertext, ciphertext_length, BSTORE_P12_MAX_BYTES, 0)
        || ciphertext_length > INT_MAX || !bystore_password_valid(password, password_length)
        || password_length > INT_MAX)
        return BSTORE_P12_INVALID;

    algorithm = d2i_X509_ALGOR(NULL, &cursor, (long)algorithm_der_length);
    if (algorithm == NULL || cursor != algorithm_der + algorithm_der_length) {
        result = BSTORE_P12_INVALID;
        goto done;
    }
    int oid_length = OBJ_obj2txt(oid, (int)sizeof(oid), algorithm->algorithm, 1);
    if (oid_length <= 0 || oid_length >= (int)sizeof(oid)) {
        result = BSTORE_P12_UNSUPPORTED;
        goto done;
    }
    int is_rc2 = strcmp(oid, "1.2.840.113549.1.12.1.6") == 0;
    int is_3des = strcmp(oid, "1.2.840.113549.1.12.1.3") == 0;
    int is_pbes2 = strcmp(oid, "1.2.840.113549.1.5.13") == 0;
    if (!is_pbes2 && !is_3des && !is_rc2) {
        result = BSTORE_P12_UNSUPPORTED;
        goto done;
    }
    if ((is_rc2 || is_3des) && !allow_exact_legacy_oid) {
        result = BSTORE_P12_UNSUPPORTED;
        goto done;
    }

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    libctx = OSSL_LIB_CTX_new();
    if (libctx == NULL)
        goto done;
    default_provider = OSSL_PROVIDER_load(libctx, "default");
    if (default_provider == NULL)
        goto done;
    if (is_rc2) {
        if (!allow_exact_legacy_oid)
            goto unsupported;
        legacy_provider = OSSL_PROVIDER_load(libctx, "legacy");
        if (legacy_provider == NULL)
            goto done;
        result = bystore_rc2_40_decrypt(
            libctx, algorithm, ciphertext, ciphertext_length, password_bytes, password_length,
            check, check_context, plaintext, plaintext_length
        );
        goto done;
    }
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (is_3des) {
        result = bystore_3des_decrypt(libctx, algorithm, ciphertext, ciphertext_length,
            password_bytes, password_length, check, check_context, plaintext, plaintext_length);
    } else if (is_pbes2) {
        result = bystore_pbes2_decrypt(libctx, algorithm, allow_exact_legacy_oid, ciphertext, ciphertext_length,
            password_bytes, password_length, check, check_context, plaintext, plaintext_length);
    } else {
        result = BSTORE_P12_UNSUPPORTED;
    }
    goto done;

unsupported:
    result = BSTORE_P12_UNSUPPORTED;
done:
    OSSL_PROVIDER_unload(legacy_provider);
    OSSL_PROVIDER_unload(default_provider);
    OSSL_LIB_CTX_free(libctx);
    X509_ALGOR_free(algorithm);
    return result;
}

int bystore_pkcs8_validate(
    const uint8_t *private_key_der, size_t private_key_length,
    unsigned int *key_bits, int *is_rsa
)
{
    PKCS8_PRIV_KEY_INFO *info = NULL;
    EVP_PKEY *key = NULL;
    if (key_bits == NULL || is_rsa == NULL)
        return BSTORE_P12_INVALID;
    *key_bits = 0;
    *is_rsa = 0;
    return bystore_read_private_key(private_key_der, private_key_length, &info, &key, key_bits, is_rsa, NULL, NULL)
        == BSTORE_P12_OK
        ? (EVP_PKEY_free(key), bystore_clear_pkcs8_private_key(info), PKCS8_PRIV_KEY_INFO_free(info), BSTORE_P12_OK)
        : BSTORE_P12_INVALID;
}

int bystore_pkcs8_matches_certificate(
    const uint8_t *private_key_der, size_t private_key_length,
    const uint8_t *certificate_der, size_t certificate_length,
    int *matches, unsigned int *key_bits, int *is_rsa,
    BStorePKCS12Check check, void *check_context
)
{
    PKCS8_PRIV_KEY_INFO *info = NULL;
    EVP_PKEY *key = NULL;
    X509 *certificate = NULL;
    EVP_PKEY *public_key = NULL;
    const unsigned char *cursor = certificate_der;
    int result = BSTORE_P12_INVALID;
    if (matches == NULL || key_bits == NULL || is_rsa == NULL
        || !bystore_input_valid(certificate_der, certificate_length, 1024U * 1024U, 0)
        || certificate_length > LONG_MAX)
        return BSTORE_P12_INVALID;
    *matches = 0;
    *key_bits = 0;
    *is_rsa = 0;
    result = bystore_read_private_key(private_key_der, private_key_length, &info, &key, key_bits, is_rsa,
                                      check, check_context);
    if (result != BSTORE_P12_OK)
        goto done;
    result = BSTORE_P12_INVALID;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    certificate = d2i_X509(NULL, &cursor, (long)certificate_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (certificate == NULL || cursor != certificate_der + certificate_length)
        goto done;
    public_key = X509_get_pubkey(certificate);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (public_key == NULL)
        goto done;
    int comparison = EVP_PKEY_eq(key, public_key);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    /* Different key types are a non-match (for example an EC issuer of an RSA leaf).
       -2 means the comparison operation is unsupported, not merely unequal. */
    if (comparison == -2)
        goto done;
    *matches = comparison == 1;
    result = BSTORE_P12_OK;
done:
    EVP_PKEY_free(public_key);
    X509_free(certificate);
    EVP_PKEY_free(key);
    bystore_clear_pkcs8_private_key(info);
    PKCS8_PRIV_KEY_INFO_free(info);
    return result;
}

static X509 *bystore_decode_certificate(const uint8_t *der, size_t der_length)
{
    const unsigned char *cursor = der;
    if (!bystore_input_valid(der, der_length, 1024U * 1024U, 0) || der_length > LONG_MAX)
        return NULL;
    X509 *certificate = d2i_X509(NULL, &cursor, (long)der_length);
    if (certificate == NULL || cursor != der + der_length) {
        X509_free(certificate);
        return NULL;
    }
    return certificate;
}

int bystore_certificate_metadata(
    const uint8_t *certificate_der, size_t certificate_length,
    uint8_t certificate_sha256[32], uint8_t public_key_sha256[32],
    int64_t *not_before_unix, int64_t *not_after_unix,
    unsigned int *key_bits, int *is_rsa,
    BStorePKCS12Check check, void *check_context
)
{
    X509 *certificate = NULL;
    EVP_PKEY *public_key = NULL;
    X509_PUBKEY *encoded_public_key = NULL;
    unsigned char *public_key_der = NULL;
    size_t public_key_der_allocation = 0;
    const unsigned char *cursor = certificate_der;
    unsigned int certificate_digest_length = 0;
    unsigned int public_key_digest_length = 0;
    struct tm not_before = {0};
    struct tm not_after = {0};
    int result = BSTORE_P12_INVALID;

    if (certificate_sha256 == NULL || public_key_sha256 == NULL
        || not_before_unix == NULL || not_after_unix == NULL
        || key_bits == NULL || is_rsa == NULL
        || !bystore_input_valid(certificate_der, certificate_length, 1024U * 1024U, 0)
        || certificate_length > LONG_MAX)
        return BSTORE_P12_INVALID;
    memset(certificate_sha256, 0, 32);
    memset(public_key_sha256, 0, 32);
    *not_before_unix = 0;
    *not_after_unix = 0;
    *key_bits = 0;
    *is_rsa = 0;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    certificate = d2i_X509(NULL, &cursor, (long)certificate_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (certificate == NULL || cursor != certificate_der + certificate_length)
        goto done;
    public_key = X509_get_pubkey(certificate);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (public_key == NULL)
        goto done;
    *is_rsa = EVP_PKEY_is_a(public_key, "RSA");
    int bits = EVP_PKEY_get_bits(public_key);
    if (!*is_rsa || bits < 2048 || bits > 8192)
        goto done;
    *key_bits = (unsigned int)bits;

    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    int digest_ok = X509_digest(certificate, EVP_sha256(), certificate_sha256, &certificate_digest_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (digest_ok != 1 || certificate_digest_length != 32)
        goto done;
    encoded_public_key = X509_get_X509_PUBKEY(certificate);
    if (encoded_public_key == NULL)
        goto done;
    int public_key_der_length = i2d_X509_PUBKEY(encoded_public_key, NULL);
    if (public_key_der_length <= 0 || public_key_der_length > 1024 * 1024)
        goto done;
    public_key_der = OPENSSL_malloc((size_t)public_key_der_length);
    if (public_key_der == NULL)
        goto done;
    public_key_der_allocation = (size_t)public_key_der_length;
    unsigned char *public_key_cursor = public_key_der;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    int encoded = i2d_X509_PUBKEY(encoded_public_key, &public_key_cursor);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (encoded != public_key_der_length)
        goto done;
    int hashed = EVP_Digest(public_key_der, (size_t)public_key_der_length, public_key_sha256,
                            &public_key_digest_length, EVP_sha256(), NULL);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (hashed != 1 || public_key_digest_length != 32)
        goto done;
    if (ASN1_TIME_to_tm(X509_get0_notBefore(certificate), &not_before) != 1
        || ASN1_TIME_to_tm(X509_get0_notAfter(certificate), &not_after) != 1)
        goto done;
    time_t start = timegm(&not_before);
    time_t end = timegm(&not_after);
    if (start > end)
        goto done;
    *not_before_unix = (int64_t)start;
    *not_after_unix = (int64_t)end;
    result = BSTORE_P12_OK;

done:
    if (result != BSTORE_P12_OK) {
        memset(certificate_sha256, 0, 32);
        memset(public_key_sha256, 0, 32);
        *not_before_unix = 0;
        *not_after_unix = 0;
        *key_bits = 0;
        *is_rsa = 0;
    }
    OPENSSL_clear_free(public_key_der, public_key_der_allocation);
    EVP_PKEY_free(public_key);
    X509_free(certificate);
    return result;
}

int bystore_certificate_issues(
    const uint8_t *issuer_der, size_t issuer_length,
    const uint8_t *child_der, size_t child_length,
    int *issues, BStorePKCS12Check check, void *check_context
)
{
    X509 *issuer = NULL;
    X509 *child = NULL;
    int result = BSTORE_P12_INVALID;
    if (issues == NULL)
        return BSTORE_P12_INVALID;
    *issues = 0;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    issuer = bystore_decode_certificate(issuer_der, issuer_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (issuer == NULL)
        goto done;
    child = bystore_decode_certificate(child_der, child_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (child == NULL)
        goto done;
    *issues = X509_check_issued(issuer, child) == X509_V_OK;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    result = BSTORE_P12_OK;
done:
    X509_free(issuer);
    X509_free(child);
    return result;
}

int bystore_p12_export(
    const uint8_t *private_key_der, size_t private_key_length,
    const uint8_t *leaf_certificate_der, size_t leaf_certificate_length,
    const uint8_t *chain_frame, size_t chain_frame_length,
    const uint8_t *password, size_t password_length,
    BStorePKCS12Check check, void *check_context,
    uint8_t **container, size_t *container_length
)
{
    OSSL_LIB_CTX *libctx = NULL;
    OSSL_PROVIDER *provider = NULL;
    PKCS8_PRIV_KEY_INFO *key_info = NULL;
    EVP_PKEY *private_key = NULL;
    X509 *leaf = NULL;
    X509 *certificate = NULL;
    EVP_PKEY *certificate_key = NULL;
    X509_SIG *encrypted_key = NULL;
    PKCS12_SAFEBAG *key_bag = NULL;
    PKCS12_SAFEBAG *leaf_bag = NULL;
    STACK_OF(PKCS12_SAFEBAG) *bags = NULL;
    STACK_OF(PKCS7) *safes = NULL;
    PKCS7 *safe = NULL;
    PKCS12 *p12 = NULL;
    unsigned char key_salt[BSTORE_P12_KEY_SALT_LENGTH];
    unsigned char mac_salt[BSTORE_P12_MAC_SALT_LENGTH];
    unsigned char key_identifier[EVP_MAX_MD_SIZE];
    unsigned int key_identifier_length = 0;
    unsigned char *output = NULL;
    int output_length = 0;
    int result = BSTORE_P12_CRYPTO_FAILURE;

    memset(key_salt, 0, sizeof(key_salt));
    memset(mac_salt, 0, sizeof(mac_salt));
    memset(key_identifier, 0, sizeof(key_identifier));
    if (container == NULL || container_length == NULL)
        return BSTORE_P12_INVALID;
    *container = NULL;
    *container_length = 0;
    if (!bystore_input_valid(leaf_certificate_der, leaf_certificate_length, 1024U * 1024U, 0)
        || !bystore_input_valid(chain_frame, chain_frame_length, BSTORE_P12_MAX_BYTES, 1)
        || !bystore_password_valid(password, password_length) || password_length == 0
        || password_length > INT_MAX)
        return BSTORE_P12_INVALID;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);

    libctx = OSSL_LIB_CTX_new();
    if (libctx == NULL)
        goto done;
    provider = OSSL_PROVIDER_load(libctx, "default");
    if (provider == NULL)
        goto done;

    result = bystore_read_private_key(private_key_der, private_key_length, &key_info, &private_key,
                                      &(unsigned int){0}, &(int){0}, check, check_context);
    if (result != BSTORE_P12_OK)
        goto done;
    /* Successful key validation is not successful export. */
    result = BSTORE_P12_CRYPTO_FAILURE;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    leaf = bystore_decode_certificate(leaf_certificate_der, leaf_certificate_length);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (leaf == NULL)
        goto invalid;
    certificate_key = X509_get_pubkey(leaf);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (certificate_key == NULL)
        goto invalid;
    int matches = EVP_PKEY_eq(private_key, certificate_key);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (matches != 1)
        goto invalid;

    int random_ok = RAND_bytes_ex(libctx, key_salt, sizeof(key_salt), 0);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (random_ok <= 0)
        goto done;
    random_ok = RAND_bytes_ex(libctx, mac_salt, sizeof(mac_salt), 0);
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (random_ok <= 0)
        goto done;
    encrypted_key = PKCS8_encrypt_ex(
        NID_hmacWithSHA256, EVP_aes_256_cbc(), (const char *)password, (int)password_length,
        key_salt, sizeof(key_salt), BSTORE_P12_EXPORT_ITERATIONS, key_info,
        libctx, "provider=default"
    );
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (encrypted_key == NULL)
        goto done;
    key_bag = PKCS12_SAFEBAG_create0_pkcs8(encrypted_key);
    if (key_bag == NULL)
        goto done;
    encrypted_key = NULL;
    if (X509_pubkey_digest(leaf, EVP_sha256(), key_identifier, &key_identifier_length) != 1
        || key_identifier_length == 0
        || PKCS12_add_localkeyid(key_bag, key_identifier, (int)key_identifier_length) != 1)
        goto done;

    bags = sk_PKCS12_SAFEBAG_new_null();
    if (bags == NULL || sk_PKCS12_SAFEBAG_push(bags, key_bag) == 0)
        goto done;
    key_bag = NULL;
    leaf_bag = PKCS12_add_cert(&bags, leaf);
    if (leaf_bag == NULL
        || PKCS12_add_localkeyid(leaf_bag, key_identifier, (int)key_identifier_length) != 1)
        goto done;

    if (chain_frame_length != 0) {
        const uint8_t *cursor = chain_frame;
        size_t remaining = chain_frame_length;
        if (remaining < 4)
            goto invalid;
        uint32_t count = ((uint32_t)cursor[0] << 24) | ((uint32_t)cursor[1] << 16)
            | ((uint32_t)cursor[2] << 8) | (uint32_t)cursor[3];
        cursor += 4;
        remaining -= 4;
        if (count > 8)
            goto invalid;
        for (uint32_t index = 0; index < count; index++) {
            BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
            if (remaining < 4)
                goto invalid;
            uint32_t length = ((uint32_t)cursor[0] << 24) | ((uint32_t)cursor[1] << 16)
                | ((uint32_t)cursor[2] << 8) | (uint32_t)cursor[3];
            cursor += 4;
            remaining -= 4;
            if (length == 0 || length > 1024U * 1024U || length > remaining)
                goto invalid;
            certificate = bystore_decode_certificate(cursor, length);
            BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
            if (certificate == NULL)
                goto invalid;
            if (EVP_PKEY_eq(private_key, X509_get0_pubkey(certificate)) == 1) {
                X509_free(certificate);
                certificate = NULL;
                goto invalid;
            }
            if (PKCS12_add_cert(&bags, certificate) == NULL)
                goto done;
            X509_free(certificate);
            certificate = NULL;
            cursor += length;
            remaining -= length;
        }
        if (remaining != 0)
            goto invalid;
    }

    safe = PKCS12_pack_p7data(bags);
    if (safe == NULL)
        goto done;
    safes = sk_PKCS7_new_null();
    if (safes == NULL || sk_PKCS7_push(safes, safe) == 0)
        goto done;
    safe = NULL;
    p12 = PKCS12_add_safes_ex(safes, NID_pkcs7_data, libctx, "provider=default");
    if (p12 == NULL)
        goto done;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    int mac_ok = PKCS12_set_mac(p12, (const char *)password, (int)password_length,
                                mac_salt, sizeof(mac_salt), BSTORE_P12_EXPORT_ITERATIONS, EVP_sha256());
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    if (mac_ok != 1)
        goto done;
    int encoded_length = i2d_PKCS12(p12, NULL);
    if (encoded_length <= 0 || (size_t)encoded_length > BSTORE_P12_MAX_BYTES)
        goto invalid;
    output = OPENSSL_malloc((size_t)encoded_length);
    if (output == NULL)
        goto done;
    output_length = encoded_length;
    unsigned char *out_cursor = output;
    if (i2d_PKCS12(p12, &out_cursor) != encoded_length)
        goto done;
    output_length = encoded_length;
    BSTORE_FENCE_OR_GOTO(check, check_context, result, done);
    *container = output;
    *container_length = (size_t)output_length;
    output = NULL;
    result = BSTORE_P12_OK;
    goto done;

invalid:
    result = BSTORE_P12_INVALID;
done:
    if (output != NULL)
        OPENSSL_clear_free(output, output_length > 0 ? (size_t)output_length : 0);
    PKCS12_free(p12);
    sk_PKCS7_pop_free(safes, PKCS7_free);
    PKCS7_free(safe);
    sk_PKCS12_SAFEBAG_pop_free(bags, PKCS12_SAFEBAG_free);
    PKCS12_SAFEBAG_free(key_bag);
    X509_SIG_free(encrypted_key);
    X509_free(certificate);
    X509_free(leaf);
    EVP_PKEY_free(certificate_key);
    EVP_PKEY_free(private_key);
    bystore_clear_pkcs8_private_key(key_info);
    PKCS8_PRIV_KEY_INFO_free(key_info);
    OSSL_PROVIDER_unload(provider);
    OSSL_LIB_CTX_free(libctx);
    OPENSSL_cleanse(key_salt, sizeof(key_salt));
    OPENSSL_cleanse(mac_salt, sizeof(mac_salt));
    OPENSSL_cleanse(key_identifier, sizeof(key_identifier));
    return result;
}

void bystore_p12_clear_free(void *memory, size_t length)
{
    if (memory != NULL)
        OPENSSL_clear_free(memory, length);
}

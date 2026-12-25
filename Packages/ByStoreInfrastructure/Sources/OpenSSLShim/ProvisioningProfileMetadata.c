#include "ProvisioningProfileMetadata.h"

#include <openssl/cms.h>
#include <openssl/err.h>
#include <openssl/objects.h>
#include <string.h>

int bystore_profile_cms_plist(
    const uint8_t *input, size_t input_length,
    uint8_t *output, size_t output_capacity, size_t *written
) {
    if (written == NULL) {
        return 0;
    }
    *written = 0;
    if (input == NULL || output == NULL || input_length == 0 || input_length > 1024 * 1024) {
        return 0;
    }

    ERR_clear_error();
    const unsigned char *cursor = input;
    CMS_ContentInfo *container = d2i_CMS_ContentInfo(NULL, &cursor, (long)input_length);
    int status = 0;
    if (container != NULL && cursor == input + input_length
        && OBJ_obj2nid(CMS_get0_type(container)) == NID_pkcs7_signed
        && OBJ_obj2nid(CMS_get0_eContentType(container)) == NID_pkcs7_data) {
        ASN1_OCTET_STRING **content = CMS_get0_content(container);
        if (content != NULL && *content != NULL) {
            int length = ASN1_STRING_length(*content);
            const unsigned char *bytes = ASN1_STRING_get0_data(*content);
            if (length > 0 && (size_t)length <= output_capacity && bytes != NULL) {
                memcpy(output, bytes, (size_t)length);
                *written = (size_t)length;
                status = 1;
            }
        }
    }

    CMS_ContentInfo_free(container);
    ERR_clear_error();
    return status;
}

//
//  rppairing_file.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//  byStore adaptation: validate canonical record bytes and Ed25519 key correspondence.
//

#include "rppairing/rppairing_file.h"
#include "rppairing_crypto.h"
#include <cstring>
#include <string>
#include <vector>
#include <new>
#include <sstream>
#include <cstdlib>
#include <algorithm>
#include <cctype>
#include <openssl/crypto.h>

using namespace rppairing;

static bool valid_identity_identifier(const std::string& identifier) {
    if (identifier.empty() || identifier.size() > 63) return false;
    for (unsigned char c : identifier) {
        if (c < 0x21 || c > 0x7e || c == '<' || c == '>') return false;
    }
    return true;
}

static bool decode_canonical_key(const std::string& encoded, std::vector<uint8_t>& decoded) {
    if (encoded.empty() || encoded.size() != 44 || encoded.back() != '=') return false;
    for (size_t i = 0; i < encoded.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(encoded[i]);
        const bool alphabet = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                              (c >= '0' && c <= '9') || c == '+' || c == '/';
        if (i < encoded.size() - 1 && !alphabet) return false;
        if (i == encoded.size() - 1 && c != '=') return false;
    }
    return Crypto::base64_decode(encoded, decoded) && decoded.size() == 32 &&
           Crypto::base64_encode(decoded.data(), decoded.size()) == encoded;
}

static bool key_occurs_exactly_once(const std::string& xml, const std::string& key) {
    const std::string marker = "<key>" + key + "</key>";
    const size_t first = xml.find(marker);
    return first != std::string::npos && xml.find(marker, first + marker.size()) == std::string::npos;
}

static bool identity_key_pair_matches(const uint8_t private_key[32], const uint8_t public_key[32]) {
    static const uint8_t challenge[] = "byStore-RPPairing-identity-check-v1";
    uint8_t signature[64] = {};
    return Crypto::ed25519_sign(private_key, challenge, sizeof(challenge) - 1, signature) &&
           Crypto::ed25519_verify(public_key, challenge, sizeof(challenge) - 1, signature);
}

static std::string extract_tag_content(const std::string& xml, const std::string& key) {
    size_t key_pos = xml.find("<key>" + key + "</key>");
    if (key_pos == std::string::npos) return "";
    const size_t value_start = key_pos + key.size() + 11;
    const size_t next_key = xml.find("<key>", value_start);
    const size_t limit = next_key == std::string::npos ? xml.size() : next_key;
    const bool wants_string = key == "identifier";
    const std::string open = wants_string ? "<string>" : "<data>";
    const std::string close = wants_string ? "</string>" : "</data>";
    const std::string other_open = wants_string ? "<data>" : "<string>";
    size_t start_tag = value_start;
    while (start_tag < limit && std::isspace(static_cast<unsigned char>(xml[start_tag]))) ++start_tag;
    if (start_tag >= limit || xml.compare(start_tag, open.size(), open) != 0 ||
        xml.find(other_open, start_tag) < limit) return "";
    const size_t content_start = start_tag + open.size();
    const size_t end_tag = xml.find(close, content_start);
    if (end_tag == std::string::npos || end_tag >= limit || xml.find(open, content_start) < limit) return "";
    std::string raw = xml.substr(content_start, end_tag - content_start);
    if (wants_string) return raw;

    std::string clean;
    for (char character : raw) {
        if (!std::isspace(static_cast<unsigned char>(character))) clean += character;
    }
    return clean;
}

extern "C" {

rppairing_error_t rppairing_identity_generate(const char *hostname, rppairing_identity_t *identity) try {
    if (!identity) return RPPAIRING_E_INVALID_ARG;
    std::memset(identity, 0, sizeof(*identity));
    if (hostname && strnlen(hostname, 256) >= 256) return RPPAIRING_E_INVALID_ARG;

    if (!Crypto::ed25519_keypair(identity->private_key, identity->public_key)) {
        OPENSSL_cleanse(identity, sizeof(*identity));
        return RPPAIRING_E_CRYPTO_ERROR;
    }

    std::string host = (hostname && hostname[0] != '\0') ? hostname : "RPPairing-Host";
    std::string uuid = Crypto::uuidv3_dns(host);
    std::strncpy(identity->identifier, uuid.c_str(), sizeof(identity->identifier) - 1);

    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) {
    if (identity) OPENSSL_cleanse(identity, sizeof(*identity));
    return RPPAIRING_E_UNAVAILABLE;
} catch (...) {
    if (identity) OPENSSL_cleanse(identity, sizeof(*identity));
    return RPPAIRING_E_UNKNOWN_ERROR;
}

rppairing_error_t rppairing_identity_validate(const rppairing_identity_t *identity) try {
    if (!identity) return RPPAIRING_E_INVALID_ARG;
    const void *terminator = std::memchr(identity->identifier, '\0', sizeof(identity->identifier));
    if (!terminator) return RPPAIRING_E_INVALID_ARG;
    const size_t identifier_length = static_cast<const char*>(terminator) - identity->identifier;
    if (identifier_length == 0 || identifier_length > 63) return RPPAIRING_E_INVALID_ARG;
    for (size_t index = identifier_length + 1; index < sizeof(identity->identifier); ++index) {
        if (identity->identifier[index] != '\0') return RPPAIRING_E_INVALID_ARG;
    }
    const std::string identifier(identity->identifier, identifier_length);
    if (!valid_identity_identifier(identifier) ||
        !identity_key_pair_matches(identity->private_key, identity->public_key)) {
        return RPPAIRING_E_INVALID_ARG;
    }
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) {
    return RPPAIRING_E_UNAVAILABLE;
} catch (...) {
    return RPPAIRING_E_UNKNOWN_ERROR;
}

rppairing_error_t rppairing_identity_from_plist(const char *plist_xml, size_t len, rppairing_identity_t *identity) try {
    if (!plist_xml || len == 0 || len > 64 * 1024 || !identity) return RPPAIRING_E_INVALID_ARG;

    std::string xml(plist_xml, len);
    if (!key_occurs_exactly_once(xml, "public_key") ||
        !key_occurs_exactly_once(xml, "private_key") ||
        !key_occurs_exactly_once(xml, "identifier")) return RPPAIRING_E_INVALID_ARG;

    std::string pub_b64 = extract_tag_content(xml, "public_key");
    std::string priv_b64 = extract_tag_content(xml, "private_key");
    std::string id_str = extract_tag_content(xml, "identifier");

    std::vector<uint8_t> pub_vec, priv_vec;
    rppairing_identity_t candidate = {};
    if (!decode_canonical_key(pub_b64, pub_vec) || !decode_canonical_key(priv_b64, priv_vec) ||
        !valid_identity_identifier(id_str)) {
        return RPPAIRING_E_INVALID_ARG;
    }

    std::memcpy(candidate.public_key, pub_vec.data(), 32);
    std::memcpy(candidate.private_key, priv_vec.data(), 32);
    std::memcpy(candidate.identifier, id_str.data(), id_str.size());
    candidate.identifier[id_str.size()] = '\0';
    if (rppairing_identity_validate(&candidate) != RPPAIRING_E_SUCCESS) return RPPAIRING_E_INVALID_ARG;
    *identity = candidate;

    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) {
    return RPPAIRING_E_UNAVAILABLE;
} catch (...) {
    return RPPAIRING_E_UNKNOWN_ERROR;
}

rppairing_error_t rppairing_identity_to_plist(const rppairing_identity_t *identity, char **plist_xml, size_t *out_len) try {
    if (plist_xml) *plist_xml = nullptr;
    if (out_len) *out_len = 0;
    if (!identity || !plist_xml || rppairing_identity_validate(identity) != RPPAIRING_E_SUCCESS) return RPPAIRING_E_INVALID_ARG;

    std::string pub_b64 = Crypto::base64_encode(identity->public_key, 32);
    std::string priv_b64 = Crypto::base64_encode(identity->private_key, 32);

    std::ostringstream oss;
    oss << "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";
    oss << "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n";
    oss << "<plist version=\"1.0\">\n";
    oss << "<dict>\n";
    oss << "\t<key>public_key</key>\n";
    oss << "\t<data>" << pub_b64 << "</data>\n";
    oss << "\t<key>private_key</key>\n";
    oss << "\t<data>" << priv_b64 << "</data>\n";
    oss << "\t<key>identifier</key>\n";
    oss << "\t<string>" << identity->identifier << "</string>\n";
    oss << "</dict>\n";
    oss << "</plist>\n";

    std::string str = oss.str();
    char *buf = static_cast<char*>(std::malloc(str.size() + 1));
    if (!buf) return RPPAIRING_E_UNAVAILABLE;

    std::memcpy(buf, str.c_str(), str.size() + 1);
    *plist_xml = buf;
    if (out_len) {
        *out_len = str.size();
    }

    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) {
    if (plist_xml) *plist_xml = nullptr;
    if (out_len) *out_len = 0;
    return RPPAIRING_E_UNAVAILABLE;
} catch (...) {
    if (plist_xml) *plist_xml = nullptr;
    if (out_len) *out_len = 0;
    return RPPAIRING_E_UNKNOWN_ERROR;
}

void rppairing_plist_free(char *plist_xml) try {
    if (plist_xml) {
        std::free(plist_xml);
    }
} catch (...) { return; }

} // extern "C"

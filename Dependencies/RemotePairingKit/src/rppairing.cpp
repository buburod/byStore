//
//  rppairing.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//  byStore adaptation: bind pairing to an operation context and authenticate peer states.
//

#include "rppairing_rsd.h"
#include "rppairing/rppairing.h"
#include "rppairing_crypto.h"
#include "rppairing_tlv8.h"
#include "rppairing_opack.h"
#include "rppairing_transport.h"
#include "rppairing_srp.h"
#include "rppairing_cdtunnel.h"
#include <iostream>
#include <sstream>
#include <cstring>
#include <array>
#include <algorithm>
#include <chrono>
#include <ctime>
#include <limits>
#include <set>
#include <string>
#include <utility>
#include <new>
#include <memory>
#include <atomic>
#include <charconv>
#include <stdexcept>
#include <openssl/crypto.h>
#include <openssl/sha.h>

using namespace rppairing;

static std::atomic<int> g_debug_level{0};

#if defined(RPPAIRING_TESTING)
static std::atomic<int> g_test_abi_exception{0};
extern "C" void rppairing_test_throw_next_abi_exception(int kind) {
    g_test_abi_exception.store(kind);
}
static void maybe_throw_test_abi_exception() {
    const int kind = g_test_abi_exception.exchange(0);
    if (kind == 1) throw std::bad_alloc();
    if (kind == 2) throw std::runtime_error("injected ABI exception");
}
#else
static void maybe_throw_test_abi_exception() {}
#endif

#define LOG_DEBUG(msg) do { if (g_debug_level.load(std::memory_order_relaxed) > 0) std::cout << "[librppairing] " << msg << std::endl; } while(0)

struct rppairing_client_s {
    Transport transport;
    std::string device_host;
    uint16_t port;
    std::string hostname;
    uint64_t sequence_number;
    uint64_t encrypted_sequence_number;
    std::vector<uint8_t> encryption_key;
    std::vector<uint8_t> client_key;
    std::vector<uint8_t> server_key;
    bool is_paired;
    bool has_pairing_context;
    bool has_pairing_result;
    bool pairing_started;
    bool listener_dispatched;
    rppairing_pairing_context_t pairing_context;
    rppairing_pairing_result_t pairing_result;

    rppairing_client_s()
        : port(0), sequence_number(0), encrypted_sequence_number(0), is_paired(false),
          has_pairing_context(false), has_pairing_result(false), pairing_started(false),
          listener_dispatched(false),
          pairing_context{}, pairing_result{} {}
};

struct rppairing_tunnel_s {
    std::shared_ptr<CdTunnel> tunnel;
    rppairing_tunnel_s() : tunnel(std::make_shared<CdTunnel>()) {}
};

namespace {

static uint64_t monotonic_now_ns() {
    struct timespec now = {};
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return std::numeric_limits<uint64_t>::max();
    return static_cast<uint64_t>(now.tv_sec) * 1000000000ULL + static_cast<uint64_t>(now.tv_nsec);
}

static bool bytes_are_zero(const uint8_t *bytes, size_t length) {
    if (!bytes) return true;
    uint8_t aggregate = 0;
    for (size_t index = 0; index < length; ++index) aggregate |= bytes[index];
    return aggregate == 0;
}

static bool identifier_from_buffer(const char *buffer, size_t capacity, std::string& value) {
    if (!buffer) return false;
    const void *terminator = std::memchr(buffer, '\0', capacity);
    if (!terminator) return false;
    const size_t length = static_cast<const char*>(terminator) - buffer;
    if (length == 0 || length > 63) return false;
    for (size_t index = length + 1; index < capacity; ++index) {
        if (buffer[index] != '\0') return false;
    }
    value.assign(buffer, length);
    for (unsigned char character : value) {
        if (character < 0x21 || character > 0x7e || character == '<' || character == '>') return false;
    }
    return true;
}

static bool context_is_valid(const rppairing_pairing_context_t *context) {
    if (!context || bytes_are_zero(context->device_id, sizeof(context->device_id)) ||
        bytes_are_zero(context->operation_id, sizeof(context->operation_id)) ||
        bytes_are_zero(context->attempt_id, sizeof(context->attempt_id)) ||
        context->device_generation == 0 || context->pairing_generation == 0 ||
        context->session_generation == 0 || context->deadline_monotonic_ns <= monotonic_now_ns()) {
        return false;
    }

    std::string expected_identifier;
    if (context->intent == RPPAIRING_INTENT_VERIFY_TRUSTED_PEER) {
        return context->consent == RPPAIRING_CONSENT_NONE &&
               bytes_are_zero(context->consent_id, sizeof(context->consent_id)) &&
               identifier_from_buffer(context->expected_peer_identifier,
                                      sizeof(context->expected_peer_identifier), expected_identifier) &&
               !bytes_are_zero(context->expected_peer_public_key, sizeof(context->expected_peer_public_key));
    }
    if (context->intent == RPPAIRING_INTENT_ENROLL_NEW_PEER) {
        return context->consent == RPPAIRING_CONSENT_FOREGROUND_APPROVED &&
               !bytes_are_zero(context->consent_id, sizeof(context->consent_id)) &&
               bytes_are_zero(reinterpret_cast<const uint8_t*>(context->expected_peer_identifier),
                              sizeof(context->expected_peer_identifier)) &&
               bytes_are_zero(context->expected_peer_public_key, sizeof(context->expected_peer_public_key));
    }
    return false;
}

static void clear_sensitive_vector(std::vector<uint8_t>& value) {
    if (!value.empty()) OPENSSL_cleanse(value.data(), value.size());
    value.clear();
}

static void reset_pairing_output(rppairing_client_s *client) {
    if (!client) return;
    clear_sensitive_vector(client->encryption_key);
    clear_sensitive_vector(client->client_key);
    clear_sensitive_vector(client->server_key);
    client->sequence_number = 0;
    client->encrypted_sequence_number = 0;
    client->is_paired = false;
    client->has_pairing_result = false;
    OPENSSL_cleanse(&client->pairing_result, sizeof(client->pairing_result));
}

static int remaining_timeout_ms(const rppairing_pairing_context_t& context, int maximum_ms) {
    const uint64_t now = monotonic_now_ns();
    if (now >= context.deadline_monotonic_ns) return 0;
    const uint64_t remaining_ns = context.deadline_monotonic_ns - now;
    const uint64_t rounded_ms = remaining_ns / 1000000ULL + (remaining_ns % 1000000ULL != 0 ? 1ULL : 0ULL);
    return static_cast<int>(std::min<uint64_t>(rounded_ms, static_cast<uint64_t>(maximum_ms)));
}

static rppairing_error_t receive_pairing_message(
    rppairing_client_s *client,
    std::string& response,
    int maximum_timeout_ms
) {
    if (!client || !client->has_pairing_context) return RPPAIRING_E_INVALID_ARG;
    const int timeout = remaining_timeout_ms(client->pairing_context, maximum_timeout_ms);
    if (timeout <= 0) return RPPAIRING_E_TIMEOUT;
    const rppairing::ReceiveStatus status = client->transport.recv_message_status(response, timeout);
    if (status == rppairing::ReceiveStatus::timeout ||
        monotonic_now_ns() >= client->pairing_context.deadline_monotonic_ns) return RPPAIRING_E_TIMEOUT;
    if (status == rppairing::ReceiveStatus::disconnected || status == rppairing::ReceiveStatus::ioFailure) {
        return RPPAIRING_E_CONN_FAILED;
    }
    if (status == rppairing::ReceiveStatus::malformedFrame) return RPPAIRING_E_MALFORMED_MESSAGE;
    return RPPAIRING_E_SUCCESS;
}

static bool strict_base64_decode(const std::string& encoded, std::vector<uint8_t>& decoded) {
    if (encoded.empty() || encoded.size() > 8192 || encoded.size() % 4 != 0) return false;
    size_t padding = 0;
    if (encoded.back() == '=') ++padding;
    if (encoded.size() > 1 && encoded[encoded.size() - 2] == '=') ++padding;
    for (size_t index = 0; index < encoded.size(); ++index) {
        const unsigned char character = static_cast<unsigned char>(encoded[index]);
        const bool alphabet = (character >= 'A' && character <= 'Z') ||
                              (character >= 'a' && character <= 'z') ||
                              (character >= '0' && character <= '9') || character == '+' || character == '/';
        if (index < encoded.size() - padding && !alphabet) return false;
        if (index >= encoded.size() - padding && character != '=') return false;
    }
    return Crypto::base64_decode(encoded, decoded) &&
           Crypto::base64_encode(decoded.data(), decoded.size()) == encoded;
}

static bool only_allowed_fields(const std::vector<TlvEntry>& entries, const std::vector<uint8_t>& allowed) {
    for (const TlvEntry& entry : entries) {
        if (std::find(allowed.begin(), allowed.end(), entry.type) == allowed.end()) return false;
    }
    return true;
}

static bool unique_field(
    const std::vector<TlvEntry>& entries,
    uint8_t type,
    size_t exact_length,
    std::vector<uint8_t>& value
) {
    const TlvEntry *found = NULL;
    for (const TlvEntry& entry : entries) {
        if (entry.type != type) continue;
        if (found) return false;
        found = &entry;
    }
    if (!found || (exact_length != std::numeric_limits<size_t>::max() && found->data.size() != exact_length)) return false;
    value = found->data;
    return true;
}

static bool unique_chunked_field(
    const std::vector<TlvEntry>& entries,
    uint8_t type,
    std::vector<uint8_t>& value
) {
    size_t first = entries.size();
    for (size_t index = 0; index < entries.size(); ++index) {
        if (entries[index].type == type) {
            first = index;
            break;
        }
    }
    if (first == entries.size()) return false;
    value.clear();
    bool ended = false;
    for (size_t index = first; index < entries.size(); ++index) {
        if (entries[index].type != type) {
            if (!value.empty()) ended = true;
            continue;
        }
        if (ended || entries[index].data.empty() ||
            (index + 1 < entries.size() && entries[index + 1].type == type && entries[index].data.size() != 255) ||
            value.size() + entries[index].data.size() > 8192) return false;
        value.insert(value.end(), entries[index].data.begin(), entries[index].data.end());
    }
    return !value.empty();
}

static bool unique_identifier(
    const std::vector<TlvEntry>& entries,
    uint8_t type,
    std::string& value
) {
    std::vector<uint8_t> bytes;
    if (!unique_field(entries, type, std::numeric_limits<size_t>::max(), bytes) ||
        bytes.empty() || bytes.size() > 63) return false;
    value.assign(bytes.begin(), bytes.end());
    for (unsigned char character : value) {
        if (character < 0x21 || character > 0x7e || character == '<' || character == '>') return false;
    }
    return true;
}

static bool unique_state(const std::vector<TlvEntry>& entries, uint8_t expected) {
    std::vector<uint8_t> state;
    if (!unique_field(entries, RPPAIRING_TLV_STATE, 1, state) || state[0] != expected ||
        Tlv8::contains(entries, RPPAIRING_TLV_ERROR_RESPONSE)) return false;
    return true;
}

static bool verify_pair_verify_state4(const uint8_t *bytes, size_t length) {
    if (!bytes || length == 0) return false;
    std::vector<TlvEntry> entries;
    return Tlv8::deserialize(bytes, length, entries) &&
           only_allowed_fields(entries, {RPPAIRING_TLV_STATE}) && unique_state(entries, 0x04);
}

static bool parse_pair_setup_state4(
    const uint8_t *bytes,
    size_t length,
    std::vector<uint8_t>& server_proof
) {
    if (!bytes || length == 0) return false;
    std::vector<TlvEntry> entries;
    return Tlv8::deserialize(bytes, length, entries) &&
           only_allowed_fields(entries, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_PROOF}) &&
           unique_state(entries, 0x04) && unique_field(entries, RPPAIRING_TLV_PROOF, 64, server_proof);
}

static bool verify_pair_verify_state2(
    const uint8_t *shared_secret,
    const uint8_t host_ephemeral_public[32],
    const uint8_t peer_ephemeral_public[32],
    const std::string& expected_identifier,
    const uint8_t expected_public_key[32],
    const uint8_t *outer_bytes,
    size_t outer_length
) {
    if (!shared_secret || !host_ephemeral_public || !peer_ephemeral_public || !outer_bytes || outer_length == 0) return false;
    std::vector<TlvEntry> outer;
    if (!Tlv8::deserialize(outer_bytes, outer_length, outer) ||
        !only_allowed_fields(outer, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_PUBLIC_KEY, RPPAIRING_TLV_ENCRYPTED_DATA}) ||
        !unique_state(outer, 0x02)) return false;
    std::vector<uint8_t> received_peer_key, encrypted_proof;
    if (!unique_field(outer, RPPAIRING_TLV_PUBLIC_KEY, 32, received_peer_key) ||
        CRYPTO_memcmp(received_peer_key.data(), peer_ephemeral_public, 32) != 0 ||
        !unique_chunked_field(outer, RPPAIRING_TLV_ENCRYPTED_DATA, encrypted_proof) ||
        encrypted_proof.size() < 16) return false;

    uint8_t verify_key[32] = {};
    const char salt[] = "Pair-Verify-Encrypt-Salt";
    const char info[] = "Pair-Verify-Encrypt-Info";
    if (!Crypto::hkdf_sha512(reinterpret_cast<const uint8_t*>(salt), sizeof(salt) - 1,
                             shared_secret, 32, info, sizeof(info) - 1, verify_key, sizeof(verify_key))) return false;
    uint8_t nonce[12] = {0, 0, 0, 0, 'P', 'V', '-', 'M', 's', 'g', '0', '2'};
    std::vector<uint8_t> plaintext;
    const bool decrypted = Crypto::chacha20_poly1305_decrypt(
        verify_key, nonce, NULL, 0, encrypted_proof.data(), encrypted_proof.size(), plaintext
    );
    OPENSSL_cleanse(verify_key, sizeof(verify_key));
    if (!decrypted) return false;

    std::vector<TlvEntry> inner;
    std::string peer_identifier;
    std::vector<uint8_t> signature;
    const bool fields_valid = Tlv8::deserialize(plaintext.data(), plaintext.size(), inner) &&
        only_allowed_fields(inner, {RPPAIRING_TLV_IDENTIFIER, RPPAIRING_TLV_SIGNATURE}) &&
        unique_identifier(inner, RPPAIRING_TLV_IDENTIFIER, peer_identifier) &&
        unique_field(inner, RPPAIRING_TLV_SIGNATURE, 64, signature) && peer_identifier == expected_identifier;
    OPENSSL_cleanse(plaintext.data(), plaintext.size());
    if (!fields_valid) return false;

    std::vector<uint8_t> signed_message;
    signed_message.insert(signed_message.end(), peer_ephemeral_public, peer_ephemeral_public + 32);
    signed_message.insert(signed_message.end(), peer_identifier.begin(), peer_identifier.end());
    signed_message.insert(signed_message.end(), host_ephemeral_public, host_ephemeral_public + 32);
    return Crypto::ed25519_verify(expected_public_key, signed_message.data(), signed_message.size(), signature.data());
}

static bool verify_pair_setup_state6(
    const uint8_t *session_key,
    size_t session_key_length,
    const uint8_t *outer_bytes,
    size_t outer_length,
    std::string& peer_identifier,
    std::array<uint8_t, 32>& peer_public_key
) {
    if (!session_key || session_key_length == 0 || !outer_bytes || outer_length == 0) return false;
    std::vector<TlvEntry> outer;
    if (!Tlv8::deserialize(outer_bytes, outer_length, outer) ||
        !only_allowed_fields(outer, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_ENCRYPTED_DATA}) ||
        !unique_state(outer, 0x06)) return false;
    std::vector<uint8_t> encrypted;
    if (!unique_chunked_field(outer, RPPAIRING_TLV_ENCRYPTED_DATA, encrypted) || encrypted.size() < 16) return false;

    uint8_t setup_key[32] = {};
    const char salt[] = "Pair-Setup-Encrypt-Salt";
    const char info[] = "Pair-Setup-Encrypt-Info";
    if (!Crypto::hkdf_sha512(reinterpret_cast<const uint8_t*>(salt), sizeof(salt) - 1,
                             session_key, session_key_length, info, sizeof(info) - 1, setup_key, sizeof(setup_key))) return false;
    uint8_t nonce[12] = {0, 0, 0, 0, 'P', 'S', '-', 'M', 's', 'g', '0', '6'};
    std::vector<uint8_t> plaintext;
    const bool decrypted = Crypto::chacha20_poly1305_decrypt(
        setup_key, nonce, NULL, 0, encrypted.data(), encrypted.size(), plaintext
    );
    OPENSSL_cleanse(setup_key, sizeof(setup_key));
    if (!decrypted) return false;

    std::vector<TlvEntry> inner;
    std::vector<uint8_t> public_key, signature, info_field;
    const bool fields_valid = Tlv8::deserialize(plaintext.data(), plaintext.size(), inner) &&
        only_allowed_fields(inner, {RPPAIRING_TLV_IDENTIFIER, RPPAIRING_TLV_PUBLIC_KEY,
                                    RPPAIRING_TLV_SIGNATURE, RPPAIRING_TLV_INFO}) &&
        unique_identifier(inner, RPPAIRING_TLV_IDENTIFIER, peer_identifier) &&
        unique_field(inner, RPPAIRING_TLV_PUBLIC_KEY, 32, public_key) &&
        unique_field(inner, RPPAIRING_TLV_SIGNATURE, 64, signature) &&
        unique_chunked_field(inner, RPPAIRING_TLV_INFO, info_field) &&
        !info_field.empty() && info_field.size() <= 4096;
    if (!fields_valid) {
        OPENSSL_cleanse(plaintext.data(), plaintext.size());
        return false;
    }

    uint8_t accessory_x[32] = {};
    const char accessory_salt[] = "Pair-Setup-Accessory-Sign-Salt";
    const char accessory_info[] = "Pair-Setup-Accessory-Sign-Info";
    const bool derived = Crypto::hkdf_sha512(
        reinterpret_cast<const uint8_t*>(accessory_salt), sizeof(accessory_salt) - 1,
        session_key, session_key_length, accessory_info, sizeof(accessory_info) - 1,
        accessory_x, sizeof(accessory_x)
    );
    std::vector<uint8_t> signed_message;
    signed_message.insert(signed_message.end(), accessory_x, accessory_x + sizeof(accessory_x));
    signed_message.insert(signed_message.end(), peer_identifier.begin(), peer_identifier.end());
    signed_message.insert(signed_message.end(), public_key.begin(), public_key.end());
    OPENSSL_cleanse(accessory_x, sizeof(accessory_x));
    OPENSSL_cleanse(plaintext.data(), plaintext.size());
    if (!derived || !Crypto::ed25519_verify(public_key.data(), signed_message.data(), signed_message.size(), signature.data())) return false;
    std::copy(public_key.begin(), public_key.end(), peer_public_key.begin());
    return true;
}

static void publish_pairing_result(
    rppairing_client_s *client,
    const std::string& peer_identifier,
    const uint8_t peer_public_key[32]
) {
    client->pairing_result = {};
    client->pairing_result.context = client->pairing_context;
    std::memcpy(client->pairing_result.peer_identifier, peer_identifier.data(), peer_identifier.size());
    client->pairing_result.peer_identifier[peer_identifier.size()] = '\0';
    std::memcpy(client->pairing_result.peer_public_key, peer_public_key, 32);
    SHA256(peer_public_key, 32, client->pairing_result.peer_key_fingerprint_sha256);
    client->pairing_result.peer_key_authenticated = true;
    // No authenticated transport-to-device binding is available in this RPK
    // API. The M10 owner must supply and validate that evidence separately.
    client->pairing_result.device_binding_qualified = false;
    client->has_pairing_result = true;
}

} // namespace

static bool derive_main_ciphers(rppairing_client_s* client) {
    client->client_key.resize(32);
    client->server_key.resize(32);

    const bool client_derived = Crypto::hkdf_sha512(
        NULL, 0,
        client->encryption_key.data(), client->encryption_key.size(),
        "ClientEncrypt-main", 18,
        client->client_key.data(), 32
    );

    const bool server_derived = Crypto::hkdf_sha512(
        NULL, 0,
        client->encryption_key.data(), client->encryption_key.size(),
        "ServerEncrypt-main", 18,
        client->server_key.data(), 32
    );
    if (!client_derived || !server_derived) {
        if (!client->client_key.empty()) OPENSSL_cleanse(client->client_key.data(), client->client_key.size());
        if (!client->server_key.empty()) OPENSSL_cleanse(client->server_key.data(), client->server_key.size());
        client->client_key.clear();
        client->server_key.clear();
        return false;
    }
    return true;
}

static std::string wrap_plain_message(rppairing_client_s* client, const std::string& inner_json) {
    uint64_t seq = client->sequence_number++;
    std::ostringstream oss;
    oss << "{\"message\":{\"plain\":{\"_0\":" << inner_json << "}},\"originatedBy\":\"host\",\"sequenceNumber\":" << seq << "}";
    return oss.str();
}

namespace {

// Pairing JSON is deliberately parsed here rather than searched for substrings.
// The transport frame is u16-sized; the parser also bounds nesting, members,
// tokens and decoded strings before building its small synthetic tree.
struct PairingJsonValue {
    enum class Kind { nullValue, boolean, number, string, array, object } kind = Kind::nullValue;
    bool boolean_value = false;
    std::string string_value;
    std::string number_value;
    std::vector<PairingJsonValue> array_values;
    std::vector<std::pair<std::string, PairingJsonValue>> object_values;
};

class PairingJsonParser {
public:
    explicit PairingJsonParser(const std::string& input) : input_(input) {}

    bool parse(PairingJsonValue& value) {
        if (input_.empty() || input_.size() > 65535) return false;
        skip_space();
        if (!parse_value(value, 0)) return false;
        skip_space();
        return offset_ == input_.size();
    }

private:
    static constexpr size_t kMaximumDepth = 16;
    static constexpr size_t kMaximumTokens = 512;
    static constexpr size_t kMaximumMembers = 128;
    static constexpr size_t kMaximumStringBytes = 8192;

    const std::string& input_;
    size_t offset_ = 0;
    size_t tokens_ = 0;

    void skip_space() {
        while (offset_ < input_.size() && (input_[offset_] == ' ' || input_[offset_] == '\t' ||
               input_[offset_] == '\r' || input_[offset_] == '\n')) ++offset_;
    }

    static void append_utf8(uint32_t codepoint, std::string& output) {
        if (codepoint <= 0x7f) {
            output.push_back(static_cast<char>(codepoint));
        } else if (codepoint <= 0x7ff) {
            output.push_back(static_cast<char>(0xc0 | (codepoint >> 6)));
            output.push_back(static_cast<char>(0x80 | (codepoint & 0x3f)));
        } else if (codepoint <= 0xffff) {
            output.push_back(static_cast<char>(0xe0 | (codepoint >> 12)));
            output.push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3f)));
            output.push_back(static_cast<char>(0x80 | (codepoint & 0x3f)));
        } else {
            output.push_back(static_cast<char>(0xf0 | (codepoint >> 18)));
            output.push_back(static_cast<char>(0x80 | ((codepoint >> 12) & 0x3f)));
            output.push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3f)));
            output.push_back(static_cast<char>(0x80 | (codepoint & 0x3f)));
        }
    }

    bool parse_hex_quad(uint32_t& value) {
        if (input_.size() - offset_ < 4) return false;
        value = 0;
        for (size_t index = 0; index < 4; ++index) {
            const unsigned char c = static_cast<unsigned char>(input_[offset_++]);
            value <<= 4;
            if (c >= '0' && c <= '9') value |= c - '0';
            else if (c >= 'a' && c <= 'f') value |= c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') value |= c - 'A' + 10;
            else return false;
        }
        return true;
    }

    bool parse_string(std::string& output) {
        if (offset_ >= input_.size() || input_[offset_++] != '"') return false;
        output.clear();
        while (offset_ < input_.size()) {
            const unsigned char c = static_cast<unsigned char>(input_[offset_++]);
            if (c == '"') return output.size() <= kMaximumStringBytes;
            if (c < 0x20) return false;
            if (c == '\\') {
                if (offset_ >= input_.size()) return false;
                const char escaped = input_[offset_++];
                switch (escaped) {
                    case '"': output.push_back('"'); break;
                    case '\\': output.push_back('\\'); break;
                    case '/': output.push_back('/'); break;
                    case 'b': output.push_back('\b'); break;
                    case 'f': output.push_back('\f'); break;
                    case 'n': output.push_back('\n'); break;
                    case 'r': output.push_back('\r'); break;
                    case 't': output.push_back('\t'); break;
                    case 'u': {
                        uint32_t codepoint = 0;
                        if (!parse_hex_quad(codepoint)) return false;
                        if (codepoint >= 0xd800 && codepoint <= 0xdbff) {
                            if (input_.size() - offset_ < 6 || input_[offset_] != '\\' || input_[offset_ + 1] != 'u') return false;
                            offset_ += 2;
                            uint32_t low = 0;
                            if (!parse_hex_quad(low) || low < 0xdc00 || low > 0xdfff) return false;
                            codepoint = 0x10000 + ((codepoint - 0xd800) << 10) + (low - 0xdc00);
                        } else if (codepoint >= 0xdc00 && codepoint <= 0xdfff) {
                            return false;
                        }
                        append_utf8(codepoint, output);
                        break;
                    }
                    default: return false;
                }
            } else if (c < 0x80) {
                output.push_back(static_cast<char>(c));
            } else {
                size_t continuation_count = 0;
                uint32_t codepoint = 0;
                if (c >= 0xc2 && c <= 0xdf) { continuation_count = 1; codepoint = c & 0x1f; }
                else if (c >= 0xe0 && c <= 0xef) { continuation_count = 2; codepoint = c & 0x0f; }
                else if (c >= 0xf0 && c <= 0xf4) { continuation_count = 3; codepoint = c & 0x07; }
                else return false;
                if (input_.size() - offset_ < continuation_count) return false;
                const size_t first_continuation_offset = offset_;
                for (size_t index = 0; index < continuation_count; ++index) {
                    const unsigned char continuation = static_cast<unsigned char>(input_[offset_++]);
                    if ((continuation & 0xc0) != 0x80) return false;
                    codepoint = (codepoint << 6) | (continuation & 0x3f);
                }
                if ((continuation_count == 2 && codepoint < 0x800) ||
                    (continuation_count == 3 && codepoint < 0x10000) ||
                    (codepoint >= 0xd800 && codepoint <= 0xdfff) || codepoint > 0x10ffff) return false;
                if (c == 0xe0 && static_cast<unsigned char>(input_[first_continuation_offset]) < 0xa0) return false;
                if (c == 0xed && static_cast<unsigned char>(input_[first_continuation_offset]) >= 0xa0) return false;
                if (c == 0xf0 && static_cast<unsigned char>(input_[first_continuation_offset]) < 0x90) return false;
                if (c == 0xf4 && static_cast<unsigned char>(input_[first_continuation_offset]) >= 0x90) return false;
                output.append(input_, offset_ - continuation_count - 1, continuation_count + 1);
            }
            if (output.size() > kMaximumStringBytes) return false;
        }
        return false;
    }

    bool parse_number(std::string& value) {
        const size_t start = offset_;
        if (input_[offset_] == '-') ++offset_;
        if (offset_ >= input_.size()) return false;
        if (input_[offset_] == '0') {
            ++offset_;
            if (offset_ < input_.size() && input_[offset_] >= '0' && input_[offset_] <= '9') return false;
        } else {
            if (input_[offset_] < '1' || input_[offset_] > '9') return false;
            while (offset_ < input_.size() && input_[offset_] >= '0' && input_[offset_] <= '9') ++offset_;
        }
        if (offset_ < input_.size() && input_[offset_] == '.') {
            ++offset_;
            const size_t fraction = offset_;
            while (offset_ < input_.size() && input_[offset_] >= '0' && input_[offset_] <= '9') ++offset_;
            if (offset_ == fraction) return false;
        }
        if (offset_ < input_.size() && (input_[offset_] == 'e' || input_[offset_] == 'E')) {
            ++offset_;
            if (offset_ < input_.size() && (input_[offset_] == '+' || input_[offset_] == '-')) ++offset_;
            const size_t exponent = offset_;
            while (offset_ < input_.size() && input_[offset_] >= '0' && input_[offset_] <= '9') ++offset_;
            if (offset_ == exponent) return false;
        }
        value.assign(input_, start, offset_ - start);
        return true;
    }

    bool parse_value(PairingJsonValue& value, size_t depth) {
        if (depth > kMaximumDepth || ++tokens_ > kMaximumTokens || offset_ >= input_.size()) return false;
        skip_space();
        if (offset_ >= input_.size()) return false;
        const char c = input_[offset_];
        if (c == '{') return parse_object(value, depth);
        if (c == '[') return parse_array(value, depth);
        if (c == '"') {
            value.kind = PairingJsonValue::Kind::string;
            return parse_string(value.string_value);
        }
        if (c == 't' && input_.compare(offset_, 4, "true") == 0) {
            offset_ += 4; value.kind = PairingJsonValue::Kind::boolean; value.boolean_value = true; return true;
        }
        if (c == 'f' && input_.compare(offset_, 5, "false") == 0) {
            offset_ += 5; value.kind = PairingJsonValue::Kind::boolean; value.boolean_value = false; return true;
        }
        if (c == 'n' && input_.compare(offset_, 4, "null") == 0) { offset_ += 4; value.kind = PairingJsonValue::Kind::nullValue; return true; }
        if (c == '-' || (c >= '0' && c <= '9')) {
            value.kind = PairingJsonValue::Kind::number;
            return parse_number(value.number_value);
        }
        return false;
    }

    bool parse_object(PairingJsonValue& value, size_t depth) {
        ++offset_;
        value.kind = PairingJsonValue::Kind::object;
        value.object_values.clear();
        std::set<std::string> keys;
        skip_space();
        if (offset_ < input_.size() && input_[offset_] == '}') { ++offset_; return true; }
        while (value.object_values.size() < kMaximumMembers) {
            std::string key;
            if (!parse_string(key) || !keys.insert(key).second) return false;
            skip_space();
            if (offset_ >= input_.size() || input_[offset_++] != ':') return false;
            skip_space();
            PairingJsonValue member;
            if (!parse_value(member, depth + 1)) return false;
            value.object_values.emplace_back(std::move(key), std::move(member));
            skip_space();
            if (offset_ >= input_.size()) return false;
            if (input_[offset_] == '}') { ++offset_; return true; }
            if (input_[offset_++] != ',') return false;
            skip_space();
        }
        return false;
    }

    bool parse_array(PairingJsonValue& value, size_t depth) {
        ++offset_;
        value.kind = PairingJsonValue::Kind::array;
        value.array_values.clear();
        skip_space();
        if (offset_ < input_.size() && input_[offset_] == ']') { ++offset_; return true; }
        while (value.array_values.size() < kMaximumMembers) {
            PairingJsonValue element;
            if (!parse_value(element, depth + 1)) return false;
            value.array_values.push_back(std::move(element));
            skip_space();
            if (offset_ >= input_.size()) return false;
            if (input_[offset_] == ']') { ++offset_; return true; }
            if (input_[offset_++] != ',') return false;
            skip_space();
        }
        return false;
    }
};

static const PairingJsonValue *pairing_json_member(const PairingJsonValue& value, const char *name) {
    if (value.kind != PairingJsonValue::Kind::object) return nullptr;
    for (const auto& member : value.object_values) if (member.first == name) return &member.second;
    return nullptr;
}

enum class PairingEventStatus { data, awaitingConsent, rejected, malformedJson, invalidStructure };

static PairingEventStatus parse_pairing_event(
    const std::string& json,
    const char *expected_kind,
    std::string& encoded_data
) {
    PairingJsonValue root;
    PairingJsonParser parser(json);
    if (!parser.parse(root)) return PairingEventStatus::malformedJson;
    if (root.kind != PairingJsonValue::Kind::object || pairing_json_member(root, "message")) {
        return PairingEventStatus::invalidStructure;
    }
    const PairingJsonValue *event = pairing_json_member(root, "event");
    const PairingJsonValue *body = event ? pairing_json_member(*event, "_0") : nullptr;
    if (!body || body->kind != PairingJsonValue::Kind::object || event->object_values.size() != 1 ||
        body->object_values.size() != 1) return PairingEventStatus::invalidStructure;

    const PairingJsonValue *rejected = pairing_json_member(*body, "pairingRejectedWithError");
    const PairingJsonValue *awaiting = pairing_json_member(*body, "awaitingUserConsent");
    const PairingJsonValue *pairing_data = pairing_json_member(*body, "pairingData");
    const size_t branches = (rejected ? 1 : 0) + (awaiting ? 1 : 0) + (pairing_data ? 1 : 0);
    if (branches != 1) return PairingEventStatus::invalidStructure;
    if (rejected) return rejected->kind == PairingJsonValue::Kind::object ? PairingEventStatus::rejected : PairingEventStatus::invalidStructure;
    if (awaiting) return awaiting->kind == PairingJsonValue::Kind::object ? PairingEventStatus::awaitingConsent : PairingEventStatus::invalidStructure;

    const PairingJsonValue *payload = pairing_json_member(*pairing_data, "_0");
    const PairingJsonValue *data = payload ? pairing_json_member(*payload, "data") : nullptr;
    const PairingJsonValue *kind = payload ? pairing_json_member(*payload, "kind") : nullptr;
    const PairingJsonValue *new_session = payload ? pairing_json_member(*payload, "startNewSession") : nullptr;
    if (payload && payload->kind == PairingJsonValue::Kind::object) {
        for (const auto& member : payload->object_values) {
            if (member.first != "data" && member.first != "kind" && member.first != "startNewSession") {
                return PairingEventStatus::invalidStructure;
            }
        }
    }
    if (!payload || pairing_data->kind != PairingJsonValue::Kind::object || pairing_data->object_values.size() != 1 ||
        payload->kind != PairingJsonValue::Kind::object || payload->object_values.size() < 2 ||
        payload->object_values.size() > 3 || !data || !kind ||
        data->kind != PairingJsonValue::Kind::string || kind->kind != PairingJsonValue::Kind::string ||
        kind->string_value != expected_kind || data->string_value.empty() || data->string_value.size() > 8192 ||
        (new_session && new_session->kind != PairingJsonValue::Kind::boolean)) {
        return PairingEventStatus::invalidStructure;
    }
    encoded_data = data->string_value;
    return PairingEventStatus::data;
}

static bool parse_pairing_handshake_ack(const std::string& json) {
    PairingJsonValue root;
    PairingJsonParser parser(json);
    if (!parser.parse(root) || root.kind != PairingJsonValue::Kind::object || pairing_json_member(root, "event")) return false;
    const PairingJsonValue *message = pairing_json_member(root, "message");
    const PairingJsonValue *plain = message ? pairing_json_member(*message, "plain") : nullptr;
    const PairingJsonValue *payload = plain ? pairing_json_member(*plain, "_0") : nullptr;
    const PairingJsonValue *response = payload ? pairing_json_member(*payload, "response") : nullptr;
    const PairingJsonValue *response_variant = response ? pairing_json_member(*response, "_1") : nullptr;
    const PairingJsonValue *handshake = response_variant ? pairing_json_member(*response_variant, "handshake") : nullptr;
    const PairingJsonValue *acknowledgement = handshake ? pairing_json_member(*handshake, "_0") : nullptr;

    // IDevice's pinned attempt_pair_verify client unwraps message.plain._0 and
    // requires response._1.handshake._0 before it advances to Pair-Verify
    // State 1. It does not inspect the leaf value or correlate a sequence ID;
    // keep this as structural acknowledgement validation, not authentication.
    return message && message->kind == PairingJsonValue::Kind::object && message->object_values.size() == 1 &&
           plain && plain->kind == PairingJsonValue::Kind::object && plain->object_values.size() == 1 &&
           payload && payload->kind == PairingJsonValue::Kind::object &&
           response && response->kind == PairingJsonValue::Kind::object &&
           response_variant && response_variant->kind == PairingJsonValue::Kind::object &&
           handshake && handshake->kind == PairingJsonValue::Kind::object && acknowledgement;
}

// Parse only the encrypted reply envelope for the listener request.
static bool decode_listener_envelope(const std::string& json, std::vector<uint8_t>& ciphertext) {
    PairingJsonValue root;
    if (!PairingJsonParser(json).parse(root) || pairing_json_member(root, "event")) return false;
    const auto* message = pairing_json_member(root, "message");
    const auto* encrypted = message ? pairing_json_member(*message, "streamEncrypted") : nullptr;
    const auto* payload = encrypted ? pairing_json_member(*encrypted, "_0") : nullptr;
    return message && message->object_values.size() == 1 && encrypted &&
           encrypted->object_values.size() == 1 && payload && payload->kind == PairingJsonValue::Kind::string &&
           strict_base64_decode(payload->string_value, ciphertext);
}

static uint16_t parse_listener_port(const std::string& json) {
    PairingJsonValue root;
    if (!PairingJsonParser(json).parse(root)) return 0;
    const auto* response = pairing_json_member(root, "response");
    const auto* variant = response ? pairing_json_member(*response, "_1") : nullptr;
    if (!variant) return 0;

    // The pinned receiver accepts a listener reply under createListener or in the response variant itself.
    const auto contains_port = [](const PairingJsonValue& value) {
        return pairing_json_member(value, "port") || pairing_json_member(value, "listenerPort");
    };
    const auto* listener = pairing_json_member(*variant, "createListener");
    if (listener && contains_port(*variant)) return 0;
    if (!listener) listener = variant;
    if (const auto* payload = pairing_json_member(*listener, "_0")) {
        if (contains_port(*listener)) return 0;
        listener = payload;
    }

    const auto* port = pairing_json_member(*listener, "port");
    const auto* alias = pairing_json_member(*listener, "listenerPort");
    if (port && alias) return 0;
    if (!port) port = alias;
    if (!port || port->kind != PairingJsonValue::Kind::number) return 0;

    uint32_t value = 0;
    const auto& text = port->number_value;
    const auto result = std::from_chars(text.data(), text.data() + text.size(), value);
    if (result.ec != std::errc{} || result.ptr != text.data() + text.size() ||
        value == 0 || value > std::numeric_limits<uint16_t>::max()) return 0;
    return static_cast<uint16_t>(value);
}

static rppairing_error_t retire_listener_attempt(rppairing_client_s* client, rppairing_error_t failure) {
    client->transport.disconnect();
    reset_pairing_output(client);
    return failure;
}

#if defined(RPPAIRING_ENABLE_TEST_FIXTURES)
// This metadata type and Pair-Setup implementation exist only in the native
// synthetic harness. Production builds do not compile a path that can emit
// invented host identity fields.
struct PairingSetupTestDeviceInfo {
    std::array<uint8_t, 16> alt_irk;
    std::array<uint8_t, 6> mac;
    std::string bluetooth_address;
    std::string serial_number;
    std::string model;
    std::string name;
};

static bool valid_setup_test_device_info(const PairingSetupTestDeviceInfo *info) {
    if (!info || bytes_are_zero(info->alt_irk.data(), info->alt_irk.size()) ||
        bytes_are_zero(info->mac.data(), info->mac.size()) ||
        info->bluetooth_address.size() != 17 || info->serial_number.empty() ||
        info->serial_number.size() > 32 || info->model.empty() || info->model.size() > 63 ||
        info->name.empty() || info->name.size() > 63) return false;
    const std::array<uint8_t, 16> inherited_alt_irk = {
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00
    };
    const std::array<uint8_t, 6> inherited_mac = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66};
    if (info->alt_irk == inherited_alt_irk || info->mac == inherited_mac ||
        info->bluetooth_address == "11:22:33:44:55:66" || info->serial_number == "AAAAAAAAAAAA") return false;
    for (const std::string *value : {&info->bluetooth_address, &info->serial_number, &info->model, &info->name}) {
        for (unsigned char c : *value) if (c < 0x20 || c > 0x7e) return false;
    }
    return true;
}
#endif

} // namespace

extern "C" {

void rppairing_set_debug_level(int level) try {
    g_debug_level.store(level, std::memory_order_relaxed);
} catch (...) { return; }

rppairing_error_t rppairing_client_new(const char *device_host, uint16_t port, const char *hostname, rppairing_client_t *client) try {
    if (client) *client = nullptr;
    maybe_throw_test_abi_exception();
    if (!device_host || !client || port == 0 || strnlen(device_host, 256) == 0 ||
        strnlen(device_host, 256) >= 256 || (hostname && strnlen(hostname, 256) >= 256)) return RPPAIRING_E_INVALID_ARG;

    std::unique_ptr<rppairing_client_s> c(new rppairing_client_s());
    c->device_host = device_host;
    c->port = port;
    c->hostname = (hostname && hostname[0] != '\0') ? hostname : "RPPairing-Host";

    if (!c->transport.connect(device_host, port)) return RPPAIRING_E_CONN_FAILED;

    *client = c.release();
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

void rppairing_client_free(rppairing_client_t client) try {
    std::unique_ptr<rppairing_client_s> owned(client);
    if (!owned) return;
    owned->transport.disconnect();
    reset_pairing_output(owned.get());
    OPENSSL_cleanse(&owned->pairing_context, sizeof(owned->pairing_context));
} catch (...) { return; }

rppairing_error_t rppairing_get_encryption_key(rppairing_client_t client, uint8_t *key_buf, size_t *key_len) try {
    if (!client || !key_buf || !key_len) return RPPAIRING_E_INVALID_ARG;
    if (client->encryption_key.empty()) return RPPAIRING_E_NOT_FOUND;
    if (!client->has_pairing_context) return RPPAIRING_E_VERIFY_FAILED;
    if (remaining_timeout_ms(client->pairing_context, 1) == 0) return RPPAIRING_E_TIMEOUT;
    if (*key_len < client->encryption_key.size()) return RPPAIRING_E_INVALID_ARG;

    std::memcpy(key_buf, client->encryption_key.data(), client->encryption_key.size());
    *key_len = client->encryption_key.size();
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_client_set_pairing_context(
    rppairing_client_t client,
    const rppairing_pairing_context_t *context
) try {
    if (!client || !context || client->has_pairing_context || client->is_paired || client->pairing_started ||
        !context_is_valid(context)) return RPPAIRING_E_INVALID_ARG;
    client->pairing_context = *context;
    client->has_pairing_context = true;
    reset_pairing_output(client);
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_client_get_pairing_result(
    rppairing_client_t client,
    rppairing_pairing_result_t *result
) try {
    if (result) std::memset(result, 0, sizeof(*result));
    if (!client || !result) return RPPAIRING_E_INVALID_ARG;
    if (!client->has_pairing_result || !client->pairing_result.peer_key_authenticated) return RPPAIRING_E_NOT_FOUND;
    *result = client->pairing_result;
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_pair_verify(
    rppairing_client_t client,
    const rppairing_identity_t *identity
) try {
    if (!client || !identity) return RPPAIRING_E_INVALID_ARG;
    if (client->pairing_started || client->is_paired) return RPPAIRING_E_INVALID_ARG;
    if (!client->has_pairing_context ||
        client->pairing_context.intent != RPPAIRING_INTENT_VERIFY_TRUSTED_PEER ||
        rppairing_identity_validate(identity) != RPPAIRING_E_SUCCESS) return RPPAIRING_E_INVALID_ARG;
    if (client->pairing_context.deadline_monotonic_ns <= monotonic_now_ns()) return RPPAIRING_E_TIMEOUT;
    if (!context_is_valid(&client->pairing_context)) return RPPAIRING_E_INVALID_ARG;
    reset_pairing_output(client);
    client->pairing_started = true;

    auto fail = [client](rppairing_error_t error) {
        reset_pairing_output(client);
        return error;
    };

    std::string host_identifier;
    if (!identifier_from_buffer(identity->identifier, sizeof(identity->identifier), host_identifier)) {
        return fail(RPPAIRING_E_INVALID_ARG);
    }

    std::array<uint8_t, 32> authenticated_shared_secret = {};
    // Operation context remains frozen on the native handle. The owner must compare
    // the echoed context after return before publishing the result.
    std::string response_json;
    const std::string options = wrap_plain_message(
        client,
        "{\"request\":{\"_0\":{\"handshake\":{\"_0\":{\"hostOptions\":{\"attemptPairVerify\":true},\"wireProtocolVersion\":19}}}}}"
    );
    if (!context_is_valid(&client->pairing_context)) return fail(RPPAIRING_E_TIMEOUT);
    if (!client->transport.send_message(options)) return fail(RPPAIRING_E_CONN_FAILED);
    rppairing_error_t receive_error = receive_pairing_message(client, response_json, 5000);
    if (receive_error != RPPAIRING_E_SUCCESS) return fail(receive_error);
    if (!parse_pairing_handshake_ack(response_json)) return fail(RPPAIRING_E_MALFORMED_MESSAGE);

    std::array<uint8_t, 32> host_ephemeral_private = {};
    std::array<uint8_t, 32> host_ephemeral_public = {};
    std::array<uint8_t, 32> shared_secret = {};
    if (!Crypto::x25519_keypair(host_ephemeral_private.data(), host_ephemeral_public.data())) {
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }

    const std::vector<TlvEntry> request_tlvs = {
        {RPPAIRING_TLV_STATE, {0x01}},
        {RPPAIRING_TLV_PUBLIC_KEY,
         std::vector<uint8_t>(host_ephemeral_public.begin(), host_ephemeral_public.end())}
    };
    const std::vector<uint8_t> request_bytes = Tlv8::serialize(request_tlvs);
    const std::string request_b64 = Crypto::base64_encode(request_bytes.data(), request_bytes.size());
    std::ostringstream request_json;
    request_json << "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\""
                 << request_b64 << "\",\"kind\":\"verifyManualPairing\",\"startNewSession\":true}}}}}";
    if (!context_is_valid(&client->pairing_context) ||
        !client->transport.send_message(wrap_plain_message(client, request_json.str()))) {
        OPENSSL_cleanse(host_ephemeral_private.data(), host_ephemeral_private.size());
        return fail(context_is_valid(&client->pairing_context) ? RPPAIRING_E_CONN_FAILED : RPPAIRING_E_TIMEOUT);
    }
    receive_error = receive_pairing_message(client, response_json, 5000);
    if (receive_error != RPPAIRING_E_SUCCESS) {
        OPENSSL_cleanse(host_ephemeral_private.data(), host_ephemeral_private.size());
        return fail(receive_error);
    }

    std::string encoded_state2;
    const PairingEventStatus state2_event = parse_pairing_event(response_json, "verifyManualPairing", encoded_state2);
    if (state2_event != PairingEventStatus::data) {
        return fail(state2_event == PairingEventStatus::malformedJson ?
                    RPPAIRING_E_MALFORMED_MESSAGE : RPPAIRING_E_VERIFY_FAILED);
    }
    std::vector<uint8_t> state2_bytes;
    std::vector<TlvEntry> state2;
    std::vector<uint8_t> peer_ephemeral_public;
    if (!strict_base64_decode(encoded_state2, state2_bytes) ||
        !Tlv8::deserialize(state2_bytes.data(), state2_bytes.size(), state2) ||
        !only_allowed_fields(state2, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_PUBLIC_KEY,
                                      RPPAIRING_TLV_ENCRYPTED_DATA}) ||
        !unique_state(state2, 0x02) ||
        !unique_field(state2, RPPAIRING_TLV_PUBLIC_KEY, 32, peer_ephemeral_public) ||
        !Crypto::x25519_dh(host_ephemeral_private.data(), peer_ephemeral_public.data(), shared_secret.data())) {
        OPENSSL_cleanse(host_ephemeral_private.data(), host_ephemeral_private.size());
        OPENSSL_cleanse(shared_secret.data(), shared_secret.size());
        return fail(RPPAIRING_E_VERIFY_FAILED);
    }
    OPENSSL_cleanse(host_ephemeral_private.data(), host_ephemeral_private.size());

    const rppairing_pairing_context_t& frozen = client->pairing_context;
    const std::string expected_peer_identifier(frozen.expected_peer_identifier);
    if (!verify_pair_verify_state2(
            shared_secret.data(), host_ephemeral_public.data(), peer_ephemeral_public.data(),
            expected_peer_identifier, frozen.expected_peer_public_key,
            state2_bytes.data(), state2_bytes.size())) {
        OPENSSL_cleanse(shared_secret.data(), shared_secret.size());
        return fail(RPPAIRING_E_VERIFY_FAILED);
    }
    authenticated_shared_secret = shared_secret;
    OPENSSL_cleanse(shared_secret.data(), shared_secret.size());

    // Host proof: controller ephemeral X || controller identifier || accessory ephemeral X.
    std::vector<uint8_t> host_signed_message;
    host_signed_message.insert(host_signed_message.end(), host_ephemeral_public.begin(), host_ephemeral_public.end());
    host_signed_message.insert(host_signed_message.end(), host_identifier.begin(), host_identifier.end());
    host_signed_message.insert(host_signed_message.end(), peer_ephemeral_public.begin(), peer_ephemeral_public.end());
    std::array<uint8_t, 64> host_signature = {};
    if (!Crypto::ed25519_sign(identity->private_key, host_signed_message.data(),
                              host_signed_message.size(), host_signature.data())) {
        OPENSSL_cleanse(authenticated_shared_secret.data(), authenticated_shared_secret.size());
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }

    const std::vector<TlvEntry> inner_proof = {
        {RPPAIRING_TLV_IDENTIFIER, std::vector<uint8_t>(host_identifier.begin(), host_identifier.end())},
        {RPPAIRING_TLV_SIGNATURE,
         std::vector<uint8_t>(host_signature.begin(), host_signature.end())}
    };
    const std::vector<uint8_t> inner_bytes = Tlv8::serialize(inner_proof);
    uint8_t verify_key[32] = {};
    const char verify_salt[] = "Pair-Verify-Encrypt-Salt";
    const char verify_info[] = "Pair-Verify-Encrypt-Info";
    if (!Crypto::hkdf_sha512(reinterpret_cast<const uint8_t*>(verify_salt), sizeof(verify_salt) - 1,
                             authenticated_shared_secret.data(), authenticated_shared_secret.size(),
                             verify_info, sizeof(verify_info) - 1, verify_key, sizeof(verify_key))) {
        OPENSSL_cleanse(authenticated_shared_secret.data(), authenticated_shared_secret.size());
        OPENSSL_cleanse(host_signature.data(), host_signature.size());
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }
    uint8_t verify_nonce[12] = {0, 0, 0, 0, 'P', 'V', '-', 'M', 's', 'g', '0', '3'};
    std::vector<uint8_t> encrypted_host_proof;
    const bool encrypted = Crypto::chacha20_poly1305_encrypt(
        verify_key, verify_nonce, NULL, 0, inner_bytes.data(), inner_bytes.size(), encrypted_host_proof
    );
    OPENSSL_cleanse(verify_key, sizeof(verify_key));
    OPENSSL_cleanse(host_signature.data(), host_signature.size());
    if (!encrypted) return fail(RPPAIRING_E_CRYPTO_ERROR);

    const std::vector<TlvEntry> state3_tlvs = {
        {RPPAIRING_TLV_STATE, {0x03}},
        {RPPAIRING_TLV_ENCRYPTED_DATA, encrypted_host_proof}
    };
    const std::vector<uint8_t> state3_bytes = Tlv8::serialize(state3_tlvs);
    const std::string state3_b64 = Crypto::base64_encode(state3_bytes.data(), state3_bytes.size());
    std::ostringstream state3_json;
    state3_json << "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\""
                << state3_b64 << "\",\"kind\":\"verifyManualPairing\",\"startNewSession\":false}}}}}";
    if (!context_is_valid(&client->pairing_context) ||
        !client->transport.send_message(wrap_plain_message(client, state3_json.str()))) {
        clear_sensitive_vector(encrypted_host_proof);
        return fail(context_is_valid(&client->pairing_context) ? RPPAIRING_E_CONN_FAILED : RPPAIRING_E_TIMEOUT);
    }
    receive_error = receive_pairing_message(client, response_json, 5000);
    if (receive_error != RPPAIRING_E_SUCCESS) {
        clear_sensitive_vector(encrypted_host_proof);
        return fail(receive_error);
    }
    clear_sensitive_vector(encrypted_host_proof);

    std::string encoded_state4;
    const PairingEventStatus state4_event = parse_pairing_event(response_json, "verifyManualPairing", encoded_state4);
    if (state4_event != PairingEventStatus::data) {
        return fail(state4_event == PairingEventStatus::malformedJson ?
                    RPPAIRING_E_MALFORMED_MESSAGE : RPPAIRING_E_VERIFY_FAILED);
    }
    std::vector<uint8_t> state4_bytes;
    if (!strict_base64_decode(encoded_state4, state4_bytes) ||
        !verify_pair_verify_state4(state4_bytes.data(), state4_bytes.size())) {
        return fail(RPPAIRING_E_VERIFY_FAILED);
    }
    if (!context_is_valid(&client->pairing_context)) return fail(RPPAIRING_E_TIMEOUT);

    client->encryption_key.assign(authenticated_shared_secret.begin(), authenticated_shared_secret.end());
    OPENSSL_cleanse(authenticated_shared_secret.data(), authenticated_shared_secret.size());
    if (!derive_main_ciphers(client)) {
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }
    if (!context_is_valid(&client->pairing_context)) return fail(RPPAIRING_E_TIMEOUT);
    publish_pairing_result(client, expected_peer_identifier, frozen.expected_peer_public_key);
    client->is_paired = true;
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) { reset_pairing_output(client); return RPPAIRING_E_UNAVAILABLE; }
  catch (...) { reset_pairing_output(client); return RPPAIRING_E_UNKNOWN_ERROR; }

#if defined(RPPAIRING_ENABLE_TEST_FIXTURES)
static rppairing_error_t rppairing_pair_setup_with_test_metadata(
    rppairing_client_t client,
    rppairing_identity_t *identity,
    rppairing_pin_callback_t pin_callback,
    void *user_data,
    const PairingSetupTestDeviceInfo *test_device_info
) {
    if (!client || !identity) return RPPAIRING_E_INVALID_ARG;
    if (client->pairing_started || client->is_paired) return RPPAIRING_E_INVALID_ARG;
    if (!client->has_pairing_context ||
        client->pairing_context.intent != RPPAIRING_INTENT_ENROLL_NEW_PEER) return RPPAIRING_E_INVALID_ARG;
    if (!valid_setup_test_device_info(test_device_info)) return RPPAIRING_E_UNAVAILABLE;
    if (client->pairing_context.deadline_monotonic_ns <= monotonic_now_ns()) return RPPAIRING_E_TIMEOUT;
    if (!context_is_valid(&client->pairing_context)) return RPPAIRING_E_INVALID_ARG;
    if (!pin_callback) return RPPAIRING_E_PIN_REQUIRED;
    rppairing_identity_t empty_identity = {};
    if (std::memcmp(identity, &empty_identity, sizeof(empty_identity)) != 0) {
        reset_pairing_output(client);
        return RPPAIRING_E_INVALID_ARG;
    }
    reset_pairing_output(client);
    client->pairing_started = true;

    auto fail = [client](rppairing_error_t error) {
        reset_pairing_output(client);
        return error;
    };

    std::string response_json;
    const std::vector<TlvEntry> state1_tlvs = {
        {RPPAIRING_TLV_METHOD, {0x00}},
        {RPPAIRING_TLV_STATE, {0x01}}
    };
    const std::vector<uint8_t> state1_bytes = Tlv8::serialize(state1_tlvs);
    const std::string state1_b64 = Crypto::base64_encode(state1_bytes.data(), state1_bytes.size());
    std::ostringstream state1_json;
    state1_json << "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" << state1_b64
                << "\",\"kind\":\"setupManualPairing\",\"sendingHost\":\"byStore\","
                << "\"startNewSession\":true}}}}}";
    if (!context_is_valid(&client->pairing_context)) return fail(RPPAIRING_E_TIMEOUT);
    if (!client->transport.send_message(wrap_plain_message(client, state1_json.str()))) {
        return fail(RPPAIRING_E_CONN_FAILED);
    }
    rppairing_error_t receive_error = receive_pairing_message(client, response_json, 15000);
    if (receive_error != RPPAIRING_E_SUCCESS) return fail(receive_error);
    std::string encoded_state2;
    PairingEventStatus state2_event = parse_pairing_event(response_json, "setupManualPairing", encoded_state2);
    if (state2_event == PairingEventStatus::awaitingConsent) {
        receive_error = receive_pairing_message(client, response_json, 60000);
        if (receive_error != RPPAIRING_E_SUCCESS) return fail(receive_error);
        state2_event = parse_pairing_event(response_json, "setupManualPairing", encoded_state2);
    }
    if (state2_event == PairingEventStatus::rejected) return fail(RPPAIRING_E_USER_REJECTED);
    if (state2_event != PairingEventStatus::data) {
        return fail(state2_event == PairingEventStatus::malformedJson ?
                    RPPAIRING_E_MALFORMED_MESSAGE : RPPAIRING_E_SETUP_FAILED);
    }
    std::vector<uint8_t> state2_bytes;
    std::vector<TlvEntry> state2;
    std::vector<uint8_t> salt, server_public;
    if (!strict_base64_decode(encoded_state2, state2_bytes) ||
        !Tlv8::deserialize(state2_bytes.data(), state2_bytes.size(), state2) ||
        !only_allowed_fields(state2, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_SALT, RPPAIRING_TLV_PUBLIC_KEY}) ||
        !unique_state(state2, 0x02) ||
        !unique_field(state2, RPPAIRING_TLV_SALT, 16, salt) ||
        !unique_chunked_field(state2, RPPAIRING_TLV_PUBLIC_KEY, server_public) ||
        server_public.size() != 384) {
        return fail(RPPAIRING_E_SETUP_FAILED);
    }

    const char *callback_pin = pin_callback(user_data);
    if (!callback_pin) return fail(RPPAIRING_E_PIN_REQUIRED);
    const void *pin_terminator = std::memchr(callback_pin, '\0', 7);
    if (!pin_terminator) return fail(RPPAIRING_E_PIN_REQUIRED);
    const size_t pin_length = static_cast<const char*>(pin_terminator) - callback_pin;
    std::string pin(callback_pin, pin_length);
    if (pin.size() != 6 || !std::all_of(pin.begin(), pin.end(), [](unsigned char c) { return c >= '0' && c <= '9'; })) {
        if (!pin.empty()) OPENSSL_cleanse(&pin[0], pin.size());
        return fail(RPPAIRING_E_PIN_REQUIRED);
    }

    SrpClient3072 srp;
    const bool srp_initialized = srp.init("Pair-Setup", pin);
    OPENSSL_cleanse(&pin[0], pin.size());
    pin.clear();
    if (!srp_initialized) return fail(RPPAIRING_E_SETUP_FAILED);

    std::vector<uint8_t> client_public, client_proof;
    if (!srp.generate_client_public(client_public) ||
        !srp.process_server_public(salt.data(), salt.size(), server_public.data(), server_public.size(), client_proof) ||
        client_public.size() != 384 || client_proof.size() != 64) {
        return fail(RPPAIRING_E_SETUP_FAILED);
    }

    const std::vector<TlvEntry> state3_tlvs = {
        {RPPAIRING_TLV_STATE, {0x03}},
        {RPPAIRING_TLV_PUBLIC_KEY, client_public},
        {RPPAIRING_TLV_PROOF, client_proof}
    };
    const std::vector<uint8_t> state3_bytes = Tlv8::serialize(state3_tlvs);
    const std::string state3_b64 = Crypto::base64_encode(state3_bytes.data(), state3_bytes.size());
    std::ostringstream state3_json;
    state3_json << "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" << state3_b64
                << "\",\"kind\":\"setupManualPairing\",\"startNewSession\":false}}}}}";
    if (!context_is_valid(&client->pairing_context) ||
        !client->transport.send_message(wrap_plain_message(client, state3_json.str()))) {
        clear_sensitive_vector(client_public);
        clear_sensitive_vector(client_proof);
        return fail(context_is_valid(&client->pairing_context) ? RPPAIRING_E_CONN_FAILED : RPPAIRING_E_TIMEOUT);
    }
    clear_sensitive_vector(client_public);
    clear_sensitive_vector(client_proof);

    receive_error = receive_pairing_message(client, response_json, 15000);
    if (receive_error != RPPAIRING_E_SUCCESS) return fail(receive_error);
    std::string encoded_state4;
    const PairingEventStatus state4_event = parse_pairing_event(response_json, "setupManualPairing", encoded_state4);
    if (state4_event != PairingEventStatus::data) {
        return fail(state4_event == PairingEventStatus::malformedJson ?
                    RPPAIRING_E_MALFORMED_MESSAGE : RPPAIRING_E_SETUP_FAILED);
    }
    std::vector<uint8_t> state4_bytes, server_proof;
    if (!strict_base64_decode(encoded_state4, state4_bytes) ||
        !parse_pair_setup_state4(state4_bytes.data(), state4_bytes.size(), server_proof) ||
        !srp.verify_server_proof(server_proof.data(), server_proof.size())) {
        return fail(RPPAIRING_E_SETUP_FAILED);
    }

    rppairing_identity_t candidate_identity = {};
    if (rppairing_identity_generate("byStore", &candidate_identity) != RPPAIRING_E_SUCCESS ||
        rppairing_identity_validate(&candidate_identity) != RPPAIRING_E_SUCCESS) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }

    uint8_t setup_key[32] = {};
    uint8_t controller_x[32] = {};
    const char setup_salt[] = "Pair-Setup-Encrypt-Salt";
    const char setup_info[] = "Pair-Setup-Encrypt-Info";
    const char controller_salt[] = "Pair-Setup-Controller-Sign-Salt";
    const char controller_info[] = "Pair-Setup-Controller-Sign-Info";
    const std::vector<uint8_t>& session_key = srp.session_key();
    if (!Crypto::hkdf_sha512(reinterpret_cast<const uint8_t*>(setup_salt), sizeof(setup_salt) - 1,
                             session_key.data(), session_key.size(), setup_info, sizeof(setup_info) - 1,
                             setup_key, sizeof(setup_key)) ||
        !Crypto::hkdf_sha512(reinterpret_cast<const uint8_t*>(controller_salt), sizeof(controller_salt) - 1,
                             session_key.data(), session_key.size(), controller_info, sizeof(controller_info) - 1,
                             controller_x, sizeof(controller_x))) {
        OPENSSL_cleanse(setup_key, sizeof(setup_key));
        OPENSSL_cleanse(controller_x, sizeof(controller_x));
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }

    const std::string host_identifier(candidate_identity.identifier);
    std::vector<uint8_t> controller_message(controller_x, controller_x + sizeof(controller_x));
    controller_message.insert(controller_message.end(), host_identifier.begin(), host_identifier.end());
    controller_message.insert(controller_message.end(), candidate_identity.public_key, candidate_identity.public_key + 32);
    uint8_t controller_signature[64] = {};
    if (!Crypto::ed25519_sign(candidate_identity.private_key, controller_message.data(),
                              controller_message.size(), controller_signature)) {
        OPENSSL_cleanse(setup_key, sizeof(setup_key));
        OPENSSL_cleanse(controller_x, sizeof(controller_x));
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }
    OPENSSL_cleanse(controller_x, sizeof(controller_x));

    std::map<std::string, OpackValue> device_info = {
        {"altIRK", OpackValue::make_data(test_device_info->alt_irk.data(), test_device_info->alt_irk.size())},
        {"btAddr", OpackValue::make_string(test_device_info->bluetooth_address)},
        {"mac", OpackValue::make_data(test_device_info->mac.data(), test_device_info->mac.size())},
        {"remotepairing_serial_number", OpackValue::make_string(test_device_info->serial_number)},
        {"accountID", OpackValue::make_string(host_identifier)},
        {"model", OpackValue::make_string(test_device_info->model)},
        {"name", OpackValue::make_string(test_device_info->name)}
    };
    const std::vector<uint8_t> opack_info = Opack::encode(OpackValue::make_dict(device_info));
    const std::vector<TlvEntry> inner_setup = {
        {RPPAIRING_TLV_IDENTIFIER, std::vector<uint8_t>(host_identifier.begin(), host_identifier.end())},
        {RPPAIRING_TLV_PUBLIC_KEY,
         std::vector<uint8_t>(candidate_identity.public_key, candidate_identity.public_key + 32)},
        {RPPAIRING_TLV_SIGNATURE, std::vector<uint8_t>(controller_signature, controller_signature + 64)},
        {RPPAIRING_TLV_INFO, opack_info}
    };
    OPENSSL_cleanse(controller_signature, sizeof(controller_signature));
    const std::vector<uint8_t> inner_setup_bytes = Tlv8::serialize(inner_setup);
    uint8_t setup_nonce[12] = {0, 0, 0, 0, 'P', 'S', '-', 'M', 's', 'g', '0', '5'};
    std::vector<uint8_t> encrypted_setup;
    const bool setup_encrypted = Crypto::chacha20_poly1305_encrypt(
        setup_key, setup_nonce, NULL, 0, inner_setup_bytes.data(), inner_setup_bytes.size(), encrypted_setup
    );
    OPENSSL_cleanse(setup_key, sizeof(setup_key));
    if (!setup_encrypted) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }

    const std::vector<TlvEntry> state5_tlvs = {
        {RPPAIRING_TLV_STATE, {0x05}},
        {RPPAIRING_TLV_ENCRYPTED_DATA, encrypted_setup}
    };
    const std::vector<uint8_t> state5_bytes = Tlv8::serialize(state5_tlvs);
    const std::string state5_b64 = Crypto::base64_encode(state5_bytes.data(), state5_bytes.size());
    std::ostringstream state5_json;
    state5_json << "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" << state5_b64
                << "\",\"kind\":\"setupManualPairing\",\"startNewSession\":false}}}}}";
    clear_sensitive_vector(encrypted_setup);
    if (!context_is_valid(&client->pairing_context) ||
        !client->transport.send_message(wrap_plain_message(client, state5_json.str()))) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(context_is_valid(&client->pairing_context) ? RPPAIRING_E_CONN_FAILED : RPPAIRING_E_TIMEOUT);
    }

    receive_error = receive_pairing_message(client, response_json, 15000);
    if (receive_error != RPPAIRING_E_SUCCESS) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(receive_error);
    }
    std::string encoded_state6;
    const PairingEventStatus state6_event = parse_pairing_event(response_json, "setupManualPairing", encoded_state6);
    if (state6_event != PairingEventStatus::data) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(state6_event == PairingEventStatus::malformedJson ?
                    RPPAIRING_E_MALFORMED_MESSAGE : RPPAIRING_E_SETUP_FAILED);
    }
    std::vector<uint8_t> state6_bytes;
    std::vector<TlvEntry> state6;
    if (!strict_base64_decode(encoded_state6, state6_bytes) ||
        !Tlv8::deserialize(state6_bytes.data(), state6_bytes.size(), state6) ||
        !only_allowed_fields(state6, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_ENCRYPTED_DATA}) ||
        !unique_state(state6, 0x06)) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        return fail(RPPAIRING_E_SETUP_FAILED);
    }

    std::string peer_identifier;
    std::array<uint8_t, 32> peer_public_key = {};
    if (!verify_pair_setup_state6(session_key.data(), session_key.size(), state6_bytes.data(),
                                  state6_bytes.size(), peer_identifier, peer_public_key)) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        OPENSSL_cleanse(peer_public_key.data(), peer_public_key.size());
        return fail(RPPAIRING_E_SETUP_FAILED);
    }

    client->encryption_key.assign(session_key.begin(), session_key.end());
    if (!derive_main_ciphers(client)) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        OPENSSL_cleanse(peer_public_key.data(), peer_public_key.size());
        return fail(RPPAIRING_E_CRYPTO_ERROR);
    }
    if (!context_is_valid(&client->pairing_context)) {
        OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
        OPENSSL_cleanse(peer_public_key.data(), peer_public_key.size());
        return fail(RPPAIRING_E_TIMEOUT);
    }
    *identity = candidate_identity;
    publish_pairing_result(client, peer_identifier, peer_public_key.data());
    client->is_paired = true;
    OPENSSL_cleanse(&candidate_identity, sizeof(candidate_identity));
    OPENSSL_cleanse(peer_public_key.data(), peer_public_key.size());
    return RPPAIRING_E_SUCCESS;
}
#endif

rppairing_error_t rppairing_pair_setup(
    rppairing_client_t client,
    rppairing_identity_t *identity,
    rppairing_pin_callback_t pin_callback,
    void *user_data
) try {
    (void)pin_callback;
    (void)user_data;
    if (!client || !identity) return RPPAIRING_E_INVALID_ARG;
    if (client->pairing_started || client->is_paired) return RPPAIRING_E_INVALID_ARG;
    if (!client->has_pairing_context ||
        client->pairing_context.intent != RPPAIRING_INTENT_ENROLL_NEW_PEER) return RPPAIRING_E_INVALID_ARG;
    if (client->pairing_context.deadline_monotonic_ns <= monotonic_now_ns()) return RPPAIRING_E_TIMEOUT;
    if (!context_is_valid(&client->pairing_context)) return RPPAIRING_E_INVALID_ARG;
    const rppairing_identity_t empty_identity = {};
    if (std::memcmp(identity, &empty_identity, sizeof(empty_identity)) != 0) return RPPAIRING_E_INVALID_ARG;
    // No production source for the host's altIRK, Bluetooth/MAC identity or
    // serial is qualified. Never send inherited synthetic placeholders.
    return RPPAIRING_E_UNAVAILABLE;
} catch (const std::bad_alloc&) {
    if (identity) OPENSSL_cleanse(identity, sizeof(*identity));
    reset_pairing_output(client);
    return RPPAIRING_E_UNAVAILABLE;
} catch (...) {
    if (identity) OPENSSL_cleanse(identity, sizeof(*identity));
    reset_pairing_output(client);
    return RPPAIRING_E_UNKNOWN_ERROR;
}

rppairing_error_t rppairing_connect(
    rppairing_client_t client,
    rppairing_identity_t *identity,
    rppairing_pin_callback_t pin_callback,
    void *user_data
) try {
    (void)pin_callback;
    (void)user_data;
    if (!client || !identity) return RPPAIRING_E_INVALID_ARG;
    // Pairing intent is explicit. A verify failure can never silently enroll or prompt for a PIN.
    return rppairing_pair_verify(client, identity);
} catch (const std::bad_alloc&) { reset_pairing_output(client); return RPPAIRING_E_UNAVAILABLE; }
  catch (...) { reset_pairing_output(client); return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_create_tunnel_listener(rppairing_client_t client, uint16_t *tunnel_port) try {
    if (tunnel_port) *tunnel_port = 0;
    if (!client || !tunnel_port) return RPPAIRING_E_INVALID_ARG;
    if (!client->has_pairing_context || !client->has_pairing_result ||
        !client->pairing_result.peer_key_authenticated || !client->is_paired ||
        client->encryption_key.size() != 32 || client->client_key.size() != 32 || client->server_key.size() != 32) {
        return RPPAIRING_E_VERIFY_FAILED;
    }
    if (client->listener_dispatched) return RPPAIRING_E_INVALID_ARG;
    constexpr int kListenerTimeoutMs = 15000;
    if (remaining_timeout_ms(client->pairing_context, kListenerTimeoutMs) == 0) return RPPAIRING_E_TIMEOUT;

    std::ostringstream request;
    request << R"({"request":{"_0":{"createListener":{"key":")"
            << Crypto::base64_encode(client->encryption_key.data(), client->encryption_key.size())
            << R"(","transportProtocolType":"tcp"}}}})";
    const std::string plaintext = request.str();

    uint8_t nonce[12] = {};
    for (size_t index = 0; index < 8; ++index) {
        nonce[index] = static_cast<uint8_t>(client->encrypted_sequence_number >> (index * 8));
    }
    std::vector<uint8_t> ciphertext;
    if (!Crypto::chacha20_poly1305_encrypt(client->client_key.data(), nonce, nullptr, 0,
            reinterpret_cast<const uint8_t*>(plaintext.data()), plaintext.size(), ciphertext)) {
        return RPPAIRING_E_CRYPTO_ERROR;
    }
    std::ostringstream envelope;
    envelope << R"({"message":{"streamEncrypted":{"_0":")"
             << Crypto::base64_encode(ciphertext.data(), ciphertext.size())
             << R"("}},"originatedBy":"host","sequenceNumber":)" << client->sequence_number << "}";
    const std::string frame = envelope.str();

    const int timeout = remaining_timeout_ms(client->pairing_context, kListenerTimeoutMs);
    if (timeout == 0) return RPPAIRING_E_TIMEOUT;
    // Once dispatched, this operation cannot reuse the same connection for another listener request.
    client->listener_dispatched = true;
    if (!client->transport.send_message(frame, timeout)) {
        const auto failure = remaining_timeout_ms(client->pairing_context, 1) == 0
            ? RPPAIRING_E_TIMEOUT : RPPAIRING_E_CONN_FAILED;
        return retire_listener_attempt(client, failure);
    }

    std::string response;
    const auto received = receive_pairing_message(client, response, kListenerTimeoutMs);
    if (received != RPPAIRING_E_SUCCESS) return retire_listener_attempt(client, received);
    std::vector<uint8_t> response_ciphertext;
    if (!decode_listener_envelope(response, response_ciphertext)) {
        return retire_listener_attempt(client, RPPAIRING_E_MALFORMED_MESSAGE);
    }
    std::vector<uint8_t> response_plaintext;
    if (!Crypto::chacha20_poly1305_decrypt(client->server_key.data(), nonce, nullptr, 0,
            response_ciphertext.data(), response_ciphertext.size(), response_plaintext)) {
        return retire_listener_attempt(client, RPPAIRING_E_CRYPTO_ERROR);
    }
    const std::string payload(response_plaintext.begin(), response_plaintext.end());
    const uint16_t port = parse_listener_port(payload);
    if (port == 0) return retire_listener_attempt(client, RPPAIRING_E_MALFORMED_MESSAGE);
    if (remaining_timeout_ms(client->pairing_context, 1) == 0) {
        return retire_listener_attempt(client, RPPAIRING_E_TIMEOUT);
    }

    ++client->sequence_number;
    ++client->encrypted_sequence_number;
    LOG_DEBUG("Tunnel listener reply accepted");
    *tunnel_port = port;
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) {
    return client && client->listener_dispatched
        ? retire_listener_attempt(client, RPPAIRING_E_UNAVAILABLE) : RPPAIRING_E_UNAVAILABLE;
} catch (...) {
    return client && client->listener_dispatched
        ? retire_listener_attempt(client, RPPAIRING_E_UNKNOWN_ERROR) : RPPAIRING_E_UNKNOWN_ERROR;
}

rppairing_error_t rppairing_tunnel_connect(
    const char *device_host,
    uint16_t tunnel_port,
    const uint8_t *encryption_key,
    size_t key_len,
    rppairing_tunnel_info_t *tunnel_info,
    rppairing_tunnel_t *tunnel
) try {
    if (tunnel) *tunnel = nullptr;
    if (tunnel_info) std::memset(tunnel_info, 0, sizeof(*tunnel_info));
    if (!device_host || strnlen(device_host, 256) == 0 || strnlen(device_host, 256) >= 256 ||
        tunnel_port == 0 || !encryption_key || key_len == 0 || key_len > kTlsMaximumPskLength || !tunnel) return RPPAIRING_E_INVALID_ARG;
    rppairing_tunnel_s *t = nullptr;
    try {
        t = new rppairing_tunnel_s();
        const rppairing_error_t err = t->tunnel->connect(device_host, tunnel_port, encryption_key, key_len, tunnel_info);
        if (err != RPPAIRING_E_SUCCESS) {
            delete t;
            return err;
        }
        *tunnel = t;
        return RPPAIRING_E_SUCCESS;
    } catch (const std::bad_alloc&) {
        delete t;
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        delete t;
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_tunnel_send_packet(rppairing_tunnel_t tunnel, const uint8_t *packet, size_t len) try {
    if (!tunnel) return RPPAIRING_E_INVALID_ARG;
    try {
        return tunnel->tunnel->send_packet(packet, len);
    } catch (const std::bad_alloc&) {
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_tunnel_recv_packet(rppairing_tunnel_t tunnel, uint8_t *buf, size_t buf_len, size_t *received_len, int timeout_ms) try {
    if (received_len) *received_len = 0;
    if (!tunnel) return RPPAIRING_E_INVALID_ARG;
    try {
        return tunnel->tunnel->recv_packet(buf, buf_len, received_len, timeout_ms);
    } catch (const std::bad_alloc&) {
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

bool rppairing_tunnel_is_open(rppairing_tunnel_t tunnel) try {
    if (!tunnel) return false;
    return tunnel->tunnel->is_open();
} catch (const std::bad_alloc&) { return false; } catch (...) { return false; }

void rppairing_tunnel_close(rppairing_tunnel_t tunnel) try {
    std::unique_ptr<rppairing_tunnel_s> owned(tunnel);
    if (!owned) return;
    try { owned->tunnel->close(); } catch (...) { }
} catch (...) { return; }

struct rppairing_rsd_s {
    std::shared_ptr<rppairing::CdTunnel> tunnel;
    rppairing::RsdClient client;
    explicit rppairing_rsd_s(std::shared_ptr<rppairing::CdTunnel> owner)
        : tunnel(std::move(owner)), client(*tunnel) {}
};

rppairing_error_t rppairing_rsd_connect(rppairing_tunnel_t tunnel, rppairing_rsd_t *rsd) try {
    if (rsd) *rsd = nullptr;
    if (!tunnel || !rsd) return RPPAIRING_E_INVALID_ARG;
    rppairing_tunnel_info_t info{};
    if (!tunnel->tunnel->copy_info(&info) || info.server_rsd_port == 0) return RPPAIRING_E_INVALID_ARG;
    rppairing_rsd_s *r = nullptr;
    try {
        r = new rppairing_rsd_s(tunnel->tunnel);
        const rppairing_error_t err = r->client.connect(info.server_address, info.server_rsd_port, 10000);
        if (err != RPPAIRING_E_SUCCESS) {
            delete r;
            return err;
        }
        *rsd = r;
        return RPPAIRING_E_SUCCESS;
    } catch (const std::bad_alloc&) {
        delete r;
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        delete r;
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_rsd_get_service_port(rppairing_rsd_t rsd, const char *service_name, uint16_t *port) try {
    if (port) *port = 0;
    if (!rsd || !service_name || strnlen(service_name, 256) == 0 || strnlen(service_name, 256) >= 256 || !port) return RPPAIRING_E_INVALID_ARG;
    try {
        const uint16_t p = rsd->client.get_service_port(service_name);
        if (p == 0) return RPPAIRING_E_NOT_FOUND;
        *port = p;
        return RPPAIRING_E_SUCCESS;
    } catch (const std::bad_alloc&) {
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

void rppairing_rsd_free(rppairing_rsd_t rsd) try {
    delete rsd;
} catch (...) { return; }

struct rppairing_service_stream_s {
    std::shared_ptr<rppairing::CdTunnel> tunnel;
    rppairing::VirtualTcpStream tcp;
    explicit rppairing_service_stream_s(std::shared_ptr<rppairing::CdTunnel> owner)
        : tunnel(std::move(owner)), tcp(*tunnel) {}
};

static rppairing_error_t tcp_receive_error(rppairing::TcpReceiveResult result) {
    switch (result) {
        case rppairing::TcpReceiveResult::Complete: return RPPAIRING_E_SUCCESS;
        case rppairing::TcpReceiveResult::Timeout: return RPPAIRING_E_TIMEOUT;
        case rppairing::TcpReceiveResult::PartialTimeout: return RPPAIRING_E_MALFORMED_MESSAGE;
        case rppairing::TcpReceiveResult::Disconnected: return RPPAIRING_E_CONN_FAILED;
        case rppairing::TcpReceiveResult::InvalidArgument: return RPPAIRING_E_INVALID_ARG;
    }
    return RPPAIRING_E_UNKNOWN_ERROR;
}

rppairing_error_t rppairing_connect_service_stream(
    rppairing_tunnel_t tunnel,
    uint16_t service_port,
    rppairing_service_stream_t *stream
) try {
    if (stream) *stream = nullptr;
    if (!tunnel || service_port == 0 || !stream) return RPPAIRING_E_INVALID_ARG;
    rppairing_tunnel_info_t info{};
    if (!tunnel->tunnel->copy_info(&info)) return RPPAIRING_E_INVALID_ARG;
    rppairing_service_stream_s *s = nullptr;
    try {
        s = new rppairing_service_stream_s(tunnel->tunnel);
        if (!s->tcp.connect(info.server_address, service_port, 10000)) {
            delete s;
            return RPPAIRING_E_CONN_FAILED;
        }
        *stream = s;
        return RPPAIRING_E_SUCCESS;
    } catch (const std::bad_alloc&) {
        delete s;
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        delete s;
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_service_stream_send_plist(
    rppairing_service_stream_t stream,
    const char *plist_xml,
    size_t xml_len
) try {
    if (!stream || !plist_xml || xml_len == 0 || xml_len > rppairing::kTcpMaximumExactReceive) return RPPAIRING_E_INVALID_ARG;

    if (xml_len > std::numeric_limits<uint32_t>::max()) return RPPAIRING_E_INVALID_ARG;
    uint32_t be_len = static_cast<uint32_t>(xml_len);
    uint8_t hdr[4] = {
        static_cast<uint8_t>((be_len >> 24) & 0xFF),
        static_cast<uint8_t>((be_len >> 16) & 0xFF),
        static_cast<uint8_t>((be_len >> 8) & 0xFF),
        static_cast<uint8_t>(be_len & 0xFF)
    };

    try {
        if (!stream->tcp.send(hdr, 4)) return RPPAIRING_E_CONN_FAILED;
        if (!stream->tcp.send(reinterpret_cast<const uint8_t*>(plist_xml), xml_len)) return RPPAIRING_E_CONN_FAILED;
        return RPPAIRING_E_SUCCESS;
    } catch (const std::bad_alloc&) {
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_service_stream_recv_plist(
    rppairing_service_stream_t stream,
    char **out_plist_xml,
    size_t *out_xml_len,
    int timeout_ms
) try {
    if (out_plist_xml) *out_plist_xml = nullptr;
    if (out_xml_len) *out_xml_len = 0;
    if (!stream || !out_plist_xml || !out_xml_len) return RPPAIRING_E_INVALID_ARG;
    if (timeout_ms <= 0 || timeout_ms > rppairing::kTcpMaximumBlockingDurationMs) return RPPAIRING_E_INVALID_ARG;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);

    uint8_t hdr[4];
    const rppairing_error_t header_result = tcp_receive_error(stream->tcp.recv_exact_status(hdr, sizeof(hdr), timeout_ms));
    if (header_result != RPPAIRING_E_SUCCESS) return header_result;

    uint32_t len = (static_cast<uint32_t>(hdr[0]) << 24) | (static_cast<uint32_t>(hdr[1]) << 16) | (static_cast<uint32_t>(hdr[2]) << 8) | hdr[3];
    if (len == 0 || len > 10 * 1024 * 1024) return RPPAIRING_E_MALFORMED_TLV;

    std::unique_ptr<char, decltype(&std::free)> owned(
        static_cast<char*>(std::malloc(static_cast<size_t>(len) + 1)), &std::free);
    if (!owned) return RPPAIRING_E_UNAVAILABLE;

    const auto now = std::chrono::steady_clock::now();
    if (now >= deadline) {
        return RPPAIRING_E_TIMEOUT;
    }
    const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
    const int body_timeout_ms = static_cast<int>(std::min<int64_t>(remaining_ms + 1, rppairing::kTcpMaximumBlockingDurationMs));
    const rppairing_error_t body_result = tcp_receive_error(
        stream->tcp.recv_exact_status(reinterpret_cast<uint8_t*>(owned.get()), len, body_timeout_ms));
    if (body_result != RPPAIRING_E_SUCCESS) {
        return body_result;
    }
    owned.get()[len] = '\0';

    *out_plist_xml = owned.release();
    *out_xml_len = len;
    return RPPAIRING_E_SUCCESS;
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_service_stream_send_raw(
    rppairing_service_stream_t stream,
    const uint8_t *data,
    size_t len
) try {
    if (!stream || !data || len == 0) return RPPAIRING_E_INVALID_ARG;
    try {
        if (!stream->tcp.send(data, len)) return RPPAIRING_E_CONN_FAILED;
        return RPPAIRING_E_SUCCESS;
    } catch (const std::bad_alloc&) {
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

rppairing_error_t rppairing_service_stream_recv_exact(
    rppairing_service_stream_t stream,
    uint8_t *buf,
    size_t len,
    int timeout_ms
) try {
    if (!stream || !buf || len == 0) return RPPAIRING_E_INVALID_ARG;
    try {
        if (timeout_ms <= 0 || timeout_ms > rppairing::kTcpMaximumBlockingDurationMs ||
            len > rppairing::kTcpMaximumExactReceive) return RPPAIRING_E_INVALID_ARG;
        return tcp_receive_error(stream->tcp.recv_exact_status(buf, len, timeout_ms));
    } catch (const std::bad_alloc&) {
        return RPPAIRING_E_UNAVAILABLE;
    } catch (...) {
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
} catch (const std::bad_alloc&) { return RPPAIRING_E_UNAVAILABLE; } catch (...) { return RPPAIRING_E_UNKNOWN_ERROR; }

void rppairing_service_stream_close(rppairing_service_stream_t stream) try {
    std::unique_ptr<rppairing_service_stream_s> owned(stream);
    if (!owned) return;
    try { owned->tcp.close(); } catch (...) { }
} catch (...) { return; }

} // extern "C"

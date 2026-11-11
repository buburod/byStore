//
//  rppairing_rsd.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#include "rppairing_rsd.h"
#include <arpa/inet.h>
#include <cstring>
#include <iostream>
#include <sstream>
#include <vector>
#include <unordered_map>
#include <array>
#include <chrono>
#include <cctype>
#include <limits>
#include <map>
#include <set>
#include <new>
#include <stdexcept>

namespace rppairing {

// ─────────────────────────────────────────────────────────────
// HTTP/2 Protocol Constants (RFC 7540)
// ─────────────────────────────────────────────────────────────
static const char HTTP2_PREFACE[24] = {
    'P', 'R', 'I', ' ', '*', ' ', 'H', 'T',
    'T', 'P', '/', '2', '.', '0', '\r', '\n',
    '\r', '\n', 'S', 'M', '\r', '\n', '\r', '\n'
};

enum Http2FrameType : uint8_t {
    H2_FRAME_DATA          = 0x00,
    H2_FRAME_HEADERS       = 0x01,
    H2_FRAME_SETTINGS      = 0x04,
    H2_FRAME_PING          = 0x06,
    H2_FRAME_WINDOW_UPDATE = 0x08
};

enum Http2Flags : uint8_t {
    H2_FLAG_NONE        = 0x00,
    H2_FLAG_END_STREAM  = 0x01,
    H2_FLAG_END_HEADERS = 0x04,
    H2_FLAG_ACK         = 0x01
};

enum Http2Stream : uint32_t {
    H2_STREAM_CONTROL = 0,
    H2_STREAM_ROOT    = 1, // Channel 1 (root channel for RSD commands)
    H2_STREAM_REPLY   = 3  // Channel 3 (reply channel for RemoteXPC events)
};

// ─────────────────────────────────────────────────────────────
// Apple RemoteXPC Protocol Constants
// ─────────────────────────────────────────────────────────────
static const uint32_t XPC_WRAPPER_MAGIC = 0x29B00B92; // 4-byte LE wrapper magic
static const uint32_t XPC_OBJECT_MAGIC  = 0x42133742; // 4-byte LE binary XPC dictionary magic
static const uint32_t XPC_OBJECT_VERSION = 5;          // Modern binary XPC format version

enum XPCFlags : uint32_t {
    XPC_FLAG_ALWAYS_SET     = 0x00000001,
    XPC_FLAG_DATA           = 0x00000100,
    XPC_FLAG_WANTING_REPLY  = 0x00010000,
    XPC_FLAG_REPLY          = 0x00020000,
    XPC_FLAG_INIT_HANDSHAKE = 0x00400000,
    XPC_FLAG_CHANNEL_INIT   = 0x00000201  // Channel 1 negotiation flags
};

enum XPCType : uint32_t {
    XPC_TYPE_BOOL       = 0x00002000,
    XPC_TYPE_INT64      = 0x00003000,
    XPC_TYPE_UINT64     = 0x00004000,
    XPC_TYPE_DOUBLE     = 0x00005000,
    XPC_TYPE_DATE       = 0x00007000,
    XPC_TYPE_DATA       = 0x00008000,
    XPC_TYPE_STRING     = 0x00009000,
    XPC_TYPE_UUID       = 0x0000A000,
    XPC_TYPE_ARRAY      = 0x0000E000,
    XPC_TYPE_DICTIONARY = 0x0000F000,
    XPC_TYPE_FILETRANSFER = 0x0001A000
};

// Remote input budgets: HTTP/2's default frame size is 16 KiB. A response is
// capped at 4 MiB/256 frames, with at most 1 MiB retained for the root stream
// and one 1 MiB XPC body. The wall-clock budget is the caller's positive
// timeout, capped at one minute. These bounds are deliberately independent of
// lengths advertised by the peer.
static constexpr size_t kRsdMaxFramePayload = 16 * 1024;
static constexpr size_t kRsdMaxAggregateBytes = 4 * 1024 * 1024;
static constexpr size_t kRsdMaxRootStreamBytes = 1024 * 1024;
static constexpr size_t kRsdMaxXpcObjectBytes = 1024 * 1024;
static constexpr size_t kRsdMaxFrames = 256;
static constexpr size_t kRsdMaxXpcDepth = 16;
static constexpr size_t kRsdMaxXpcElements = 4096;
static constexpr size_t kRsdMaxXpcStringBytes = 4096;
static constexpr size_t kRsdMaxXpcDataBytes = 256 * 1024;
static constexpr size_t kRsdMaxServices = 1024;

static bool bounded_size_add(size_t current, size_t addition, size_t limit, size_t& result) {
    if (current > limit || addition > limit - current) return false;
    result = current + addition;
    return true;
}

static bool consume_rsd_frame_budget(size_t& processed) {
    if (processed >= kRsdMaxFrames) return false;
    ++processed;
    return true;
}

static int deadline_remaining_ms(std::chrono::steady_clock::time_point deadline,
                                std::chrono::steady_clock::time_point now) {
    if (now >= deadline) return 0;
    const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
    return static_cast<int>(std::min<int64_t>(remaining + 1, std::numeric_limits<int>::max()));
}

struct H2FrameHeader {
    uint32_t length = 0;
    uint8_t type = 0;
    uint8_t flags = 0;
    uint32_t stream_id = 0;
};

struct H2SequenceState {
    uint32_t continuation_stream = 0;
};

static bool accept_h2_sequence(H2SequenceState& state, const H2FrameHeader& header) {
    if (state.continuation_stream != 0) {
        if (header.type != 9 || header.stream_id != state.continuation_stream) return false;
        if (header.flags & 0x04) state.continuation_stream = 0;
        return true;
    }
    if (header.type == 9) return false;
    if (header.type == 1 && !(header.flags & 0x04)) state.continuation_stream = header.stream_id;
    return true;
}

static bool parse_h2_frame_header(const uint8_t* bytes, size_t length, H2FrameHeader& out) {
    if (!bytes || length < 9) return false;
    const uint32_t frame_length = (static_cast<uint32_t>(bytes[0]) << 16) |
                                  (static_cast<uint32_t>(bytes[1]) << 8) |
                                  static_cast<uint32_t>(bytes[2]);
    // Reject the 24-bit maximum before any allocation or read is attempted.
    if (frame_length > kRsdMaxFramePayload) return false;
    out.length = frame_length;
    out.type = bytes[3];
    out.flags = bytes[4];
    out.stream_id = ((static_cast<uint32_t>(bytes[5]) & 0x7f) << 24) |
                    (static_cast<uint32_t>(bytes[6]) << 16) |
                    (static_cast<uint32_t>(bytes[7]) << 8) |
                    static_cast<uint32_t>(bytes[8]);

    // Known HTTP/2 frame types have fixed stream and length constraints.
    // Unknown extension types are ignored by RFC 7540 after bounded framing.
    switch (out.type) {
        case 0: // DATA
            return out.stream_id != 0 && (out.stream_id == H2_STREAM_ROOT || out.stream_id == H2_STREAM_REPLY) &&
                   (out.flags & ~static_cast<uint8_t>(0x09)) == 0 && (!(out.flags & 0x08) || out.length >= 1);
        case 1: // HEADERS
            return out.stream_id != 0 && (out.stream_id == H2_STREAM_ROOT || out.stream_id == H2_STREAM_REPLY) &&
                   (out.flags & ~static_cast<uint8_t>(0x2d)) == 0 && (!(out.flags & 0x08) || out.length >= 1) &&
                   (!(out.flags & 0x20) || out.length >= ((out.flags & 0x08) ? 6u : 5u));
        case 2: // PRIORITY
            return out.stream_id != 0 && (out.stream_id == H2_STREAM_ROOT || out.stream_id == H2_STREAM_REPLY) && out.length == 5;
        case 3: // RST_STREAM
            return out.stream_id != 0 && (out.stream_id == H2_STREAM_ROOT || out.stream_id == H2_STREAM_REPLY) && out.length == 4;
        case 4: // SETTINGS
            return out.stream_id == H2_STREAM_CONTROL && (out.flags & ~static_cast<uint8_t>(0x01)) == 0 &&
                   ((out.flags & 0x01) ? out.length == 0 : out.length % 6 == 0);
        case 5: // PUSH_PROMISE: server push is not opened by this client.
            return false;
        case 6: // PING
            return out.stream_id == H2_STREAM_CONTROL && out.length == 8 && (out.flags & ~static_cast<uint8_t>(0x01)) == 0;
        case 7: // GOAWAY
            return out.stream_id == H2_STREAM_CONTROL && out.length >= 8;
        case 8: // WINDOW_UPDATE
            return out.length == 4 && (out.stream_id == H2_STREAM_CONTROL || out.stream_id == H2_STREAM_ROOT || out.stream_id == H2_STREAM_REPLY);
        case 9: // CONTINUATION can finish bounded response header blocks.
            return out.stream_id != 0 && (out.stream_id == H2_STREAM_ROOT || out.stream_id == H2_STREAM_REPLY) &&
                   (out.flags & ~static_cast<uint8_t>(0x04)) == 0;
        default:
            return true;
    }
}

static bool validate_h2_frame_payload(const H2FrameHeader& header, const uint8_t* payload, size_t length) {
    if (length != header.length || (length > 0 && !payload)) return false;
    if (header.type == 0 && (header.flags & 0x08)) { // DATA padding
        const size_t padding = payload[0];
        return padding <= length - 1;
    }
    if (header.type == 1) { // HEADERS padding / optional priority section
        size_t offset = 0;
        size_t padding = 0;
        if (header.flags & 0x08) {
            if (length == 0) return false;
            padding = payload[offset++];
        }
        if (header.flags & 0x20) {
            if (length - offset < 5) return false;
            offset += 5;
        }
        return padding <= length - offset;
    }
    if (header.type == 8) {
        const uint32_t increment = ((static_cast<uint32_t>(payload[0]) & 0x7f) << 24) |
                                   (static_cast<uint32_t>(payload[1]) << 16) |
                                   (static_cast<uint32_t>(payload[2]) << 8) |
                                   static_cast<uint32_t>(payload[3]);
        return increment != 0;
    }
    return true;
}

struct XpcValue {
    enum class Type { Null, Bool, Int64, UInt64, Double, Date, Data, String, Uuid, Array, Dictionary, FileTransfer };
    Type type = Type::Null;
    bool bool_value = false;
    int64_t signed_value = 0;
    uint64_t unsigned_value = 0;
    std::string string_value;
    std::vector<uint8_t> data_value;
    std::vector<XpcValue> array_value;
    std::map<std::string, XpcValue> dictionary_value;
    uint64_t file_transfer_id = 0;
};

static bool valid_utf8(const uint8_t* data, size_t length) {
    if (length > 0 && !data) return false;
    size_t i = 0;
    while (i < length) {
        const uint8_t c = data[i++];
        if (c < 0x80) continue;
        uint32_t code = 0;
        size_t continuation = 0;
        if (c >= 0xc2 && c <= 0xdf) { code = c & 0x1f; continuation = 1; }
        else if (c >= 0xe0 && c <= 0xef) { code = c & 0x0f; continuation = 2; }
        else if (c >= 0xf0 && c <= 0xf4) { code = c & 0x07; continuation = 3; }
        else return false;
        if (continuation > length - i) return false;
        for (size_t j = 0; j < continuation; ++j) {
            const uint8_t next = data[i++];
            if ((next & 0xc0) != 0x80) return false;
            code = (code << 6) | (next & 0x3f);
        }
        if ((continuation == 1 && code < 0x80) || (continuation == 2 && code < 0x800) ||
            (continuation == 3 && code < 0x10000) || code > 0x10ffff ||
            (code >= 0xd800 && code <= 0xdfff)) return false;
    }
    return true;
}

class BoundedXpcDecoder {
public:
    BoundedXpcDecoder(const uint8_t* data, size_t length) : data_(data), length_(length) {}

    bool decode(XpcValue& out) {
        if (!data_ || length_ < 12 || length_ > kRsdMaxXpcObjectBytes ||
            read_u32_at(0) != XPC_OBJECT_MAGIC || read_u32_at(4) != XPC_OBJECT_VERSION) return false;
        out = XpcValue{};
        offset_ = 8;
        if (!decode_value(out, 0, length_)) return false;
        return offset_ == length_;
    }

private:
    const uint8_t* data_;
    size_t length_;
    size_t offset_ = 0;
    size_t elements_ = 0;

    uint32_t read_u32_at(size_t offset) const {
        return static_cast<uint32_t>(data_[offset]) |
               (static_cast<uint32_t>(data_[offset + 1]) << 8) |
               (static_cast<uint32_t>(data_[offset + 2]) << 16) |
               (static_cast<uint32_t>(data_[offset + 3]) << 24);
    }
    uint64_t read_u64_at(size_t offset) const {
        uint64_t value = 0;
        for (size_t i = 0; i < 8; ++i) value |= static_cast<uint64_t>(data_[offset + i]) << (8 * i);
        return value;
    }
    bool take(size_t amount, size_t end, size_t& start) {
        if (offset_ > end || amount > end - offset_) return false;
        start = offset_;
        offset_ += amount;
        return true;
    }
    bool read_u32(size_t end, uint32_t& value) {
        size_t start = 0;
        if (!take(4, end, start)) return false;
        value = read_u32_at(start);
        return true;
    }
    bool read_u64(size_t end, uint64_t& value) {
        size_t start = 0;
        if (!take(8, end, start)) return false;
        value = read_u64_at(start);
        return true;
    }
    bool read_key(size_t end, std::string& key) {
        if (offset_ >= end) return false;
        const size_t start = offset_;
        size_t cursor = start;
        while (cursor < end && data_[cursor] != 0 && cursor - start <= kRsdMaxXpcStringBytes) ++cursor;
        if (cursor >= end || cursor - start > kRsdMaxXpcStringBytes || !valid_utf8(data_ + start, cursor - start)) return false;
        const size_t key_length = cursor - start;
        const size_t encoded_length = key_length + 1;
        const size_t padding = (4 - (encoded_length % 4)) % 4;
        if (padding > end - cursor - 1) return false;
        for (size_t i = 0; i < padding; ++i) if (data_[cursor + 1 + i] != 0) return false;
        key.assign(reinterpret_cast<const char*>(data_ + start), key_length);
        offset_ = cursor + 1 + padding;
        return !key.empty();
    }
    bool read_padded_bytes(size_t amount, size_t end, std::vector<uint8_t>& value) {
        if (amount > kRsdMaxXpcDataBytes) return false;
        const size_t padding = (4 - (amount % 4)) % 4;
        if (offset_ > end || amount > end - offset_ || padding > end - offset_ - amount) return false;
        value.assign(data_ + offset_, data_ + offset_ + amount);
        offset_ += amount;
        for (size_t i = 0; i < padding; ++i) if (data_[offset_ + i] != 0) return false;
        offset_ += padding;
        return true;
    }
    bool decode_value(XpcValue& out, size_t depth, size_t end) {
        if (depth > kRsdMaxXpcDepth || ++elements_ > kRsdMaxXpcElements) return false;
        uint32_t type = 0;
        if (!read_u32(end, type)) return false;
        if (type == 0x00001000) { out.type = XpcValue::Type::Null; return true; }
        if (type == XPC_TYPE_BOOL) {
            size_t start = 0;
            if (!take(4, end, start) || data_[start] > 1 || data_[start + 1] || data_[start + 2] || data_[start + 3]) return false;
            out.type = XpcValue::Type::Bool; out.bool_value = data_[start] != 0; return true;
        }
        if (type == XPC_TYPE_INT64 || type == XPC_TYPE_UINT64 || type == XPC_TYPE_DOUBLE || type == XPC_TYPE_DATE) {
            uint64_t value = 0;
            if (!read_u64(end, value)) return false;
            if (type == XPC_TYPE_INT64) {
                out.type = XpcValue::Type::Int64;
                out.signed_value = value <= static_cast<uint64_t>(std::numeric_limits<int64_t>::max())
                    ? static_cast<int64_t>(value)
                    : -1 - static_cast<int64_t>(~value);
            }
            else if (type == XPC_TYPE_UINT64) { out.type = XpcValue::Type::UInt64; out.unsigned_value = value; }
            else if (type == XPC_TYPE_DOUBLE) { out.type = XpcValue::Type::Double; out.unsigned_value = value; }
            else { out.type = XpcValue::Type::Date; out.unsigned_value = value; }
            return true;
        }
        if (type == XPC_TYPE_UUID) {
            size_t start = 0;
            if (!take(16, end, start)) return false;
            out.type = XpcValue::Type::Uuid;
            out.data_value.assign(data_ + start, data_ + start + 16);
            return true;
        }
        if (type == XPC_TYPE_STRING || type == XPC_TYPE_DATA) {
            uint32_t encoded_length = 0;
            if (!read_u32(end, encoded_length)) return false;
            const size_t max_length = type == XPC_TYPE_STRING ? kRsdMaxXpcStringBytes + 1 : kRsdMaxXpcDataBytes;
            if (encoded_length > max_length) return false;
            std::vector<uint8_t> bytes;
            if (!read_padded_bytes(encoded_length, end, bytes)) return false;
            if (type == XPC_TYPE_STRING) {
                if (bytes.empty() || bytes.back() != 0 || std::find(bytes.begin(), bytes.end() - 1, 0) != bytes.end() - 1 ||
                    !valid_utf8(bytes.data(), bytes.size() - 1)) return false;
                out.type = XpcValue::Type::String;
                out.string_value.assign(reinterpret_cast<const char*>(bytes.data()), bytes.size() - 1);
            } else {
                out.type = XpcValue::Type::Data;
                out.data_value = std::move(bytes);
            }
            return true;
        }
        if (type == XPC_TYPE_DICTIONARY || type == XPC_TYPE_ARRAY) {
            uint32_t content_length = 0;
            if (!read_u32(end, content_length) || offset_ > end || content_length > end - offset_ || content_length < 4) return false;
            const size_t content_end = offset_ + static_cast<size_t>(content_length);
            uint32_t count = 0;
            if (!read_u32(content_end, count) || count > kRsdMaxXpcElements - elements_) return false;
            if (type == XPC_TYPE_DICTIONARY) {
                out.type = XpcValue::Type::Dictionary;
                for (uint32_t i = 0; i < count; ++i) {
                    std::string key;
                    XpcValue child;
                    if (!read_key(content_end, key) || !decode_value(child, depth + 1, content_end) ||
                        !out.dictionary_value.emplace(std::move(key), std::move(child)).second) return false;
                }
                return offset_ == content_end;
            }
            out.type = XpcValue::Type::Array;
            out.array_value.reserve(count);
            for (uint32_t i = 0; i < count; ++i) {
                XpcValue child;
                if (!decode_value(child, depth + 1, content_end)) return false;
                out.array_value.push_back(std::move(child));
            }
            return offset_ == content_end;
        }
        if (type == XPC_TYPE_FILETRANSFER) {
            out.type = XpcValue::Type::FileTransfer;
            if (!read_u64(end, out.file_transfer_id)) return false;
            return decode_value(out.array_value.emplace_back(), depth + 1, end);
        }
        return false;
    }
};

static bool decode_xpc_object(const uint8_t* data, size_t length, XpcValue& out) {
    try {
        return BoundedXpcDecoder(data, length).decode(out);
    } catch (const std::bad_alloc&) {
        return false;
    } catch (const std::length_error&) {
        return false;
    }
}

enum class EnvelopeResult { Incomplete, Invalid, Complete };

static EnvelopeResult decode_xpc_envelope(const uint8_t* data, size_t length, size_t& consumed, XpcValue& out) {
    consumed = 0;
    if (!data || length > kRsdMaxRootStreamBytes) return EnvelopeResult::Invalid;
    if (length < 24) return EnvelopeResult::Incomplete;
    auto le32 = [data](size_t offset) {
        return static_cast<uint32_t>(data[offset]) | (static_cast<uint32_t>(data[offset + 1]) << 8) |
               (static_cast<uint32_t>(data[offset + 2]) << 16) | (static_cast<uint32_t>(data[offset + 3]) << 24);
    };
    auto le64 = [data](size_t offset) {
        uint64_t value = 0;
        for (size_t i = 0; i < 8; ++i) value |= static_cast<uint64_t>(data[offset + i]) << (8 * i);
        return value;
    };
    if (le32(0) != XPC_WRAPPER_MAGIC) return EnvelopeResult::Invalid;
    const uint64_t body_length = le64(8);
    if (body_length > kRsdMaxXpcObjectBytes || body_length > std::numeric_limits<size_t>::max() - 24) return EnvelopeResult::Invalid;
    const size_t total_length = 24 + static_cast<size_t>(body_length);
    if (total_length > kRsdMaxRootStreamBytes) return EnvelopeResult::Invalid;
    if (length < total_length) return EnvelopeResult::Incomplete;
    if (body_length > 0 && !decode_xpc_object(data + 24, static_cast<size_t>(body_length), out)) return EnvelopeResult::Invalid;
    consumed = total_length;
    return EnvelopeResult::Complete;
}

static const XpcValue* xpc_member(const XpcValue& value, const char* key) {
    if (value.type != XpcValue::Type::Dictionary || !key) return nullptr;
    auto it = value.dictionary_value.find(key);
    return it == value.dictionary_value.end() ? nullptr : &it->second;
}

static bool valid_service_name(const std::string& name) {
    if (name.empty() || name.size() > 255 || name.front() == '.' || name.back() == '.') return false;
    bool saw_dot = false;
    bool previous_dot = false;
    for (unsigned char c : name) {
        const bool allowed = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                             (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
        if (!allowed || (c == '.' && previous_dot)) return false;
        if (c == '.') saw_dot = true;
        previous_dot = c == '.';
    }
    return saw_dot;
}

static bool parse_port_value(const XpcValue& value, uint16_t& port) {
    uint64_t candidate = 0;
    if (value.type == XpcValue::Type::UInt64) candidate = value.unsigned_value;
    else if (value.type == XpcValue::Type::Int64) {
        if (value.signed_value < 0) return false;
        candidate = static_cast<uint64_t>(value.signed_value);
    } else if (value.type == XpcValue::Type::String) {
        const std::string& text = value.string_value;
        if (text.empty() || text.size() > 5) return false;
        for (unsigned char c : text) if (c < '0' || c > '9') return false;
        try {
            size_t parsed = 0;
            candidate = std::stoull(text, &parsed, 10);
            if (parsed != text.size()) return false;
        } catch (...) { return false; }
    } else return false;
    if (candidate == 0 || candidate > std::numeric_limits<uint16_t>::max()) return false;
    port = static_cast<uint16_t>(candidate);
    return true;
}

static bool decode_rsd_services(const XpcValue& root, std::map<std::string, RsdService>& out) {
    const XpcValue* services = xpc_member(root, "Services");
    if (!services || services->type != XpcValue::Type::Dictionary || services->dictionary_value.size() > kRsdMaxServices) return false;
    std::map<std::string, RsdService> parsed;
    for (const auto& entry : services->dictionary_value) {
        const std::string& name = entry.first;
        const XpcValue& service = entry.second;
        if (!valid_service_name(name) || service.type != XpcValue::Type::Dictionary) return false;
        const XpcValue* entitlement = xpc_member(service, "Entitlement");
        const XpcValue* port_value = xpc_member(service, "Port");
        if (!entitlement || entitlement->type != XpcValue::Type::String || entitlement->string_value.empty() ||
            entitlement->string_value.size() > kRsdMaxXpcStringBytes || !port_value) return false;
        uint16_t port = 0;
        if (!parse_port_value(*port_value, port)) return false;
        bool uses_remote_xpc = false;
        if (const XpcValue* properties = xpc_member(service, "Properties")) {
            if (properties->type != XpcValue::Type::Dictionary) return false;
            if (const XpcValue* uses = xpc_member(*properties, "UsesRemoteXPC")) {
                if (uses->type != XpcValue::Type::Bool) return false;
                uses_remote_xpc = uses->bool_value;
            }
            if (const XpcValue* features = xpc_member(*properties, "Features")) {
                if (features->type != XpcValue::Type::Array || features->array_value.size() > kRsdMaxServices) return false;
                for (const XpcValue& feature : features->array_value) {
                    if (feature.type != XpcValue::Type::String || feature.string_value.size() > kRsdMaxXpcStringBytes) return false;
                }
            }
            if (const XpcValue* version = xpc_member(*properties, "ServiceVersion")) {
                if (version->type != XpcValue::Type::Int64) return false;
            }
        }
        RsdService decoded{};
        decoded.name = name;
        decoded.port = port;
        decoded.entitlement = entitlement->string_value;
        decoded.uses_remote_xpc = uses_remote_xpc;
        if (!parsed.emplace(name, std::move(decoded)).second) return false;
    }
    out = std::move(parsed);
    return true;
}

static bool decode_rsd_response(const XpcValue& root, std::map<std::string, RsdService>& out) {
    if (root.type != XpcValue::Type::Dictionary) return false;
    const XpcValue* protocol = xpc_member(root, "MessagingProtocolVersion");
    const XpcValue* uuid = xpc_member(root, "UUID");
    const XpcValue* properties = xpc_member(root, "Properties");
    const bool valid_protocol = protocol &&
        ((protocol->type == XpcValue::Type::Int64 && protocol->signed_value >= 0) ||
         protocol->type == XpcValue::Type::UInt64);
    if (!valid_protocol || !uuid || uuid->type != XpcValue::Type::String || uuid->string_value.empty() ||
        uuid->string_value.size() > 255 || !properties || properties->type != XpcValue::Type::Dictionary) return false;
    return decode_rsd_services(root, out);
}

// ─────────────────────────────────────────────────────────────
// RsdClient Implementation
// ─────────────────────────────────────────────────────────────

static uint16_t select_service_port(const std::map<std::string, RsdService>& services, const std::string& service_name);

RsdClient::RsdClient(CdTunnel& tunnel)
    : tunnel_(tunnel), tcp_(tunnel) {
}

RsdClient::~RsdClient() {
    tcp_.close();
}

uint16_t RsdClient::get_service_port(const std::string& service_name) const {
    return select_service_port(services_, service_name);
}

static uint16_t select_service_port(const std::map<std::string, RsdService>& services, const std::string& service_name) {
    if (!valid_service_name(service_name)) return 0;
    const auto exact = services.find(service_name);
    if (exact != services.end()) return exact->second.port;

    // Preserve the three established RPK aliases, but accept one unambiguous
    // validated metadata record only. Prefix/substring matching could dispatch
    // to an unrelated service with a coincidentally similar name.
    const std::string aliases[] = {
        service_name + ".remote.trusted",
        service_name + ".shim.remote",
        service_name + ".remote"
    };
    const RsdService* selected = nullptr;
    for (const auto& alias : aliases) {
        const auto candidate = services.find(alias);
        if (candidate == services.end()) continue;
        if (selected) return 0;
        selected = &candidate->second;
    }
    return selected ? selected->port : 0;
}

static void append_u32_le(std::vector<uint8_t>& buf, uint32_t val) {
    buf.push_back(static_cast<uint8_t>(val & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 8) & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 16) & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 24) & 0xFF));
}

static void append_u64_le(std::vector<uint8_t>& buf, uint64_t val) {
    append_u32_le(buf, static_cast<uint32_t>(val & 0xFFFFFFFF));
    append_u32_le(buf, static_cast<uint32_t>((val >> 32) & 0xFFFFFFFF));
}

static std::vector<uint8_t> make_h2_frame(uint8_t type, uint8_t flags, uint32_t stream_id, const uint8_t* payload, size_t payload_len) {
    if (payload_len > kRsdMaxFramePayload || (payload_len > 0 && !payload) ||
        payload_len > std::numeric_limits<size_t>::max() - 9) return {};
    std::vector<uint8_t> frame(9 + payload_len);
    frame[0] = static_cast<uint8_t>((payload_len >> 16) & 0xFF);
    frame[1] = static_cast<uint8_t>((payload_len >> 8) & 0xFF);
    frame[2] = static_cast<uint8_t>(payload_len & 0xFF);
    frame[3] = type;
    frame[4] = flags;
    frame[5] = static_cast<uint8_t>((stream_id >> 24) & 0x7F);
    frame[6] = static_cast<uint8_t>((stream_id >> 16) & 0xFF);
    frame[7] = static_cast<uint8_t>((stream_id >> 8) & 0xFF);
    frame[8] = static_cast<uint8_t>(stream_id & 0xFF);
    if (payload && payload_len > 0) {
        std::memcpy(&frame[9], payload, payload_len);
    }
    return frame;
}

static std::vector<uint8_t> make_xpc_msg(uint32_t flags, uint64_t msg_id, const std::vector<uint8_t>& xpc_obj) {
    if (xpc_obj.size() > kRsdMaxXpcObjectBytes || xpc_obj.size() > std::numeric_limits<size_t>::max() - 24) return {};
    std::vector<uint8_t> wrapper;
    append_u32_le(wrapper, XPC_WRAPPER_MAGIC);
    append_u32_le(wrapper, flags);
    append_u64_le(wrapper, static_cast<uint64_t>(xpc_obj.size()));
    append_u64_le(wrapper, msg_id);
    if (!xpc_obj.empty()) {
        wrapper.insert(wrapper.end(), xpc_obj.begin(), xpc_obj.end());
    }
    return wrapper;
}

static std::vector<uint8_t> encode_empty_dict() {
    std::vector<uint8_t> xpc_obj;
    // Magic: 0x42133742 (LE) + Version 5 (LE)
    uint32_t magic = XPC_OBJECT_MAGIC;
    uint32_t version = XPC_OBJECT_VERSION;
    uint32_t dict_type = XPC_TYPE_DICTIONARY;
    uint32_t content_len = 4; // 4-byte count header
    uint32_t count = 0;

    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((magic >> (i * 8)) & 0xFF));
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((version >> (i * 8)) & 0xFF));
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((dict_type >> (i * 8)) & 0xFF));
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((content_len >> (i * 8)) & 0xFF));
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((count >> (i * 8)) & 0xFF));
    return xpc_obj;
}

// Encode device handshake dictionary matching Apple RemoteXPC
static std::vector<uint8_t> encode_device_handshake_dict() {
    // 1. Properties sub-dictionary
    std::vector<uint8_t> prop_content;
    uint32_t prop_entries = 2;
    for (int i = 0; i < 4; ++i) prop_content.push_back(static_cast<uint8_t>((prop_entries >> (i * 8)) & 0xFF));

    // "RemoteXPCVersionFlags" -> UInt64 0x0100000000000006
    std::string pk1 = "RemoteXPCVersionFlags";
    prop_content.insert(prop_content.end(), pk1.begin(), pk1.end());
    prop_content.push_back(0);
    while (prop_content.size() % 4 != 0) prop_content.push_back(0);

    uint32_t type_u64 = XPC_TYPE_UINT64;
    for (int i = 0; i < 4; ++i) prop_content.push_back(static_cast<uint8_t>((type_u64 >> (i * 8)) & 0xFF));
    uint64_t pv1 = 0x0100000000000006ULL;
    for (int i = 0; i < 8; ++i) prop_content.push_back(static_cast<uint8_t>((pv1 >> (i * 8)) & 0xFF));

    // "SensitivePropertiesVisible" -> Bool true
    std::string pk2 = "SensitivePropertiesVisible";
    prop_content.insert(prop_content.end(), pk2.begin(), pk2.end());
    prop_content.push_back(0);
    while (prop_content.size() % 4 != 0) prop_content.push_back(0);

    uint32_t type_bool = XPC_TYPE_BOOL;
    for (int i = 0; i < 4; ++i) prop_content.push_back(static_cast<uint8_t>((type_bool >> (i * 8)) & 0xFF));
    prop_content.push_back(1);
    prop_content.push_back(0);
    prop_content.push_back(0);
    prop_content.push_back(0);

    // 2. Services sub-dictionary (empty)
    std::vector<uint8_t> srv_content;
    uint32_t srv_entries = 0;
    for (int i = 0; i < 4; ++i) srv_content.push_back(static_cast<uint8_t>((srv_entries >> (i * 8)) & 0xFF));

    // 3. Root dictionary
    std::vector<uint8_t> root_content;
    uint32_t root_entries = 5;
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((root_entries >> (i * 8)) & 0xFF));

    // Key 1: "MessageType" -> String "Handshake"
    std::string rk1 = "MessageType";
    root_content.insert(root_content.end(), rk1.begin(), rk1.end());
    root_content.push_back(0);
    while (root_content.size() % 4 != 0) root_content.push_back(0);

    uint32_t type_str = XPC_TYPE_STRING;
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((type_str >> (i * 8)) & 0xFF));
    std::string rv1 = "Handshake";
    uint32_t rv1_len = static_cast<uint32_t>(rv1.size() + 1);
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((rv1_len >> (i * 8)) & 0xFF));
    root_content.insert(root_content.end(), rv1.begin(), rv1.end());
    root_content.push_back(0);
    while (root_content.size() % 4 != 0) root_content.push_back(0);

    // Key 2: "MessagingProtocolVersion" -> UInt64 7
    std::string rk2 = "MessagingProtocolVersion";
    root_content.insert(root_content.end(), rk2.begin(), rk2.end());
    root_content.push_back(0);
    while (root_content.size() % 4 != 0) root_content.push_back(0);

    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((type_u64 >> (i * 8)) & 0xFF));
    uint64_t rv2 = 7;
    for (int i = 0; i < 8; ++i) root_content.push_back(static_cast<uint8_t>((rv2 >> (i * 8)) & 0xFF));

    // Key 3: "UUID" -> Uuid (16 random bytes)
    std::string rk3 = "UUID";
    root_content.insert(root_content.end(), rk3.begin(), rk3.end());
    root_content.push_back(0);
    while (root_content.size() % 4 != 0) root_content.push_back(0);

    uint32_t type_uuid = XPC_TYPE_UUID;
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((type_uuid >> (i * 8)) & 0xFF));
    for (int i = 0; i < 16; ++i) root_content.push_back(static_cast<uint8_t>(rand() & 0xFF));

    // Key 4: "Properties" -> Dictionary
    std::string rk4 = "Properties";
    root_content.insert(root_content.end(), rk4.begin(), rk4.end());
    root_content.push_back(0);
    while (root_content.size() % 4 != 0) root_content.push_back(0);

    uint32_t dict_type = XPC_TYPE_DICTIONARY;
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((dict_type >> (i * 8)) & 0xFF));
    uint32_t prop_len = static_cast<uint32_t>(prop_content.size());
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((prop_len >> (i * 8)) & 0xFF));
    root_content.insert(root_content.end(), prop_content.begin(), prop_content.end());

    // Key 5: "Services" -> Dictionary
    std::string rk5 = "Services";
    root_content.insert(root_content.end(), rk5.begin(), rk5.end());
    root_content.push_back(0);
    while (root_content.size() % 4 != 0) root_content.push_back(0);

    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((dict_type >> (i * 8)) & 0xFF));
    uint32_t srv_len = static_cast<uint32_t>(srv_content.size());
    for (int i = 0; i < 4; ++i) root_content.push_back(static_cast<uint8_t>((srv_len >> (i * 8)) & 0xFF));
    root_content.insert(root_content.end(), srv_content.begin(), srv_content.end());

    // 4. Wrap with XPC Header
    std::vector<uint8_t> xpc_obj;
    uint32_t magic = XPC_OBJECT_MAGIC;
    uint32_t version = XPC_OBJECT_VERSION;
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((magic >> (i * 8)) & 0xFF));
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((version >> (i * 8)) & 0xFF));

    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((dict_type >> (i * 8)) & 0xFF));
    uint32_t root_len = static_cast<uint32_t>(root_content.size());
    for (int i = 0; i < 4; ++i) xpc_obj.push_back(static_cast<uint8_t>((root_len >> (i * 8)) & 0xFF));
    xpc_obj.insert(xpc_obj.end(), root_content.begin(), root_content.end());

    return xpc_obj;
}

rppairing_error_t RsdClient::perform_handshake(int timeout_ms) {
    if (timeout_ms <= 0 || timeout_ms > 60'000) return RPPAIRING_E_INVALID_ARG;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);

    // Send the HTTP/2 preface and the established RemoteXPC channel setup.
    if (!tcp_.send(reinterpret_cast<const uint8_t*>(HTTP2_PREFACE), sizeof(HTTP2_PREFACE))) return RPPAIRING_E_CONN_FAILED;
    const uint8_t settings_payload[12] = {0x00, 0x03, 0x00, 0x00, 0x00, 0x64, 0x00, 0x04, 0x00, 0x10, 0x00, 0x00};
    const std::vector<uint8_t> settings = make_h2_frame(H2_FRAME_SETTINGS, H2_FLAG_NONE, H2_STREAM_CONTROL, settings_payload, sizeof(settings_payload));
    const uint8_t window_payload[4] = {0x00, 0x0F, 0x00, 0x01};
    const std::vector<uint8_t> window = make_h2_frame(H2_FRAME_WINDOW_UPDATE, H2_FLAG_NONE, H2_STREAM_CONTROL, window_payload, sizeof(window_payload));
    const std::vector<uint8_t> open_root = make_h2_frame(H2_FRAME_HEADERS, H2_FLAG_END_HEADERS, H2_STREAM_ROOT, nullptr, 0);
    const std::vector<uint8_t> open_reply = make_h2_frame(H2_FRAME_HEADERS, H2_FLAG_END_HEADERS, H2_STREAM_REPLY, nullptr, 0);
    const auto send_frame = [this](const std::vector<uint8_t>& frame) {
        return !frame.empty() && tcp_.send(frame.data(), frame.size());
    };
    if (!send_frame(settings) || !send_frame(window) || !send_frame(open_root)) return RPPAIRING_E_CONN_FAILED;

    const std::vector<uint8_t> empty_message = make_xpc_msg(XPC_FLAG_ALWAYS_SET, 1, encode_empty_dict());
    const std::vector<uint8_t> empty_frame = make_h2_frame(H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT,
                                                          empty_message.data(), empty_message.size());
    if (!send_frame(empty_frame) || !send_frame(open_reply)) return RPPAIRING_E_CONN_FAILED;
    const std::vector<uint8_t> init_message = make_xpc_msg(XPC_FLAG_INIT_HANDSHAKE | XPC_FLAG_ALWAYS_SET, 1, {});
    const std::vector<uint8_t> init_frame = make_h2_frame(H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_REPLY,
                                                          init_message.data(), init_message.size());
    const std::vector<uint8_t> channel_message = make_xpc_msg(XPC_FLAG_CHANNEL_INIT, 1, {});
    const std::vector<uint8_t> channel_frame = make_h2_frame(H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT,
                                                             channel_message.data(), channel_message.size());
    const std::vector<uint8_t> handshake_message = make_xpc_msg(XPC_FLAG_DATA | XPC_FLAG_ALWAYS_SET, 1,
                                                                 encode_device_handshake_dict());
    const std::vector<uint8_t> handshake_frame = make_h2_frame(H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT,
                                                               handshake_message.data(), handshake_message.size());
    if (!send_frame(init_frame) || !send_frame(channel_frame) || !send_frame(handshake_frame)) return RPPAIRING_E_CONN_FAILED;

    std::array<uint8_t, kRsdMaxFramePayload> frame_payload{};
    std::array<uint8_t, 9> encoded_header{};
    std::vector<uint8_t> root_stream;
    size_t aggregate_bytes = 0;
    size_t frames = 0;
    H2SequenceState sequence{};
    while (true) {
        if (frames >= kRsdMaxFrames) return RPPAIRING_E_INVALID_ARG;
        const int remaining = deadline_remaining_ms(deadline, std::chrono::steady_clock::now());
        if (remaining <= 0) return RPPAIRING_E_TIMEOUT;
        size_t received_header = 0;
        const TcpReceiveResult header_result = tcp_.recv_exact_status(encoded_header.data(), encoded_header.size(), remaining, &received_header);
        if (header_result == TcpReceiveResult::Timeout) return RPPAIRING_E_TIMEOUT;
        if (header_result == TcpReceiveResult::PartialTimeout) return RPPAIRING_E_MALFORMED_MESSAGE;
        if (header_result == TcpReceiveResult::Disconnected) return RPPAIRING_E_CONN_FAILED;
        if (header_result != TcpReceiveResult::Complete) return RPPAIRING_E_INVALID_ARG;

        H2FrameHeader header{};
        if (!parse_h2_frame_header(encoded_header.data(), encoded_header.size(), header)) return RPPAIRING_E_MALFORMED_MESSAGE;
        if (!accept_h2_sequence(sequence, header)) return RPPAIRING_E_MALFORMED_MESSAGE;
        if (header.length > frame_payload.size()) return RPPAIRING_E_MALFORMED_MESSAGE;
        size_t received_payload = 0;
        if (header.length > 0) {
            const TcpReceiveResult payload_result = tcp_.recv_exact_status(frame_payload.data(), header.length,
                deadline_remaining_ms(deadline, std::chrono::steady_clock::now()), &received_payload);
            if (payload_result == TcpReceiveResult::Timeout) return RPPAIRING_E_TIMEOUT;
            if (payload_result == TcpReceiveResult::PartialTimeout) return RPPAIRING_E_MALFORMED_MESSAGE;
            if (payload_result == TcpReceiveResult::Disconnected) return RPPAIRING_E_CONN_FAILED;
            if (payload_result != TcpReceiveResult::Complete) return RPPAIRING_E_INVALID_ARG;
        }
        size_t after_header = 0;
        size_t after_payload = 0;
        if (!bounded_size_add(aggregate_bytes, 9, kRsdMaxAggregateBytes, after_header) ||
            !bounded_size_add(after_header, header.length, kRsdMaxAggregateBytes, after_payload)) return RPPAIRING_E_INVALID_ARG;
        aggregate_bytes = after_payload;
        if (!consume_rsd_frame_budget(frames)) return RPPAIRING_E_INVALID_ARG;
        if (!validate_h2_frame_payload(header, frame_payload.data(), header.length)) return RPPAIRING_E_MALFORMED_MESSAGE;

        if (header.type == H2_FRAME_SETTINGS && !(header.flags & H2_FLAG_ACK)) {
            const std::vector<uint8_t> ack = make_h2_frame(H2_FRAME_SETTINGS, H2_FLAG_ACK, H2_STREAM_CONTROL, nullptr, 0);
            if (!send_frame(ack)) return RPPAIRING_E_CONN_FAILED;
        } else if (header.type == 3 || header.type == 7) { // reset or GOAWAY
            return RPPAIRING_E_CONN_FAILED;
        } else if (header.type == H2_FRAME_DATA && header.stream_id == H2_STREAM_ROOT) {
            size_t offset = 0;
            size_t content_length = header.length;
            if (header.flags & 0x08) {
                const size_t padding = frame_payload[0];
                offset = 1;
                content_length -= 1 + padding;
            }
            size_t next_root_size = 0;
            if (!bounded_size_add(root_stream.size(), content_length, kRsdMaxRootStreamBytes, next_root_size)) {
                return RPPAIRING_E_INVALID_ARG;
            }
            try {
                root_stream.insert(root_stream.end(), frame_payload.begin() + offset,
                                   frame_payload.begin() + offset + content_length);
            } catch (const std::bad_alloc&) {
                return RPPAIRING_E_UNAVAILABLE;
            } catch (const std::length_error&) {
                return RPPAIRING_E_INVALID_ARG;
            }
            if (root_stream.size() != next_root_size) return RPPAIRING_E_UNKNOWN_ERROR;

            size_t consumed_total = 0;
            while (consumed_total < root_stream.size()) {
                size_t consumed = 0;
                XpcValue response;
                const EnvelopeResult envelope = decode_xpc_envelope(root_stream.data() + consumed_total,
                    root_stream.size() - consumed_total, consumed, response);
                if (envelope == EnvelopeResult::Incomplete) break;
                if (envelope == EnvelopeResult::Invalid || consumed == 0) return RPPAIRING_E_MALFORMED_MESSAGE;
                consumed_total += consumed;
                if (response.type != XpcValue::Type::Dictionary) {
                    if (consumed == 24) continue; // Empty channel-control XPC wrapper.
                    return RPPAIRING_E_MALFORMED_MESSAGE;
                }
                const XpcValue* services_value = xpc_member(response, "Services");
                if (!services_value) continue;

                std::map<std::string, RsdService> candidate;
                if (!decode_rsd_response(response, candidate)) return RPPAIRING_E_MALFORMED_MESSAGE;
                services_.swap(candidate); // Publish the complete validated snapshot atomically.
                return RPPAIRING_E_SUCCESS;
            }
            if (consumed_total > 0) root_stream.erase(root_stream.begin(), root_stream.begin() + consumed_total);
            if (root_stream.size() > kRsdMaxRootStreamBytes) return RPPAIRING_E_INVALID_ARG;
            if ((header.flags & H2_FLAG_END_STREAM) && !root_stream.empty()) return RPPAIRING_E_MALFORMED_MESSAGE;
            if (header.flags & H2_FLAG_END_STREAM) return RPPAIRING_E_MALFORMED_MESSAGE;
        }
    }
    return RPPAIRING_E_INVALID_ARG; // frame-count budget exhausted
}

rppairing_error_t RsdClient::connect(const std::string& server_ip6, uint16_t rsd_port, int timeout_ms) {
    if (server_ip6.empty() || rsd_port == 0 || timeout_ms <= 0 || timeout_ms > 60'000) return RPPAIRING_E_INVALID_ARG;
    if (!tcp_.connect(server_ip6, rsd_port, timeout_ms)) {
        return RPPAIRING_E_CONN_FAILED;
    }
    const rppairing_error_t result = perform_handshake(timeout_ms);
    if (result != RPPAIRING_E_SUCCESS) tcp_.close();
    return result;
}

} // namespace rppairing

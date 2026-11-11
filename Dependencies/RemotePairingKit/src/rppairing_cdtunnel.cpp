//
//  rppairing_cdtunnel.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#include "rppairing_cdtunnel.h"
#include "rppairing_tcp.h"
#include <arpa/inet.h>
#include <algorithm>
#include <cstring>
#include <string>
#include <sstream>
#include <iostream>
#include <limits>
#include <new>
#include <set>
#include <stdexcept>
#include <array>

namespace rppairing {

static const char CDTUNNEL_MAGIC[8] = {'C', 'D', 'T', 'u', 'n', 'n', 'e', 'l'};

struct ParsedTunnelHandshake {
    std::string client_address;
    std::string client_netmask;
    std::string server_address;
    uint16_t server_rsd_port = 0;
    uint32_t mtu = 0;
};

class BoundedHandshakeJsonParser {
public:
    explicit BoundedHandshakeJsonParser(const std::string& input) : input_(input) {}

    bool parse(ParsedTunnelHandshake& output) {
        if (input_.empty() || input_.size() > UINT16_MAX) return false;
        skip_space();
        if (!consume('{')) return false;
        std::set<std::string> keys;
        size_t fields = 0;
        bool first = true;
        while (true) {
            skip_space();
            if (consume('}')) break;
            if (!first && !consume(',')) return false;
            skip_space();
            std::string key;
            if (!parse_string(key, false) || ++fields > 64 || !keys.insert(key).second) return false;
            skip_space();
            if (!consume(':')) return false;
            skip_space();
            if (key == "address" || key == "serverAddress" || key == "netmask") {
                std::string value;
                if (!parse_string(value, false)) return false;
                if (key == "address") output.client_address = std::move(value);
                else if (key == "serverAddress") output.server_address = std::move(value);
                else output.client_netmask = std::move(value);
            } else if (key == "serverRSDPort" || key == "mtu") {
                uint64_t value = 0;
                if (!parse_unsigned(value)) return false;
                if (key == "serverRSDPort") {
                    if (value == 0 || value > UINT16_MAX) return false;
                    output.server_rsd_port = static_cast<uint16_t>(value);
                } else {
                    if (value <= kIpv6HeaderLength + kTcpHeaderLength || value > UINT16_MAX) return false;
                    output.mtu = static_cast<uint32_t>(value);
                }
            } else if (!skip_value(1)) {
                return false;
            }
            skip_space();
            if (peek() == '}') continue;
            first = false;
        }
        skip_space();
        uint8_t client[16] = {};
        uint8_t server[16] = {};
        return position_ == input_.size() && !output.client_address.empty() && !output.server_address.empty() &&
               output.client_address.size() < sizeof(client) * 4 && output.server_address.size() < sizeof(server) * 4 &&
               output.client_netmask.size() < 64 &&
               inet_pton(AF_INET6, output.client_address.c_str(), client) == 1 &&
               inet_pton(AF_INET6, output.server_address.c_str(), server) == 1 &&
               output.server_rsd_port > 0 && output.mtu > 60;
    }

private:
    const std::string& input_;
    size_t position_ = 0;
    size_t values_ = 0;

    char peek() const { return position_ < input_.size() ? input_[position_] : '\0'; }
    void skip_space() {
        while (position_ < input_.size() && (input_[position_] == ' ' || input_[position_] == '\t' ||
               input_[position_] == '\r' || input_[position_] == '\n')) ++position_;
    }
    bool consume(char expected) {
        if (peek() != expected) return false;
        ++position_;
        return true;
    }
    static bool hex_digit(char value) {
        return (value >= '0' && value <= '9') || (value >= 'a' && value <= 'f') || (value >= 'A' && value <= 'F');
    }
    bool parse_string(std::string& output, bool allow_escaped_metadata) {
        if (!consume('"')) return false;
        output.clear();
        while (position_ < input_.size()) {
            const unsigned char c = static_cast<unsigned char>(input_[position_++]);
            if (c == '"') return true;
            if (c < 0x20) return false;
            if (c == '\\') {
                if (!allow_escaped_metadata || position_ >= input_.size()) return false;
                const char escape = input_[position_++];
                if (escape == 'u') {
                    if (input_.size() - position_ < 4) return false;
                    for (size_t i = 0; i < 4; ++i) if (!hex_digit(input_[position_ + i])) return false;
                    position_ += 4;
                } else if (escape != '"' && escape != '\\' && escape != '/' && escape != 'b' && escape != 'f' &&
                           escape != 'n' && escape != 'r' && escape != 't') return false;
                continue;
            }
            output.push_back(static_cast<char>(c));
            if (output.size() > 4096) return false;
        }
        return false;
    }
    bool parse_unsigned(uint64_t& value) {
        if (peek() < '0' || peek() > '9') return false;
        if (peek() == '0' && position_ + 1 < input_.size() && input_[position_ + 1] >= '0' && input_[position_ + 1] <= '9') return false;
        uint64_t candidate = 0;
        do {
            const uint8_t digit = static_cast<uint8_t>(input_[position_] - '0');
            if (candidate > (std::numeric_limits<uint64_t>::max() - digit) / 10) return false;
            candidate = candidate * 10 + digit;
            ++position_;
        } while (position_ < input_.size() && input_[position_] >= '0' && input_[position_] <= '9');
        value = candidate;
        return true;
    }
    bool skip_number() {
        if (peek() == '-') ++position_;
        if (peek() == '0') ++position_;
        else {
            if (peek() < '1' || peek() > '9') return false;
            while (peek() >= '0' && peek() <= '9') ++position_;
        }
        if (peek() == '.') {
            ++position_;
            if (peek() < '0' || peek() > '9') return false;
            while (peek() >= '0' && peek() <= '9') ++position_;
        }
        if (peek() == 'e' || peek() == 'E') {
            ++position_;
            if (peek() == '+' || peek() == '-') ++position_;
            if (peek() < '0' || peek() > '9') return false;
            while (peek() >= '0' && peek() <= '9') ++position_;
        }
        return true;
    }
    bool skip_value(size_t depth) {
        if (depth > 8 || ++values_ > 256) return false;
        if (peek() == '"') {
            std::string ignored;
            return parse_string(ignored, true);
        }
        if (consume('{')) {
            std::set<std::string> keys;
            size_t count = 0;
            bool first = true;
            while (true) {
                skip_space();
                if (consume('}')) return true;
                if (!first && !consume(',')) return false;
                skip_space();
                std::string key;
                if (!parse_string(key, false) || ++count > 64 || !keys.insert(key).second) return false;
                skip_space();
                if (!consume(':')) return false;
                skip_space();
                if (!skip_value(depth + 1)) return false;
                skip_space();
                if (peek() == '}') continue;
                first = false;
            }
        }
        if (consume('[')) {
            size_t count = 0;
            bool first = true;
            while (true) {
                skip_space();
                if (consume(']')) return true;
                if (!first && !consume(',')) return false;
                skip_space();
                if (++count > 256 || !skip_value(depth + 1)) return false;
                skip_space();
                if (peek() == ']') continue;
                first = false;
            }
        }
        if (input_.compare(position_, 4, "true") == 0) { position_ += 4; return true; }
        if (input_.compare(position_, 5, "false") == 0) { position_ += 5; return true; }
        if (input_.compare(position_, 4, "null") == 0) { position_ += 4; return true; }
        return skip_number();
    }
};

static bool parse_cdtunnel_handshake_json(const std::string& json, ParsedTunnelHandshake& output) {
    ParsedTunnelHandshake candidate{};
    try {
        if (!BoundedHandshakeJsonParser(json).parse(candidate)) return false;
    } catch (const std::bad_alloc&) {
        return false;
    } catch (const std::length_error&) {
        return false;
    }
    output = std::move(candidate);
    return true;
}

CdTunnel::CdTunnel() {
    std::memset(&info_, 0, sizeof(info_));
}

CdTunnel::~CdTunnel() {
    close();
}

int CdTunnel::receive_transport(uint8_t* buffer, size_t length, int timeout_ms) {
    return tls_client_.recv(buffer, length, timeout_ms);
}

TlsTransferResult CdTunnel::send_transport_until(
    const uint8_t* buffer,
    size_t length,
    std::chrono::steady_clock::time_point deadline
) {
    return tls_client_.send_until(buffer, length, deadline);
}

void CdTunnel::interrupt_transport() {
    tls_client_.interrupt();
}

void CdTunnel::disconnect_transport() {
    tls_client_.disconnect();
}

void CdTunnel::mark_transport_established() {
    transport_interrupted_.store(false);
    transport_established_.store(true);
    connection_in_progress_.store(false);
}

void CdTunnel::mark_connection_usable() {
    connection_usable_.store(true);
}

void CdTunnel::interrupt_transport_once() noexcept {
    if ((transport_established_.load() || connection_in_progress_.load()) && !transport_interrupted_.exchange(true)) {
        try {
            interrupt_transport();
        } catch (...) {
            // Invalidation remains terminal even if the best-effort wakeup fails.
        }
    }
}

void CdTunnel::disconnect_transport_once() noexcept {
    if (transport_established_.exchange(false)) {
        transport_interrupted_.store(true);
        try {
            disconnect_transport();
        } catch (...) {
            // Do not replace an operation's primary error with cleanup failure.
        }
    }
}

void CdTunnel::invalidate_connection() noexcept {
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        connection_generation_.fetch_add(1);
        connection_usable_.store(false);
        reader_running_.store(false);
    }
    interrupt_transport_once();
}

void CdTunnel::close() {
    bool was_active = false;
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        was_active = connection_in_progress_.load() || transport_established_.load();
        connection_generation_.fetch_add(1);
        connection_usable_.store(false);
        reader_running_.store(false);
    }
    if (was_active) interrupt_transport_once();

    {
        std::lock_guard<std::mutex> close_lock(close_mutex_);
        if (reader_thread_.joinable()) reader_thread_.join();
    }

    {
        std::scoped_lock io_lock(send_mutex_, receive_mutex_);
        disconnect_transport_once();
        connection_in_progress_.store(false);
    }
    notify_streams_disconnected();
    {
        std::lock_guard<std::mutex> s_lock(streams_mutex_);
        streams_.clear();
    }
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        std::memset(&info_, 0, sizeof(info_));
    }
}

rppairing_error_t CdTunnel::connect(
    const char* host,
    uint16_t port,
    const uint8_t* psk,
    size_t psk_len,
    rppairing_tunnel_info_t* out_info,
    int timeout_ms
) {
    if (!host || host[0] == '\0' || port == 0 || !psk || psk_len == 0 || timeout_ms <= 0 ||
        timeout_ms > kTcpMaximumBlockingDurationMs) return RPPAIRING_E_INVALID_ARG;
    std::lock_guard<std::mutex> connect_lock(connect_mutex_);
    close();

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    uint64_t attempt_generation = 0;
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        attempt_generation = connection_generation_.fetch_add(1) + 1;
        connection_in_progress_.store(true);
        connection_usable_.store(false);
        transport_interrupted_.store(false);
    }

    std::scoped_lock io_lock(send_mutex_, receive_mutex_);

    const uint64_t tls_interrupt_generation = tls_client_.interrupt_generation();
    const TlsOperationStatus tls_status = tls_client_.connect_until(
        host, port, psk, psk_len, deadline, &connection_generation_, attempt_generation, tls_interrupt_generation
    );
    if (tls_status != TlsOperationStatus::Complete) {
        {
            std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
            connection_in_progress_.store(false);
        }
        if (tls_status == TlsOperationStatus::TimedOut) return RPPAIRING_E_TIMEOUT;
        if (tls_status == TlsOperationStatus::Cancelled || tls_status == TlsOperationStatus::Disconnected) return RPPAIRING_E_CONN_FAILED;
        if (tls_status == TlsOperationStatus::InvalidArgument) return RPPAIRING_E_INVALID_ARG;
        return RPPAIRING_E_SSL_ERROR;
    }

    bool stale_attempt = false;
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        stale_attempt = connection_generation_.load() != attempt_generation;
        if (!stale_attempt) mark_transport_established();
        else connection_in_progress_.store(false);
    }
    if (stale_attempt) {
        tls_client_.disconnect();
        return RPPAIRING_E_CONN_FAILED;
    }

    // Send CDTunnel handshake request: "CDTunnel" (8B) + 2B BE length + JSON
    std::string req_json = "{\"type\":\"clientHandshakeRequest\",\"mtu\":16000}";
    if (req_json.size() > std::numeric_limits<uint16_t>::max()) {
        disconnect_transport_once();
        return RPPAIRING_E_INVALID_ARG;
    }
    uint16_t len = static_cast<uint16_t>(req_json.size());

    std::vector<uint8_t> frame;
    frame.insert(frame.end(), CDTUNNEL_MAGIC, CDTUNNEL_MAGIC + 8);
    frame.push_back(static_cast<uint8_t>((len >> 8) & 0xFF));
    frame.push_back(static_cast<uint8_t>(len & 0xFF));
    frame.insert(frame.end(), req_json.begin(), req_json.end());

    const TlsTransferResult handshake_send = send_transport_until(frame.data(), frame.size(), deadline);
    if (handshake_send.status != TlsOperationStatus::Complete || handshake_send.completed_bytes != frame.size() ||
        std::chrono::steady_clock::now() >= deadline) {
        disconnect_transport_once();
        if (handshake_send.status == TlsOperationStatus::TimedOut || std::chrono::steady_clock::now() >= deadline) return RPPAIRING_E_TIMEOUT;
        if (handshake_send.status == TlsOperationStatus::Cancelled || handshake_send.status == TlsOperationStatus::Disconnected) return RPPAIRING_E_CONN_FAILED;
        return RPPAIRING_E_TUNNEL_FAILED;
    }

    // Read CDTunnel handshake response: 10-byte header
    uint8_t header[10];
    size_t received = 0;
    const PacketReceiveStatus header_status = receive_exact_until(header, sizeof(header), deadline, &received);
    if (header_status != PacketReceiveStatus::Complete || std::memcmp(header, CDTUNNEL_MAGIC, 8) != 0) {
        disconnect_transport_once();
        if (header_status == PacketReceiveStatus::Timeout || header_status == PacketReceiveStatus::PartialTimeout) return RPPAIRING_E_TIMEOUT;
        if (header_status == PacketReceiveStatus::Disconnected) return RPPAIRING_E_CONN_FAILED;
        return RPPAIRING_E_TUNNEL_FAILED;
    }

    uint16_t resp_len = (static_cast<uint16_t>(header[8]) << 8) | static_cast<uint16_t>(header[9]);
    std::vector<uint8_t> body(resp_len);
    const PacketReceiveStatus body_status = receive_exact_until(body.data(), resp_len, deadline, &received);
    if (body_status != PacketReceiveStatus::Complete) {
        disconnect_transport_once();
        if (body_status == PacketReceiveStatus::Timeout || body_status == PacketReceiveStatus::PartialTimeout) return RPPAIRING_E_TIMEOUT;
        if (body_status == PacketReceiveStatus::Disconnected) return RPPAIRING_E_CONN_FAILED;
        return RPPAIRING_E_TUNNEL_FAILED;
    }

    const std::string resp_json(body.begin(), body.end());
    ParsedTunnelHandshake handshake{};
    if (!parse_cdtunnel_handshake_json(resp_json, handshake)) {
        disconnect_transport_once();
        return RPPAIRING_E_MALFORMED_MESSAGE;
    }

    if (std::chrono::steady_clock::now() >= deadline) {
        disconnect_transport_once();
        return RPPAIRING_E_TIMEOUT;
    }

    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        if (connection_generation_.load() != attempt_generation) {
            disconnect_transport_once();
            return RPPAIRING_E_CONN_FAILED;
        }
        std::memset(&info_, 0, sizeof(info_));
        std::strncpy(info_.client_address, handshake.client_address.c_str(), sizeof(info_.client_address) - 1);
        std::strncpy(info_.client_netmask, handshake.client_netmask.c_str(), sizeof(info_.client_netmask) - 1);
        std::strncpy(info_.server_address, handshake.server_address.c_str(), sizeof(info_.server_address) - 1);
        info_.server_rsd_port = handshake.server_rsd_port;
        info_.mtu = handshake.mtu;
        if (out_info) *out_info = info_;
        mark_connection_usable();
    }

    return RPPAIRING_E_SUCCESS;
}

rppairing_error_t CdTunnel::send_packet(const uint8_t* packet, size_t len) {
    std::lock_guard<std::mutex> lock(send_mutex_);
    if (!is_open()) return RPPAIRING_E_CONN_FAILED;
    if (!packet || len < kIpv6HeaderLength || len > kIpv6HeaderLength + UINT16_MAX || (packet[0] >> 4) != 6) {
        return RPPAIRING_E_INVALID_ARG;
    }
    const size_t declared_payload = (static_cast<size_t>(packet[4]) << 8) | packet[5];
    if (declared_payload != len - kIpv6HeaderLength) return RPPAIRING_E_MALFORMED_MESSAGE;
    const uint64_t send_generation = connection_generation_.load();
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(kTlsDefaultSendTimeoutMs);
    const TlsTransferResult result = send_transport_until(packet, len, deadline);
    if (result.status != TlsOperationStatus::Complete || result.completed_bytes != len ||
        std::chrono::steady_clock::now() >= deadline) {
        invalidate_connection();
        if (result.status == TlsOperationStatus::TimedOut || std::chrono::steady_clock::now() >= deadline) return RPPAIRING_E_TIMEOUT;
        if (result.status == TlsOperationStatus::Cancelled || result.status == TlsOperationStatus::Disconnected) return RPPAIRING_E_CONN_FAILED;
        return RPPAIRING_E_TUNNEL_FAILED;
    }
    if (!is_open() || connection_generation_.load() != send_generation) return RPPAIRING_E_CONN_FAILED;
    return RPPAIRING_E_SUCCESS;
}

CdTunnel::PacketReceiveStatus CdTunnel::receive_exact_until(
    uint8_t* buffer,
    size_t length,
    std::chrono::steady_clock::time_point deadline,
    size_t* out_received
) {
    if (out_received) *out_received = 0;
    if (length > 0 && !buffer) return PacketReceiveStatus::InvalidArgument;

    size_t total = 0;
    while (total < length) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            if (out_received) *out_received = total;
            return total == 0 ? PacketReceiveStatus::Timeout : PacketReceiveStatus::PartialTimeout;
        }
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
        const int remaining_ms = static_cast<int>(std::max<int64_t>(1, std::min<int64_t>(remaining, kTcpMaximumBlockingDurationMs)));
        const size_t requested = length - total;
        const int result = receive_transport(buffer + total, requested, remaining_ms);
        if (result < 0) {
            if (out_received) *out_received = total;
            return PacketReceiveStatus::Disconnected;
        }
        if (result == 0) {
            if (out_received) *out_received = total;
            return total == 0 ? PacketReceiveStatus::Timeout : PacketReceiveStatus::PartialTimeout;
        }
        if (static_cast<size_t>(result) > requested) {
            if (out_received) *out_received = total;
            return PacketReceiveStatus::InvalidArgument;
        }
        total += static_cast<size_t>(result);
    }
    if (out_received) *out_received = total;
    return PacketReceiveStatus::Complete;
}

rppairing_error_t CdTunnel::recv_packet(uint8_t* buf, size_t buf_len, size_t* out_received, int timeout_ms) {
    if (out_received) *out_received = 0;
    if (!is_open()) return RPPAIRING_E_CONN_FAILED;

    if (!buf || buf_len < kIpv6HeaderLength || timeout_ms < 0 || timeout_ms > kTcpMaximumBlockingDurationMs) return RPPAIRING_E_INVALID_ARG;
    if (reader_running_.load()) return RPPAIRING_E_UNAVAILABLE;
    const uint64_t receive_generation = connection_generation_.load();
    std::lock_guard<std::mutex> receive_lock(receive_mutex_);
    if (!is_open() || connection_generation_.load() != receive_generation) return RPPAIRING_E_CONN_FAILED;
    if (reader_running_.load()) return RPPAIRING_E_UNAVAILABLE;

    static constexpr size_t kMaximumIpv6Packet = kIpv6HeaderLength + UINT16_MAX;
    std::array<uint8_t, kMaximumIpv6Packet> packet{};
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    size_t consumed = 0;
    const PacketReceiveStatus header_status = receive_exact_until(packet.data(), kIpv6HeaderLength, deadline, &consumed);
    if (header_status != PacketReceiveStatus::Complete) {
        if (consumed != 0 || header_status != PacketReceiveStatus::Timeout) invalidate_connection();
        if (header_status == PacketReceiveStatus::Timeout || header_status == PacketReceiveStatus::PartialTimeout) return RPPAIRING_E_TIMEOUT;
        if (header_status == PacketReceiveStatus::Disconnected) return RPPAIRING_E_TUNNEL_FAILED;
        return RPPAIRING_E_UNKNOWN_ERROR;
    }
    if ((packet[0] >> 4) != 6 || packet[6] != 6) {
        invalidate_connection();
        return RPPAIRING_E_MALFORMED_MESSAGE;
    }

    const uint16_t payload_len = (static_cast<uint16_t>(packet[4]) << 8) | static_cast<uint16_t>(packet[5]);
    if (payload_len < kTcpHeaderLength) {
        invalidate_connection();
        return RPPAIRING_E_MALFORMED_MESSAGE;
    }
    const size_t total_packet_len = kIpv6HeaderLength + static_cast<size_t>(payload_len);

    if (total_packet_len > buf_len) {
        invalidate_connection();
        return RPPAIRING_E_INVALID_ARG;
    }

    if (payload_len > 0) {
        consumed = 0;
        const PacketReceiveStatus payload_status = receive_exact_until(
            packet.data() + kIpv6HeaderLength,
            payload_len,
            deadline,
            &consumed
        );
        if (payload_status != PacketReceiveStatus::Complete) {
            invalidate_connection();
            if (payload_status == PacketReceiveStatus::Timeout || payload_status == PacketReceiveStatus::PartialTimeout) return RPPAIRING_E_TIMEOUT;
            if (payload_status == PacketReceiveStatus::Disconnected) return RPPAIRING_E_TUNNEL_FAILED;
            return RPPAIRING_E_UNKNOWN_ERROR;
        }
    }

    if (!is_open() || connection_generation_.load() != receive_generation) return RPPAIRING_E_CONN_FAILED;

    std::memcpy(buf, packet.data(), total_packet_len);
    if (out_received) {
        *out_received = total_packet_len;
    }
    return RPPAIRING_E_SUCCESS;
}

void CdTunnel::register_stream(uint16_t local_port, VirtualTcpStream* stream) {
    std::lock_guard<std::mutex> lifecycle_lock(close_mutex_);
    if (!stream || !is_open()) return;
    bool start_reader = false;
    {
        std::lock_guard<std::mutex> lock(streams_mutex_);
        streams_[local_port] = stream;
        if (!reader_thread_.joinable()) {
            reader_running_ = true;
            start_reader = true;
        }
    }
    if (start_reader) {
        try {
            reader_thread_ = std::thread(&CdTunnel::reader_loop, this);
        } catch (...) {
            reader_running_ = false;
            invalidate_connection();
            notify_streams_disconnected();
        }
    }
}

void CdTunnel::unregister_stream(uint16_t local_port) {
    std::lock_guard<std::mutex> lock(streams_mutex_);
    streams_.erase(local_port);
}

void CdTunnel::notify_streams_disconnected() noexcept {
    try {
        std::lock_guard<std::mutex> lock(streams_mutex_);
        for (auto& pair : streams_) {
            if (pair.second) pair.second->handle_incoming_packet(nullptr, 0);
        }
    } catch (...) {
        // Notification is best-effort; connection invalidation remains terminal.
    }
}

void CdTunnel::reader_loop() {
    std::lock_guard<std::mutex> receive_lock(receive_mutex_);
    if (!is_open()) {
        reader_running_ = false;
        return;
    }
    std::vector<uint8_t> rx_buf;
    static constexpr size_t kMaximumPendingIpv6Packet = kIpv6HeaderLength + UINT16_MAX;
    static constexpr size_t kReadChunkLength = 16384;
    static constexpr size_t kMaximumBufferedIpv6Bytes = kMaximumPendingIpv6Packet + kReadChunkLength;
    try {
        rx_buf.reserve(kMaximumBufferedIpv6Bytes);
    } catch (const std::bad_alloc&) {
        invalidate_connection();
        notify_streams_disconnected();
        return;
    }
    size_t rx_offset = 0;
    uint8_t read_chunk[kReadChunkLength];

    while (reader_running_) {
        // 1. Process all fully-formed IPv6 packets in the accumulation buffer
        while ((rx_buf.size() - rx_offset) >= kIpv6HeaderLength) {
            const uint8_t* cur_packet = rx_buf.data() + rx_offset;
            if ((cur_packet[0] >> 4) != 6) {
                invalidate_connection();
                notify_streams_disconnected();
                return;
            }

            uint16_t payload_len = (static_cast<uint16_t>(cur_packet[4]) << 8) | static_cast<uint16_t>(cur_packet[5]);
            size_t total_packet_len = kIpv6HeaderLength + payload_len;
            if (total_packet_len > kMaximumPendingIpv6Packet) {
                invalidate_connection();
                notify_streams_disconnected();
                return;
            }

            if ((rx_buf.size() - rx_offset) < total_packet_len) {
                // Incomplete packet in buffer — wait for more bytes from socket
                break;
            }

            if (total_packet_len >= 60 && cur_packet[6] == 6) {
                uint16_t in_dst_port = (static_cast<uint16_t>(cur_packet[42]) << 8) | cur_packet[43];
                std::lock_guard<std::mutex> lock(streams_mutex_);
                auto it = streams_.find(in_dst_port);
                if (it != streams_.end() && it->second) {
                    // Unregister/destruction waits for this borrow to finish.
                    it->second->handle_incoming_packet(cur_packet, total_packet_len);
                }
            }

            if (!is_open()) {
                notify_streams_disconnected();
                reader_running_ = false;
                break;
            }

            rx_offset += total_packet_len;
        }

        // Compact buffer when offset passes threshold to keep memory footprint low with zero per-packet copies
        if (rx_offset > 0) {
            rx_buf.erase(rx_buf.begin(), rx_buf.begin() + rx_offset);
            rx_offset = 0;
        }

        if (!reader_running_) break;

        // 2. Event-driven blocking read from TLS socket (timeout_ms = -1, zero polling)
        int bytes_read = receive_transport(read_chunk, sizeof(read_chunk), -1);
        if (bytes_read < 0) {
            if (!reader_running_) {
                if (!is_open()) notify_streams_disconnected();
                break;
            }
            std::cout << "[librppairing] [CdTunnel] Socket closed or fatal read error in reader loop. Terminating." << std::endl;
            invalidate_connection();
            notify_streams_disconnected();
            break;
        }

        if (bytes_read == 0) {
            if (!reader_running_) break;
            invalidate_connection();
            notify_streams_disconnected();
            break;
        }

        // 3. Append newly arrived bytes into accumulation buffer
        const size_t incoming = static_cast<size_t>(bytes_read);
        if (incoming > sizeof(read_chunk) || rx_buf.size() > kMaximumBufferedIpv6Bytes ||
            incoming > kMaximumBufferedIpv6Bytes - rx_buf.size()) {
            invalidate_connection();
            notify_streams_disconnected();
            break;
        }
        try {
            rx_buf.insert(rx_buf.end(), read_chunk, read_chunk + incoming);
        } catch (const std::bad_alloc&) {
            invalidate_connection();
            notify_streams_disconnected();
            break;
        } catch (const std::length_error&) {
            invalidate_connection();
            notify_streams_disconnected();
            break;
        }
    }
    reader_running_ = false;
}

} // namespace rppairing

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
#include <vector>

namespace rppairing {

static const char CDTUNNEL_MAGIC[8] = {'C', 'D', 'T', 'u', 'n', 'n', 'e', 'l'};

namespace {
thread_local const CdTunnel* active_reader_tunnel = nullptr;
thread_local const void* active_stream_callback_registration = nullptr;
thread_local const CdTunnel* active_stream_callback_tunnel = nullptr;

class ReaderThreadScope final {
public:
    explicit ReaderThreadScope(const CdTunnel* tunnel) : previous_(active_reader_tunnel) {
        active_reader_tunnel = tunnel;
    }
    ~ReaderThreadScope() { active_reader_tunnel = previous_; }

private:
    const CdTunnel* previous_;
};

class StreamCallbackScope final {
public:
    StreamCallbackScope(const CdTunnel* tunnel, const void* registration)
        : previous_tunnel_(active_stream_callback_tunnel),
          previous_registration_(active_stream_callback_registration) {
        active_stream_callback_tunnel = tunnel;
        active_stream_callback_registration = registration;
    }
    ~StreamCallbackScope() {
        active_stream_callback_tunnel = previous_tunnel_;
        active_stream_callback_registration = previous_registration_;
    }

private:
    const CdTunnel* previous_tunnel_;
    const void* previous_registration_;
};
} // namespace

struct ParsedTunnelHandshake {
    std::string client_address;
    std::string client_netmask;
    std::string server_address;
    uint16_t server_rsd_port = 0;
    uint32_t mtu = 0;
};

struct CdTunnel::LifetimeState {
    explicit LifetimeState(CdTunnel* value) : owner(value) {}

    std::mutex mutex;
    std::condition_variable drained;
    CdTunnel* owner = nullptr;
    size_t active_calls = 0;
    bool shutting_down = false;
};

CdTunnel::LifetimeLease::LifetimeLease(std::shared_ptr<LifetimeState> state, bool allow_shutdown)
    : state_(std::move(state)) {
    if (!state_) return;
    std::lock_guard<std::mutex> lock(state_->mutex);
    if (!state_->owner || (state_->shutting_down && !allow_shutdown)) return;
    ++state_->active_calls;
    tunnel_ = state_->owner;
}

CdTunnel::LifetimeLease::~LifetimeLease() {
    if (!state_ || !tunnel_) return;
    std::lock_guard<std::mutex> lock(state_->mutex);
    if (state_->active_calls > 0) --state_->active_calls;
    if (state_->active_calls == 0) state_->drained.notify_all();
    tunnel_ = nullptr;
}

struct CdTunnel::StreamRegistration {
    StreamRegistration(CdTunnel* parent, VirtualTcpStream* value)
        : owner(parent), stream(value) {}

    std::mutex mutex;
    std::condition_variable drained;
    CdTunnel* owner = nullptr;
    VirtualTcpStream* stream = nullptr;
    size_t active_leases = 0;
    bool retiring = false;
    bool close_retirement = false;
    bool disconnect_notified = false;
};

class CdTunnel::StreamLease final {
public:
    StreamLease() = default;

    StreamLease(const std::shared_ptr<StreamRegistration>& registration, bool terminal_notification,
                bool allow_retiring = false) {
        if (!registration) return;
        std::lock_guard<std::mutex> lock(registration->mutex);
        if ((registration->retiring && (!terminal_notification || !allow_retiring)) || !registration->stream ||
            (terminal_notification && registration->disconnect_notified)) return;
        if (terminal_notification) registration->disconnect_notified = true;
        ++registration->active_leases;
        registration_ = registration;
        stream_ = registration->stream;
    }

    ~StreamLease() { release(); }

    StreamLease(const StreamLease&) = delete;
    StreamLease& operator=(const StreamLease&) = delete;

    StreamLease(StreamLease&& other) noexcept
        : registration_(std::move(other.registration_)), stream_(other.stream_) {
        other.stream_ = nullptr;
    }

    StreamLease& operator=(StreamLease&& other) noexcept {
        if (this == &other) return *this;
        release();
        registration_ = std::move(other.registration_);
        stream_ = other.stream_;
        other.stream_ = nullptr;
        return *this;
    }

    explicit operator bool() const { return stream_ != nullptr; }
    VirtualTcpStream* get() const { return stream_; }
    const void* registration_identity() const { return registration_.get(); }

    bool admit() const {
        if (!registration_ || !stream_) return false;
        std::lock_guard<std::mutex> lock(registration_->mutex);
        return !registration_->retiring && registration_->stream == stream_;
    }

private:
    void release() noexcept {
        if (!registration_) return;
        CdTunnel* owner = nullptr;
        bool erase_retired = false;
        {
            std::lock_guard<std::mutex> lock(registration_->mutex);
            if (registration_->active_leases > 0) --registration_->active_leases;
            if (registration_->active_leases == 0) {
                if (registration_->retiring && !registration_->close_retirement) {
                    registration_->stream = nullptr;
                    owner = registration_->owner;
                    erase_retired = owner != nullptr;
                }
                registration_->drained.notify_all();
            }
        }
        if (erase_retired) owner->erase_stream_registration(registration_);
        registration_.reset();
        stream_ = nullptr;
    }

    std::shared_ptr<StreamRegistration> registration_;
    VirtualTcpStream* stream_ = nullptr;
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

CdTunnel::CdTunnel() : lifetime_(std::make_shared<LifetimeState>(this)) {
    std::memset(&info_, 0, sizeof(info_));
}

CdTunnel::~CdTunnel() {
    {
        std::lock_guard<std::mutex> lock(lifetime_->mutex);
        lifetime_->shutting_down = true;
    }
    try { close(); } catch (...) { }
    std::unique_lock<std::mutex> lifetime_lock(lifetime_->mutex);
    lifetime_->drained.wait(lifetime_lock, [this] { return lifetime_->active_calls == 0; });
    lifetime_->owner = nullptr;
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

bool CdTunnel::copy_info(rppairing_tunnel_info_t* out_info) const {
    if (!out_info) return false;
    std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
    if (!connection_usable_.load()) {
        std::memset(out_info, 0, sizeof(*out_info));
        return false;
    }
    *out_info = info_;
    return true;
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
        // Serialize shutdown retirement with the final dispatch admission
        // check. This also prevents the reader's disconnect path from claiming
        // a notification before close takes ownership of terminal delivery.
        std::lock_guard<std::mutex> registry_lock(streams_mutex_);
        for (const auto& entry : streams_) {
            std::lock_guard<std::mutex> registration_lock(entry.second->mutex);
            entry.second->retiring = true;
            entry.second->close_retirement = true;
        }
    }
    if (was_active) interrupt_transport_once();

    // Do not contend for close_mutex_ from the reader: an external closer may
    // be responsible for joining this thread. Invalidation and interruption
    // are already complete; an external closer completes teardown.
    if (active_reader_tunnel == this || active_stream_callback_tunnel == this) return;

    std::thread reader_to_join;
    {
        std::unique_lock<std::mutex> close_lock(close_mutex_);
        close_condition_.wait(close_lock, [this] { return !close_finalizing_; });
        close_finalizing_ = true;
        if (reader_thread_.joinable()) {
            if (reader_thread_.get_id() == std::this_thread::get_id()) {
                close_finalizing_ = false;
                close_lock.unlock();
                close_condition_.notify_all();
                return;
            }
            reader_to_join = std::move(reader_thread_);
        }
    }

    const auto finish_close = [this] {
        {
            std::lock_guard<std::mutex> close_lock(close_mutex_);
            close_finalizing_ = false;
        }
        close_condition_.notify_all();
    };

    if (reader_to_join.joinable()) {
#if defined(RPPAIRING_TESTING)
        reader_join_waiting();
#endif
        try {
            // No lifecycle, registry, state or transport lock is held while
            // waiting. A reader hook that re-enters registration can observe
            // terminal invalidation and return without a join/lock cycle.
            reader_to_join.join();
        } catch (...) {
            {
                std::lock_guard<std::mutex> close_lock(close_mutex_);
                if (!reader_thread_.joinable()) reader_thread_ = std::move(reader_to_join);
                close_finalizing_ = false;
            }
            close_condition_.notify_all();
            return;
        }
    }

    try {
        // Drain public send/receive borrowers before stream notifications and
        // before releasing TLS resources. Reader dispatch no longer holds the
        // receive mutex, and the reader itself has already been joined.
        {
            std::scoped_lock io_lock(send_mutex_, receive_mutex_);
        }
        {
            std::lock_guard<std::mutex> registry_lock(streams_mutex_);
            for (const auto& entry : streams_) {
                std::lock_guard<std::mutex> registration_lock(entry.second->mutex);
                entry.second->retiring = true;
            }
        }

        // Keep registrations discoverable while terminal callbacks and any
        // concurrent stream destructors synchronize through their leases.
        notify_streams_disconnected(true);

        while (true) {
            std::shared_ptr<StreamRegistration> registration;
            {
                std::lock_guard<std::mutex> registry_lock(streams_mutex_);
                if (streams_.empty()) break;
                registration = streams_.begin()->second;
                std::lock_guard<std::mutex> registration_lock(registration->mutex);
                registration->retiring = true;
                registration->close_retirement = true;
            }
            (void)retire_stream(registration);
            erase_stream_registration(registration);
        }

        {
            std::scoped_lock io_lock(send_mutex_, receive_mutex_);
            disconnect_transport_once();
            connection_in_progress_.store(false);
        }
        {
            std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
            std::memset(&info_, 0, sizeof(info_));
        }
    } catch (...) {
        finish_close();
        throw;
    }
    finish_close();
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
        if (tls_status == TlsOperationStatus::Unavailable) return RPPAIRING_E_UNAVAILABLE;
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

bool CdTunnel::register_stream(uint16_t local_port, VirtualTcpStream* stream) {
    if (!stream || local_port == 0) return false;

    std::unique_lock<std::mutex> lifecycle_lock(close_mutex_);
    std::shared_ptr<StreamRegistration> registration;
    try {
        registration = std::make_shared<StreamRegistration>(this, stream);
    } catch (...) {
        return false;
    }

    bool start_reader = false;
    {
        // Serialize the admission check with terminal invalidation. A
        // registration that wins this state lock is ordered before close;
        // one that loses is rejected and cannot enter the terminal registry.
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        if (!is_open()) return false;
        try {
            std::lock_guard<std::mutex> registry_lock(streams_mutex_);
            for (const auto& entry : streams_) {
                std::lock_guard<std::mutex> registration_lock(entry.second->mutex);
                if (entry.second->stream == stream) return false;
            }
            const auto inserted = streams_.emplace(local_port, registration);
            if (!inserted.second) return false;
            if (!reader_thread_.joinable()) {
                reader_running_ = true;
                start_reader = true;
            }
        } catch (...) {
            return false;
        }
    }

    if (start_reader) {
        try {
            reader_thread_ = std::thread(&CdTunnel::reader_loop, this);
        } catch (...) {
            reader_running_ = false;
            unregister_stream(local_port);
            invalidate_connection();
            notify_streams_disconnected();
            return false;
        }
    }
    return true;
}

void CdTunnel::unregister_stream(uint16_t local_port) {
    std::shared_ptr<StreamRegistration> registration;
    {
        std::lock_guard<std::mutex> registry_lock(streams_mutex_);
        const auto it = streams_.find(local_port);
        if (it == streams_.end()) return;
        registration = it->second;
        std::lock_guard<std::mutex> registration_lock(registration->mutex);
        registration->retiring = true;
    }
    if (retire_stream(registration)) erase_stream_registration(registration);
}

void CdTunnel::unregister_stream_instance(VirtualTcpStream* stream) {
    if (!stream) return;
    while (true) {
        std::shared_ptr<StreamRegistration> registration;
        {
            std::lock_guard<std::mutex> registry_lock(streams_mutex_);
            for (const auto& entry : streams_) {
                const auto& candidate = entry.second;
                std::lock_guard<std::mutex> registration_lock(candidate->mutex);
                if (candidate->stream == stream) {
                    candidate->retiring = true;
                    registration = candidate;
                    break;
                }
            }
        }
        if (!registration) return;
        if (!retire_stream(registration)) return;
        erase_stream_registration(registration);
    }
}

size_t CdTunnel::active_stream_count() const {
    std::lock_guard<std::mutex> registry_lock(streams_mutex_);
    size_t count = 0;
    for (const auto& entry : streams_) {
        std::lock_guard<std::mutex> registration_lock(entry.second->mutex);
        if (!entry.second->retiring && entry.second->stream) ++count;
    }
    return count;
}

bool CdTunnel::retire_stream(const std::shared_ptr<StreamRegistration>& registration) {
    if (!registration) return true;
    std::unique_lock<std::mutex> lock(registration->mutex);
    registration->retiring = true;
    if (active_stream_callback_registration == registration.get()) return false;
    registration->drained.wait(lock, [&registration] { return registration->active_leases == 0; });
    registration->stream = nullptr;
    return true;
}

void CdTunnel::erase_stream_registration(const std::shared_ptr<StreamRegistration>& registration) noexcept {
    if (!registration) return;
    std::lock_guard<std::mutex> registry_lock(streams_mutex_);
    for (auto it = streams_.begin(); it != streams_.end();) {
        if (it->second == registration) it = streams_.erase(it);
        else ++it;
    }
}

void CdTunnel::notify_streams_disconnected(bool allow_retiring) noexcept {
    try {
        std::vector<std::pair<uint16_t, std::shared_ptr<StreamRegistration>>> snapshot;
        {
            std::lock_guard<std::mutex> registry_lock(streams_mutex_);
            snapshot.reserve(streams_.size());
            for (const auto& pair : streams_) snapshot.emplace_back(pair.first, pair.second);
        }
        std::sort(snapshot.begin(), snapshot.end(), [](const auto& left, const auto& right) {
            return left.first < right.first;
        });

        for (const auto& pair : snapshot) {
            StreamLease lease(pair.second, true, allow_retiring);
            if (!lease) continue;
            StreamCallbackScope callback_scope(this, pair.second.get());
#if defined(RPPAIRING_TESTING)
            before_stream_notification_callback(pair.first);
#endif
            lease.get()->handle_incoming_packet(nullptr, 0);
        }
    } catch (...) {
        // Notification is best-effort; connection invalidation remains terminal.
    }
}

void CdTunnel::dispatch_stream_packet(
    uint16_t destination_port,
    const uint8_t* packet,
    size_t packet_length,
    uint64_t reader_generation
) {
#if defined(RPPAIRING_TESTING)
    before_stream_dispatch_lookup(destination_port);
#endif

    StreamLease lease;
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        if (!connection_usable_.load() || connection_generation_.load() != reader_generation) return;

        std::lock_guard<std::mutex> registry_lock(streams_mutex_);
        const auto it = streams_.find(destination_port);
        if (it == streams_.end()) return;
        lease = StreamLease(it->second, false);
    }
    if (!lease) return;

    StreamCallbackScope lease_scope(this, lease.registration_identity());

#if defined(RPPAIRING_TESTING)
    before_stream_dispatch_admission(destination_port);
#endif

    // This state+registration check is the admission linearization point. If
    // invalidation or retirement wins either lock first, no callback is
    // admitted. Once this check succeeds, the callback may begin after
    // invalidation; the lease pins the stream and close joins the reader.
    {
        std::lock_guard<std::mutex> state_lock(connection_state_mutex_);
        if (!connection_usable_.load() || connection_generation_.load() != reader_generation || !lease.admit()) return;
    }

#if defined(RPPAIRING_TESTING)
    before_stream_dispatch_callback(destination_port);
#endif
    lease.get()->handle_incoming_packet(packet, packet_length);
}

void CdTunnel::reader_loop() try {
    ReaderThreadScope reader_scope(this);
    const uint64_t reader_generation = connection_generation_.load();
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

    while (reader_running_ && connection_generation_.load() == reader_generation) {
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
                dispatch_stream_packet(in_dst_port, cur_packet, total_packet_len, reader_generation);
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
        int bytes_read = -1;
        {
            // Serialize only the blocking transport read with recv_packet and
            // connect. Never retain this transport lock while parsing or
            // invoking a stream method.
            std::lock_guard<std::mutex> receive_lock(receive_mutex_);
            if (!reader_running_ || !is_open() || connection_generation_.load() != reader_generation) break;
            bytes_read = receive_transport(read_chunk, sizeof(read_chunk), -1);
        }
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
} catch (...) {
    // No exception may escape the native reader thread and terminate the host.
    reader_running_ = false;
    invalidate_connection();
    notify_streams_disconnected();
}

} // namespace rppairing

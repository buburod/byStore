//
//  rppairing_tls_psk.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#include "rppairing_tls_psk.h"
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <limits>
#include <algorithm>
#include <cstdio>
#include <new>
#include <openssl/crypto.h>
#include <openssl/obj_mac.h>

namespace rppairing {

namespace {

#if defined(RPPAIRING_TESTING)
thread_local TlsTestFault tls_test_fault = TlsTestFault::None;

static bool consume_test_fault(TlsTestFault expected) {
    if (tls_test_fault != expected) return false;
    tls_test_fault = TlsTestFault::None;
    return true;
}
#else
static bool consume_test_fault(TlsTestFault) { return false; }
#endif

static constexpr const char* kAllowedPskCiphers =
    "PSK-AES256-CBC-SHA384:PSK-AES128-CBC-SHA";

static bool accepted_tls_negotiation(SSL* ssl) {
    if (!ssl || SSL_version(ssl) != TLS1_2_VERSION) return false;
    const SSL_CIPHER* cipher = SSL_get_current_cipher(ssl);
    if (!cipher) return false;
    const char* name = SSL_CIPHER_get_name(cipher);
    if (!name || (std::strcmp(name, "PSK-AES256-CBC-SHA384") != 0 &&
                  std::strcmp(name, "PSK-AES128-CBC-SHA") != 0)) return false;
    // The exact allow-list is the protocol contract; these negotiated NIDs
    // provide an additional check that the selected suite is PSK-authenticated.
    return SSL_CIPHER_get_kx_nid(cipher) == NID_kx_psk &&
           SSL_CIPHER_get_auth_nid(cipher) == NID_auth_psk;
}

static int remaining_poll_ms(std::chrono::steady_clock::time_point deadline) {
    const auto now = std::chrono::steady_clock::now();
    if (now >= deadline) return 0;
    const auto remaining = deadline - now;
    auto milliseconds = std::chrono::duration_cast<std::chrono::milliseconds>(remaining);
    if (milliseconds < remaining) ++milliseconds;
    return static_cast<int>(std::min<int64_t>(milliseconds.count(), std::numeric_limits<int>::max()));
}

static unsigned int psk_client_cb(
    SSL* ssl,
    const char* /*hint*/,
    char* identity,
    unsigned int max_identity_len,
    unsigned char* psk,
    unsigned int max_psk_len
) {
    TlsPskClient* self = reinterpret_cast<TlsPskClient*>(SSL_get_app_data(ssl));
    if (!self || !identity || max_identity_len == 0 || !psk || max_psk_len == 0) return 0;
    // Pinned Pairing's TLS-PSK protocol intentionally uses an empty identity.
    identity[0] = '\0';
    const auto& key = self->psk();
    if (key.empty() || key.size() > kTlsMaximumPskLength || key.size() > max_psk_len ||
        key.size() > std::numeric_limits<unsigned int>::max()) return 0;

    std::memcpy(psk, key.data(), key.size());
    return static_cast<unsigned int>(key.size());
}

static bool is_peer_disconnect_error(int error) {
    return error == ECONNRESET || error == EPIPE || error == ENOTCONN || error == ECONNABORTED;
}

static TlsOperationStatus classify_ssl_failure(int ssl_error, int system_error) {
    if (ssl_error == SSL_ERROR_ZERO_RETURN) return TlsOperationStatus::Disconnected;
    if (ssl_error == SSL_ERROR_SYSCALL) {
        return system_error == 0 || is_peer_disconnect_error(system_error)
            ? TlsOperationStatus::Disconnected
            : TlsOperationStatus::SocketError;
    }
    return TlsOperationStatus::TLSFailure;
}

} // namespace

#if defined(RPPAIRING_TESTING)
void set_tls_test_fault(TlsTestFault fault) {
    tls_test_fault = fault;
}

unsigned int invoke_psk_callback_for_test(
    TlsPskClient& client,
    const uint8_t* key,
    size_t key_length,
    char* identity,
    unsigned int identity_capacity,
    unsigned char* output_key,
    unsigned int key_capacity
) {
    client.clear_psk();
    if (key && key_length > 0 && key_length <= kTlsMaximumPskLength) {
        try {
            client.psk_.assign(key, key + key_length);
        } catch (...) {
            return 0;
        }
    }
    SSL_CTX* context = SSL_CTX_new(TLS_method());
    if (!context) {
        client.clear_psk();
        return 0;
    }
    SSL* ssl = SSL_new(context);
    if (!ssl || SSL_set_app_data(ssl, &client) != 1) {
        if (ssl) SSL_free(ssl);
        SSL_CTX_free(context);
        client.clear_psk();
        return 0;
    }
    const unsigned int result = psk_client_cb(
        ssl, nullptr, identity, identity_capacity, output_key, key_capacity
    );
    SSL_free(ssl);
    SSL_CTX_free(context);
    client.clear_psk();
    return result;
}
#endif

TlsPskClient::TlsPskClient() = default;

TlsPskClient::~TlsPskClient() {
    try { disconnect(); } catch (...) { }
}

bool TlsPskClient::connect(
    const char* host,
    uint16_t port,
    const uint8_t* psk,
    size_t psk_len,
    int timeout_ms
) {
    if (timeout_ms <= 0 || timeout_ms > kTlsDefaultSendTimeoutMs) return false;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    const uint64_t expected_interrupt_generation = interrupt_generation_.load();
    const TlsOperationStatus result = connect_until(
        host, port, psk, psk_len, deadline, nullptr, 0, expected_interrupt_generation
    );
    if (result != TlsOperationStatus::Complete) return false;
    if (interrupt_generation_.load() != expected_interrupt_generation) {
        disconnect();
        return false;
    }
    return true;
}

TlsOperationStatus TlsPskClient::connect_until(
    const char* host,
    uint16_t port,
    const uint8_t* psk,
    size_t psk_len,
    std::chrono::steady_clock::time_point deadline,
    const std::atomic<uint64_t>* owner_generation,
    uint64_t expected_owner_generation,
    uint64_t expected_interrupt_generation
) {
    if (!host || host[0] == '\0' || port == 0 || !psk || psk_len == 0 ||
        psk_len > kTlsMaximumPskLength ||
        deadline == std::chrono::steady_clock::time_point::max()) {
        return TlsOperationStatus::InvalidArgument;
    }

    if (expected_interrupt_generation == UINT64_MAX) {
        expected_interrupt_generation = interrupt_generation_.load();
    }
    std::lock_guard<std::mutex> connect_lock(connect_mutex_);
    if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
        return TlsOperationStatus::Cancelled;
    }
    connection_generation_.fetch_add(1);
    stop_and_cleanup();
    if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
        return TlsOperationStatus::Cancelled;
    }
    std::unique_lock<std::shared_mutex> lifetime_lock(lifetime_mutex_);
    std::unique_lock<std::mutex> io_lock(ssl_io_mutex_);

    if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
        return TlsOperationStatus::Cancelled;
    }
    if (std::chrono::steady_clock::now() >= deadline) return TlsOperationStatus::TimedOut;

    try {
        psk_.assign(psk, psk + psk_len);
    } catch (const std::bad_alloc&) {
        disconnect_locked();
        return TlsOperationStatus::Unavailable;
    } catch (...) {
        disconnect_locked();
        return TlsOperationStatus::TLSFailure;
    }

    struct addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    char port_str[16] = {};
    const int port_length = std::snprintf(port_str, sizeof(port_str), "%u", static_cast<unsigned>(port));
    if (port_length <= 0 || static_cast<size_t>(port_length) >= sizeof(port_str)) {
        disconnect_locked();
        return TlsOperationStatus::InvalidArgument;
    }

    // getaddrinfo is a synchronous system resolver and has no portable
    // cancellation API. The monotonic budget starts before it; the deadline
    // is checked immediately after it returns and bounds every socket/TLS wait.
    struct addrinfo* results = nullptr;
    const int resolve_result = getaddrinfo(host, port_str, &hints, &results);
    if (resolve_result != 0 || !results) {
        if (results) freeaddrinfo(results);
        disconnect_locked();
        return cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)
            ? TlsOperationStatus::Cancelled
            : (std::chrono::steady_clock::now() >= deadline
                ? TlsOperationStatus::TimedOut
                : TlsOperationStatus::SocketError);
    }
    if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
        freeaddrinfo(results);
        disconnect_locked();
        return TlsOperationStatus::Cancelled;
    }
    if (std::chrono::steady_clock::now() >= deadline) {
        freeaddrinfo(results);
        disconnect_locked();
        return TlsOperationStatus::TimedOut;
    }

    bool tcp_connected = false;
    TlsOperationStatus last_socket_status = TlsOperationStatus::SocketError;
    for (struct addrinfo* address = results; address; address = address->ai_next) {
        if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
            last_socket_status = TlsOperationStatus::Cancelled;
            break;
        }
        if (std::chrono::steady_clock::now() >= deadline) {
            last_socket_status = TlsOperationStatus::TimedOut;
            break;
        }

        const int sock = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
        if (sock == kInvalidSocket) continue;

        publish_socket(sock);
        const int flags = fcntl(sock, F_GETFL, 0);
        if (flags < 0 || fcntl(sock, F_SETFL, flags | O_NONBLOCK) < 0) {
            last_socket_status = TlsOperationStatus::SocketError;
            close_socket_locked();
            continue;
        }

        const int connect_result = ::connect(sock, address->ai_addr, address->ai_addrlen);
        if (connect_result == 0) {
            tcp_connected = true;
        } else if (errno == EINPROGRESS || errno == EWOULDBLOCK || errno == EALREADY || errno == EINTR) {
            last_socket_status = wait_for_socket(
                sock,
                POLLOUT,
                deadline,
                expected_interrupt_generation,
                owner_generation,
                expected_owner_generation
            );
            if (last_socket_status == TlsOperationStatus::Complete) {
                int socket_error = 0;
                socklen_t socket_error_length = sizeof(socket_error);
                if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &socket_error, &socket_error_length) == 0 && socket_error == 0) {
                    tcp_connected = true;
                } else {
                    last_socket_status = TlsOperationStatus::SocketError;
                }
            }
        } else {
            last_socket_status = TlsOperationStatus::SocketError;
        }

        if (tcp_connected) {
            int enabled = 1;
            setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled));
#ifdef SO_NOSIGPIPE
            setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
#endif
            int buffer_size = kSocketBufferSize;
            setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &buffer_size, sizeof(buffer_size));
            setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &buffer_size, sizeof(buffer_size));
            break;
        }

        close_socket_locked();
        if (last_socket_status == TlsOperationStatus::TimedOut || last_socket_status == TlsOperationStatus::Cancelled) break;
    }
    freeaddrinfo(results);

    if (!tcp_connected) {
        disconnect_locked();
        if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
            return TlsOperationStatus::Cancelled;
        }
        if (std::chrono::steady_clock::now() >= deadline) return TlsOperationStatus::TimedOut;
        return last_socket_status;
    }

    if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
        disconnect_locked();
        return TlsOperationStatus::Cancelled;
    }
    if (std::chrono::steady_clock::now() >= deadline) {
        disconnect_locked();
        return TlsOperationStatus::TimedOut;
    }

    ctx_ = consume_test_fault(TlsTestFault::ContextAllocation) ? nullptr : SSL_CTX_new(TLS_client_method());
    if (!ctx_) {
        disconnect_locked();
        return TlsOperationStatus::Unavailable;
    }
    if (consume_test_fault(TlsTestFault::MinimumVersionSetter) ||
        SSL_CTX_set_min_proto_version(ctx_, TLS1_2_VERSION) != 1) {
        disconnect_locked();
        return TlsOperationStatus::TLSFailure;
    }
    if (consume_test_fault(TlsTestFault::MaximumVersionSetter) ||
        SSL_CTX_set_max_proto_version(ctx_, TLS1_2_VERSION) != 1) {
        disconnect_locked();
        return TlsOperationStatus::TLSFailure;
    }
    if (consume_test_fault(TlsTestFault::CipherListSetter) ||
        SSL_CTX_set_cipher_list(ctx_, kAllowedPskCiphers) != 1) {
        disconnect_locked();
        return TlsOperationStatus::TLSFailure;
    }
    // SSL_CTX_set_psk_client_callback returns void in supported OpenSSL APIs;
    // its behavior is exercised by the required-PSK handshake and callback tests.
    SSL_CTX_set_psk_client_callback(ctx_, psk_client_cb);

    ssl_ = consume_test_fault(TlsTestFault::SSLAllocation) ? nullptr : SSL_new(ctx_);
    if (!ssl_) {
        disconnect_locked();
        return TlsOperationStatus::Unavailable;
    }
    if (SSL_set_app_data(ssl_, this) != 1 ||
        consume_test_fault(TlsTestFault::SocketBinding) || SSL_set_fd(ssl_, fd_) != 1) {
        disconnect_locked();
        return TlsOperationStatus::TLSFailure;
    }

    for (;;) {
        if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
            disconnect_locked();
            return TlsOperationStatus::Cancelled;
        }
        if (std::chrono::steady_clock::now() >= deadline) {
            disconnect_locked();
            return TlsOperationStatus::TimedOut;
        }

        errno = 0;
        const int connect_result_tls = SSL_connect(ssl_);
        const int system_error = errno;
        if (connect_result_tls == 1) {
            if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
                disconnect_locked();
                return TlsOperationStatus::Cancelled;
            }
            if (std::chrono::steady_clock::now() >= deadline) {
                disconnect_locked();
                return TlsOperationStatus::TimedOut;
            }
            if (!accepted_tls_negotiation(ssl_) ||
                consume_test_fault(TlsTestFault::UnexpectedVersion) ||
                consume_test_fault(TlsTestFault::UnexpectedCipher)) {
                disconnect_locked();
                return TlsOperationStatus::TLSFailure;
            }
            connected_.store(true);
            return TlsOperationStatus::Complete;
        }

        // SSL_get_error must immediately interpret the preceding SSL call.
        const int ssl_error = SSL_get_error(ssl_, connect_result_tls);
        if (ssl_error == SSL_ERROR_WANT_READ || ssl_error == SSL_ERROR_WANT_WRITE) {
            const short wanted_event = ssl_error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT;
            const TlsOperationStatus wait_status = wait_for_socket(
                fd_,
                wanted_event,
                deadline,
                expected_interrupt_generation,
                owner_generation,
                expected_owner_generation
            );
            if (wait_status == TlsOperationStatus::Complete) continue;
            disconnect_locked();
            return wait_status;
        }

        const TlsOperationStatus failure = classify_ssl_failure(ssl_error, system_error);
        disconnect_locked();
        return failure;
    }
}

void TlsPskClient::publish_socket(int fd) {
    std::lock_guard<std::mutex> lock(fd_mutex_);
    fd_ = fd;
}

void TlsPskClient::close_socket_locked() {
    int socket_to_close = kInvalidSocket;
    {
        std::lock_guard<std::mutex> lock(fd_mutex_);
        socket_to_close = fd_;
        fd_ = kInvalidSocket;
        if (socket_to_close != kInvalidSocket) close(socket_to_close);
    }
}

void TlsPskClient::disconnect_locked() {
    if (ssl_) {
        // The socket is nonblocking, so this is a best-effort single shutdown
        // step; it cannot wait indefinitely for peer close_notify.
        SSL_shutdown(ssl_);
        SSL_free(ssl_);
        ssl_ = nullptr;
    }
    if (ctx_) {
        SSL_CTX_free(ctx_);
        ctx_ = nullptr;
    }
    close_socket_locked();
    clear_psk();
}

void TlsPskClient::clear_psk() noexcept {
    if (!psk_.empty()) OPENSSL_cleanse(psk_.data(), psk_.size());
    psk_.clear();
}

void TlsPskClient::stop_and_cleanup() {
    connected_.store(false);
    {
        std::lock_guard<std::mutex> lock(fd_mutex_);
        if (fd_ != kInvalidSocket) shutdown(fd_, SHUT_RDWR);
    }
    std::unique_lock<std::shared_mutex> lifetime_lock(lifetime_mutex_);
    std::lock_guard<std::mutex> io_lock(ssl_io_mutex_);
    disconnect_locked();
}

void TlsPskClient::disconnect() {
    interrupt();
    stop_and_cleanup();
}

void TlsPskClient::interrupt() {
    interrupt_generation_.fetch_add(1);
    connection_generation_.fetch_add(1);
    connected_.store(false);
    std::lock_guard<std::mutex> lock(fd_mutex_);
    if (fd_ != kInvalidSocket) shutdown(fd_, SHUT_RDWR);
}

bool TlsPskClient::is_connected() const {
    return connected_.load();
}

int TlsPskClient::negotiated_version() const {
    std::shared_lock<std::shared_mutex> lifetime_lock(lifetime_mutex_);
    std::lock_guard<std::mutex> io_lock(ssl_io_mutex_);
    return connected_.load() && ssl_ ? SSL_version(ssl_) : 0;
}

std::string TlsPskClient::negotiated_cipher() const {
    std::shared_lock<std::shared_mutex> lifetime_lock(lifetime_mutex_);
    std::lock_guard<std::mutex> io_lock(ssl_io_mutex_);
    if (!connected_.load() || !ssl_) return {};
    const SSL_CIPHER* cipher = SSL_get_current_cipher(ssl_);
    const char* name = cipher ? SSL_CIPHER_get_name(cipher) : nullptr;
    return name ? name : "";
}

void TlsPskClient::mark_unusable() {
    connected_.store(false);
    std::lock_guard<std::mutex> lock(fd_mutex_);
    if (fd_ != kInvalidSocket) shutdown(fd_, SHUT_RDWR);
}

bool TlsPskClient::cancelled(
    uint64_t expected_interrupt_generation,
    const std::atomic<uint64_t>* owner_generation,
    uint64_t expected_owner_generation
) const {
    return interrupt_generation_.load() != expected_interrupt_generation ||
           (owner_generation && owner_generation->load() != expected_owner_generation);
}

TlsOperationStatus TlsPskClient::wait_for_socket(
    int fd,
    short events,
    std::chrono::steady_clock::time_point deadline,
    uint64_t expected_interrupt_generation,
    const std::atomic<uint64_t>* owner_generation,
    uint64_t expected_owner_generation
) const {
    for (;;) {
        if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
            return TlsOperationStatus::Cancelled;
        }
        const bool unbounded_wait = deadline == std::chrono::steady_clock::time_point::max();
        const int wait_ms = unbounded_wait ? -1 : remaining_poll_ms(deadline);
        if (!unbounded_wait && wait_ms == 0) return TlsOperationStatus::TimedOut;

        struct pollfd descriptor{};
        descriptor.fd = fd;
        descriptor.events = events;
        const int poll_result = poll(&descriptor, 1, wait_ms);
        if (poll_result == 0) return TlsOperationStatus::TimedOut;
        if (poll_result < 0) {
            if (errno == EINTR) continue; // Recompute remaining time from the same deadline.
            return TlsOperationStatus::SocketError;
        }
        if (cancelled(expected_interrupt_generation, owner_generation, expected_owner_generation)) {
            return TlsOperationStatus::Cancelled;
        }
        if (std::chrono::steady_clock::now() >= deadline) return TlsOperationStatus::TimedOut;
        if (descriptor.revents & POLLNVAL) return TlsOperationStatus::SocketError;
        if (descriptor.revents & POLLERR) {
            int socket_error = 0;
            socklen_t socket_error_length = sizeof(socket_error);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socket_error, &socket_error_length) != 0) {
                return TlsOperationStatus::SocketError;
            }
            return is_peer_disconnect_error(socket_error) ? TlsOperationStatus::Disconnected : TlsOperationStatus::SocketError;
        }
        if ((events & POLLIN) && (descriptor.revents & POLLIN)) return TlsOperationStatus::Complete;
        if ((events & POLLOUT) && (descriptor.revents & POLLOUT) && !(descriptor.revents & POLLHUP)) {
            return TlsOperationStatus::Complete;
        }
        if (descriptor.revents & POLLHUP) return TlsOperationStatus::Disconnected;
        return TlsOperationStatus::SocketError;
    }
}

int TlsPskClient::send(const uint8_t* data, size_t len) {
    const TlsTransferResult result = send(data, len, kTlsDefaultSendTimeoutMs);
    if (result.status != TlsOperationStatus::Complete || result.completed_bytes > static_cast<size_t>(std::numeric_limits<int>::max())) {
        return -1;
    }
    return static_cast<int>(result.completed_bytes);
}

TlsTransferResult TlsPskClient::send(const uint8_t* data, size_t len, int timeout_ms) {
    if (timeout_ms <= 0 || timeout_ms > kTlsDefaultSendTimeoutMs) {
        return {TlsOperationStatus::InvalidArgument, 0};
    }
    return send_until(data, len, std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms));
}

TlsTransferResult TlsPskClient::send_until(
    const uint8_t* data,
    size_t len,
    std::chrono::steady_clock::time_point deadline
) {
    if ((len > 0 && !data) || len > static_cast<size_t>(std::numeric_limits<int>::max()) ||
        deadline == std::chrono::steady_clock::time_point::max()) {
        return {TlsOperationStatus::InvalidArgument, 0};
    }
    if (len == 0) return {TlsOperationStatus::Complete, 0};

    const uint64_t expected_interrupt_generation = interrupt_generation_.load();
    const uint64_t expected_connection_generation = connection_generation_.load();
    std::lock_guard<std::mutex> write_operation_lock(ssl_write_operation_mutex_);
    if (cancelled(expected_interrupt_generation, nullptr, 0)) return {TlsOperationStatus::Cancelled, 0};
    if (connection_generation_.load() != expected_connection_generation) return {TlsOperationStatus::Disconnected, 0};
    std::shared_lock<std::shared_mutex> lifetime_lock(lifetime_mutex_);
    if (!connected_.load() || !ssl_ || fd_ == kInvalidSocket) return {TlsOperationStatus::Disconnected, 0};

    size_t total = 0;
    while (total < len) {
        if (cancelled(expected_interrupt_generation, nullptr, 0)) {
            return {TlsOperationStatus::Cancelled, total};
        }
        if (connection_generation_.load() != expected_connection_generation) {
            return {TlsOperationStatus::Disconnected, total};
        }
        if (std::chrono::steady_clock::now() >= deadline) {
            mark_unusable();
            return {TlsOperationStatus::TimedOut, total};
        }

        const size_t remaining = len - total;
        const int requested = static_cast<int>(remaining);
        int written = 0;
        int ssl_error = SSL_ERROR_NONE;
        int system_error = 0;
        {
            std::lock_guard<std::mutex> io_lock(ssl_io_mutex_);
            if (!connected_.load() || !ssl_) return {TlsOperationStatus::Disconnected, total};
            errno = 0;
            written = SSL_write(ssl_, data + total, requested);
            system_error = errno;
            if (written <= 0) ssl_error = SSL_get_error(ssl_, written);
        }
        if (written > 0) {
            if (static_cast<size_t>(written) > remaining) {
                mark_unusable();
                return {TlsOperationStatus::TLSFailure, total};
            }
            total += static_cast<size_t>(written);
            if (total == len && std::chrono::steady_clock::now() >= deadline) {
                mark_unusable();
                return {TlsOperationStatus::TimedOut, total};
            }
            continue;
        }

        // A WANT retry retains the same data pointer and length because `total`
        // is advanced only after SSL_write reports a completed write.
        if (ssl_error == SSL_ERROR_WANT_READ || ssl_error == SSL_ERROR_WANT_WRITE) {
            const short wanted_event = ssl_error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT;
            const TlsOperationStatus wait_status = wait_for_socket(
                fd_, wanted_event, deadline, expected_interrupt_generation, nullptr, 0
            );
            if (wait_status == TlsOperationStatus::Complete) continue;
            if (wait_status != TlsOperationStatus::Cancelled) mark_unusable();
            return {wait_status, total};
        }

        const TlsOperationStatus failure = classify_ssl_failure(ssl_error, system_error);
        mark_unusable();
        return {failure, total};
    }

    if (cancelled(expected_interrupt_generation, nullptr, 0)) return {TlsOperationStatus::Cancelled, total};
    if (connection_generation_.load() != expected_connection_generation || !connected_.load()) {
        return {TlsOperationStatus::Disconnected, total};
    }
    return {TlsOperationStatus::Complete, total};
}

bool TlsPskClient::recv_exact(uint8_t* buf, size_t len, int timeout_ms) {
    if ((len > 0 && !buf) || len > static_cast<size_t>(std::numeric_limits<int>::max()) || timeout_ms < -1 ||
        timeout_ms > kTlsDefaultSendTimeoutMs) return false;
    size_t total = 0;
    const auto deadline = timeout_ms >= 0
        ? std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms)
        : std::chrono::steady_clock::time_point::max();
    while (total < len) {
        int remaining_ms = -1;
        if (timeout_ms >= 0) {
            remaining_ms = remaining_poll_ms(deadline);
            if (remaining_ms == 0) return false;
        }
        const int received = recv(buf + total, len - total, remaining_ms);
        if (received <= 0 || static_cast<size_t>(received) > len - total) return false;
        total += static_cast<size_t>(received);
    }
    return true;
}

int TlsPskClient::recv(uint8_t* buf, size_t len, int timeout_ms) {
    if ((len > 0 && !buf) || len == 0 || len > static_cast<size_t>(std::numeric_limits<int>::max()) ||
        timeout_ms < -1 || timeout_ms > kTlsDefaultSendTimeoutMs) return -1;
    const auto deadline = timeout_ms >= 0
        ? std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms)
        : std::chrono::steady_clock::time_point::max();
    const uint64_t expected_interrupt_generation = interrupt_generation_.load();
    const uint64_t expected_connection_generation = connection_generation_.load();
    std::lock_guard<std::mutex> read_operation_lock(ssl_read_operation_mutex_);
    if (cancelled(expected_interrupt_generation, nullptr, 0)) return -1;
    if (connection_generation_.load() != expected_connection_generation) return -1;
    std::shared_lock<std::shared_mutex> lifetime_lock(lifetime_mutex_);
    if (!connected_.load() || !ssl_ || fd_ == kInvalidSocket) return -1;

    short wanted_events = POLLIN;
    bool retry_requires_poll = false;
    for (;;) {
        if (cancelled(expected_interrupt_generation, nullptr, 0)) return -1;
        if (connection_generation_.load() != expected_connection_generation) return -1;
        if (timeout_ms >= 0 && std::chrono::steady_clock::now() >= deadline) return 0;

        int pending = 0;
        {
            std::lock_guard<std::mutex> io_lock(ssl_io_mutex_);
            if (!connected_.load() || !ssl_) return -1;
            pending = SSL_pending(ssl_);
        }
        if (retry_requires_poll || pending <= 0) {
            const TlsOperationStatus wait_status = wait_for_socket(
                fd_, wanted_events, deadline, expected_interrupt_generation, nullptr, 0
            );
            if (wait_status == TlsOperationStatus::TimedOut) {
                if (cancelled(expected_interrupt_generation, nullptr, 0) ||
                    connection_generation_.load() != expected_connection_generation) return -1;
                return 0;
            }
            if (wait_status != TlsOperationStatus::Complete) {
                if (wait_status != TlsOperationStatus::Cancelled) mark_unusable();
                return -1;
            }
        }

        int received = 0;
        int ssl_error = SSL_ERROR_NONE;
        {
            std::lock_guard<std::mutex> io_lock(ssl_io_mutex_);
            if (!connected_.load() || !ssl_) return -1;
            errno = 0;
            received = SSL_read(ssl_, buf, static_cast<int>(len));
            if (received <= 0) ssl_error = SSL_get_error(ssl_, received);
        }
        if (received > 0) {
            return connection_generation_.load() == expected_connection_generation && connected_.load()
                ? received
                : -1;
        }

        if (ssl_error == SSL_ERROR_WANT_READ) {
            wanted_events = POLLIN;
            retry_requires_poll = true;
            continue;
        }
        if (ssl_error == SSL_ERROR_WANT_WRITE) {
            wanted_events = POLLOUT;
            retry_requires_poll = true;
            continue;
        }
        mark_unusable();
        return -1;
    }
}

} // namespace rppairing

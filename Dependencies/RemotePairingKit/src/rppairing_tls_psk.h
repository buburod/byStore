//
//  rppairing_tls_psk.h
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#ifndef RPPAIRING_TLS_PSK_H
#define RPPAIRING_TLS_PSK_H

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <vector>
#include <openssl/ssl.h>

namespace rppairing {

static constexpr int kInvalidSocket = -1;
static constexpr int kSocketBufferSize = 2 * 1024 * 1024; // 2 MB
static constexpr int kTlsDefaultConnectTimeoutMs = 5'000;
static constexpr int kTlsDefaultSendTimeoutMs = 60'000;
static constexpr size_t kTlsMaximumPskLength = 256;

enum class TlsOperationStatus {
    Complete,
    TimedOut,
    Cancelled,
    Disconnected,
    SocketError,
    TLSFailure,
    InvalidArgument,
    Unavailable
};

struct TlsTransferResult {
    TlsOperationStatus status = TlsOperationStatus::InvalidArgument;
    // Counts only complete SSL_write calls. If status is not Complete, a
    // pending SSL_write may have emitted an unknown partial TLS record.
    size_t completed_bytes = 0;
};

class TlsPskClient {
public:
    TlsPskClient();
    ~TlsPskClient();

    // Compatibility entry point. The timeout is one monotonic TCP+TLS budget.
    bool connect(
        const char* device_host,
        uint16_t port,
        const uint8_t* psk,
        size_t psk_len,
        int timeout_ms = kTlsDefaultConnectTimeoutMs
    );

    // Internal bounded entry point used by CdTunnel so cancellation can cover
    // the complete tunnel connection attempt, including the TLS handshake.
    TlsOperationStatus connect_until(
        const char* device_host,
        uint16_t port,
        const uint8_t* psk,
        size_t psk_len,
        std::chrono::steady_clock::time_point deadline,
        const std::atomic<uint64_t>* owner_generation = nullptr,
        uint64_t expected_owner_generation = 0,
        uint64_t expected_interrupt_generation = UINT64_MAX
    );

    void disconnect();

    // Interrupts active I/O without releasing SSL/socket state. The owner must
    // drain SSL borrowers before calling disconnect().
    void interrupt();
    uint64_t interrupt_generation() const { return interrupt_generation_.load(); }
    bool is_connected() const;

    // Reports the negotiated protocol and cipher only after a completed
    // handshake. These values are immutable for the lifetime of a session.
    int negotiated_version() const;
    std::string negotiated_cipher() const;

    // Compatibility entry point with a finite default deadline.
    int send(const uint8_t* data, size_t len);
    TlsTransferResult send(const uint8_t* data, size_t len, int timeout_ms);
    TlsTransferResult send_until(
        const uint8_t* data,
        size_t len,
        std::chrono::steady_clock::time_point deadline
    );

    int recv(uint8_t* buf, size_t len, int timeout_ms = kTlsDefaultConnectTimeoutMs);
    bool recv_exact(uint8_t* buf, size_t len, int timeout_ms = kTlsDefaultConnectTimeoutMs);

    const std::vector<uint8_t>& psk() const { return psk_; }

private:
#if defined(RPPAIRING_TESTING)
    friend unsigned int invoke_psk_callback_for_test(
        TlsPskClient&, const uint8_t*, size_t, char*, unsigned int,
        unsigned char*, unsigned int
    );
#endif
    bool cancelled(
        uint64_t expected_interrupt_generation,
        const std::atomic<uint64_t>* owner_generation,
        uint64_t expected_owner_generation
    ) const;
    TlsOperationStatus wait_for_socket(
        int fd,
        short events,
        std::chrono::steady_clock::time_point deadline,
        uint64_t expected_interrupt_generation,
        const std::atomic<uint64_t>* owner_generation,
        uint64_t expected_owner_generation
    ) const;
    void disconnect_locked();
    void publish_socket(int fd);
    void close_socket_locked();
    void stop_and_cleanup();
    void mark_unusable();
    void clear_psk() noexcept;

    int fd_ = kInvalidSocket;
    SSL_CTX* ctx_ = nullptr;
    SSL* ssl_ = nullptr;
    std::vector<uint8_t> psk_;
    // OpenSSL calls are serialized. Readiness waits happen outside this lock
    // so a blocked reader cannot prevent a concurrent writer from progressing.
    mutable std::mutex ssl_io_mutex_;
    std::mutex ssl_read_operation_mutex_;
    std::mutex ssl_write_operation_mutex_;
    std::mutex connect_mutex_;
    // Shared borrows keep SSL/socket state alive across polling waits. Cleanup
    // takes this exclusively after interrupting the descriptor.
    mutable std::shared_mutex lifetime_mutex_;
    std::atomic<bool> connected_{false};
    std::atomic<uint64_t> connection_generation_{0};
    // Protects descriptor publication/shutdown/close against interrupt().
    mutable std::mutex fd_mutex_;
    std::atomic<uint64_t> interrupt_generation_{0};
};

enum class TlsTestFault {
    None,
    ContextAllocation,
    MinimumVersionSetter,
    MaximumVersionSetter,
    CipherListSetter,
    SSLAllocation,
    SocketBinding,
    UnexpectedVersion,
    UnexpectedCipher
};
#if defined(RPPAIRING_TESTING)
void set_tls_test_fault(TlsTestFault fault);
unsigned int invoke_psk_callback_for_test(
    TlsPskClient& client,
    const uint8_t* key,
    size_t key_length,
    char* identity,
    unsigned int identity_capacity,
    unsigned char* output_key,
    unsigned int key_capacity
);
#endif

} // namespace rppairing

#endif // RPPAIRING_TLS_PSK_H

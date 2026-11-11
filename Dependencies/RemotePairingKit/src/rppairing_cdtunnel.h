//
//  rppairing_cdtunnel.h
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#ifndef RPPAIRING_CDTUNNEL_H
#define RPPAIRING_CDTUNNEL_H

#include "rppairing/rppairing_types.h"
#include "rppairing_tls_psk.h"
#include <memory>
#include <cstdint>
#include <cstddef>
#include <mutex>
#include <condition_variable>
#include <unordered_map>
#include <thread>
#include <atomic>
#include <chrono>

namespace rppairing {

class VirtualTcpStream;

static constexpr uint32_t kDefaultCdTunnelMtu = 16000;
static constexpr size_t kIpv6HeaderLength = 40;
static constexpr size_t kTcpHeaderLength = 20;

class CdTunnel {
public:
    CdTunnel();
    ~CdTunnel();

    // Connects TLS PSK and performs CDTunnel handshake
    rppairing_error_t connect(
        const char* host,
        uint16_t port,
        const uint8_t* psk,
        size_t psk_len,
        rppairing_tunnel_info_t* out_info,
        int timeout_ms = 5000
    );

    void close();
    bool is_open() const { return connection_usable_.load(); }
    bool copy_info(rppairing_tunnel_info_t* out_info) const;

    virtual rppairing_error_t send_packet(const uint8_t* packet, size_t len);
    virtual rppairing_error_t recv_packet(uint8_t* buf, size_t buf_len, size_t* out_received, int timeout_ms = 5000);

    // Multi-stream demuxing
    virtual bool register_stream(uint16_t local_port, VirtualTcpStream* stream);
    virtual void unregister_stream(uint16_t local_port);
    size_t active_stream_count() const;

protected:
    // Narrow transport seam used by deterministic native fixtures. Production
    // remains owned by tls_client_; no alternate production ownership exists.
    virtual int receive_transport(uint8_t* buffer, size_t length, int timeout_ms);
    virtual TlsTransferResult send_transport_until(
        const uint8_t* buffer,
        size_t length,
        std::chrono::steady_clock::time_point deadline
    );
    virtual void interrupt_transport();
    virtual void disconnect_transport();
    void mark_transport_established();
    void mark_connection_usable();
    void reader_loop();
#if defined(RPPAIRING_TESTING)
    // Deterministic test seams run outside the registry and transport locks.
    virtual void before_stream_dispatch_lookup(uint16_t) {}
    virtual void before_stream_dispatch_admission(uint16_t) {}
    virtual void before_stream_dispatch_callback(uint16_t) {}
    virtual void before_stream_notification_callback(uint16_t) {}
    virtual void reader_join_waiting() {}
#endif

private:
    struct LifetimeState;
    class LifetimeLease final {
    public:
        LifetimeLease(std::shared_ptr<LifetimeState> state, bool allow_shutdown);
        ~LifetimeLease();
        LifetimeLease(const LifetimeLease&) = delete;
        LifetimeLease& operator=(const LifetimeLease&) = delete;
        explicit operator bool() const noexcept { return tunnel_ != nullptr; }
        CdTunnel* get() const noexcept { return tunnel_; }

    private:
        std::shared_ptr<LifetimeState> state_;
        CdTunnel* tunnel_ = nullptr;
    };

    enum class PacketReceiveStatus {
        Complete,
        Timeout,
        PartialTimeout,
        Disconnected,
        InvalidArgument
    };
    void invalidate_connection() noexcept;
    void interrupt_transport_once() noexcept;
    void disconnect_transport_once() noexcept;
    PacketReceiveStatus receive_exact_until(
        uint8_t* buffer,
        size_t length,
        std::chrono::steady_clock::time_point deadline,
        size_t* out_received
    );
    void notify_streams_disconnected(bool allow_retiring = false) noexcept;
    void dispatch_stream_packet(uint16_t destination_port, const uint8_t* packet,
                                size_t packet_length, uint64_t reader_generation);
    void unregister_stream_instance(VirtualTcpStream* stream);
    struct StreamRegistration;
    class StreamLease;
    static bool retire_stream(const std::shared_ptr<StreamRegistration>& registration);
    void erase_stream_registration(const std::shared_ptr<StreamRegistration>& registration) noexcept;
    friend class VirtualTcpStream;

    std::shared_ptr<LifetimeState> lifetime_;
    TlsPskClient tls_client_;
    rppairing_tunnel_info_t info_;
    // Lock/ownership policy:
    // - Registration nests close_mutex_ -> connection_state_mutex_ ->
    //   streams_mutex_ -> registration mutex. Admission nests
    //   connection_state_mutex_ -> streams_mutex_ -> registration mutex.
    // - Removal nests streams_mutex_ -> registration mutex only to mark a
    //   tombstone. It releases both before waiting for leases; erasure happens
    //   only after the registration is drained. A callback may request its own
    //   retirement; that request is deferred until its lease releases.
    // - The final generation/usable check under connection_state_mutex_ is the
    //   dispatch admission point. A callback admitted there may begin after
    //   invalidation; its lease pins the stream and close joins the reader
    //   before releasing registrations or TLS. Admission attempted after
    //   invalidation is rejected.
    // - No callback/hook runs with registry, registration, stream, TLS-I/O, or
    //   state locks held. Stream methods release stream_mutex_ before tunnel
    //   packet transmission. No TLS I/O mutex is held while joining the reader
    //   or waiting for stream leases.
    // - send/receive I/O locks may nest connection_state_mutex_ on error
    //   invalidation; no path holds connection_state_mutex_ while acquiring an
    //   I/O lock. TLS operations nest their operation lock -> shared lifetime
    //   lock -> SSL-I/O lock. Interrupt uses fd_mutex_ only for shutdown, then
    //   releases it before exclusive TLS lifetime/SSL-I/O cleanup.
    // - close invalidates under connection_state_mutex_, interrupts, moves the
    //   reader under close_mutex_, and joins without state/registry/transport
    //   locks. It drains I/O borrowers, marks registrations retiring while
    //   leaving them discoverable, notifies and drains outside streams_mutex_,
    //   then disconnects TLS under paired I/O locks. The reader-thread close
    //   path returns before joining itself.
    // - VirtualTcpStream retains a shared lifetime gate. CdTunnel destruction
    //   rejects new ordinary stream calls, closes and drains the reader, then
    //   waits for existing stream calls before clearing the owner pointer.
    //   Direct CdTunnel API callers must still be quiesced before destruction;
    //   destroying a tunnel from its own active reader callback is unsupported.
    std::mutex send_mutex_;
    std::mutex receive_mutex_;
    std::mutex connect_mutex_;
    mutable std::mutex connection_state_mutex_;
    std::mutex close_mutex_;
    std::condition_variable close_condition_;
    bool close_finalizing_ = false;
    std::unordered_map<uint16_t, std::shared_ptr<StreamRegistration>> streams_;
    mutable std::mutex streams_mutex_;
    std::thread reader_thread_;
    std::atomic<bool> reader_running_{false};
    std::atomic<bool> connection_usable_{false};
    std::atomic<bool> connection_in_progress_{false};
    std::atomic<uint64_t> connection_generation_{0};
    std::atomic<bool> transport_established_{false};
    std::atomic<bool> transport_interrupted_{false};
};

} // namespace rppairing

#endif // RPPAIRING_CDTUNNEL_H

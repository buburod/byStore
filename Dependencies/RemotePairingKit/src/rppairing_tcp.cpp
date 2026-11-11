//
//  rppairing_tcp.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#include "rppairing_tcp.h"
#include "rppairing_crypto.h"
#include <arpa/inet.h>
#include <cstring>
#include <iostream>
#include <random>
#include <chrono>
#include <algorithm>
#include <limits>
#include <new>
#include <stdexcept>

namespace rppairing {

static const uint8_t TCP_FIN = 0x01;
static const uint8_t TCP_SYN = 0x02;
static const uint8_t TCP_RST = 0x04;
static const uint8_t TCP_PSH = 0x08;
static const uint8_t TCP_ACK = 0x10;

static bool validate_tcp_mtu(uint32_t mtu, size_t* out_mss) {
    // The IPv6 MTU includes the 40-byte IPv6 and 20-byte TCP headers. RPK's
    // packet builder does not emit TCP options, so a usable stream MTU must
    // leave at least one payload byte and fit the IPv6 16-bit payload field.
    if (mtu <= 60 || mtu > kTcpMaximumIPv6Payload) return false;
    const size_t mss = static_cast<size_t>(mtu) - 60;
    if (mss == 0 || mss > kTcpMaximumIPv6Payload - 20) return false;
    if (out_mss) *out_mss = mss;
    return true;
}

static bool validate_tcp_packet_size(size_t payload_len, size_t mtu, size_t* out_tcp_len, size_t* out_total_len) {
    if (payload_len > kTcpMaximumIPv6Payload - 20) return false;
    const size_t tcp_len = 20 + payload_len; // checked by the bound above
    if (tcp_len > kTcpMaximumIPv6Payload || mtu < 60 || payload_len > mtu - 60) return false;
    const size_t total_len = 40 + tcp_len; // bounded by the IPv6 16-bit payload field
    if (out_tcp_len) *out_tcp_len = tcp_len;
    if (out_total_len) *out_total_len = total_len;
    return true;
}

VirtualTcpStream::VirtualTcpStream(CdTunnel& tunnel)
    : tunnel_lifetime_(tunnel.lifetime_), src_port_(0), dst_port_(0), seq_num_(0), ack_num_(0),
      peer_ack_num_(0), peer_window_(kTcpDefaultWindowSize), mtu_(0), mss_(0), connected_(false),
      bytes_in_flight_(0) {
    std::memset(client_ip6_, 0, sizeof(client_ip6_));
    std::memset(server_ip6_, 0, sizeof(server_ip6_));
}

VirtualTcpStream::~VirtualTcpStream() {
    try { close(); } catch (...) { }
}

uint16_t VirtualTcpStream::checksum(
    const uint8_t* ip6_src, const uint8_t* ip6_dst,
    uint32_t tcp_len,
    const uint8_t* tcp_hdr, size_t hdr_len,
    const uint8_t* payload, size_t payload_len
) {
    uint32_t sum = 0;

    // IPv6 pseudo header: Src (16B) + Dst (16B) + Length (4B) + NextHeader (4B)
    for (int i = 0; i < 16; i += 2) {
        sum += (static_cast<uint16_t>(ip6_src[i]) << 8) | ip6_src[i + 1];
        sum += (static_cast<uint16_t>(ip6_dst[i]) << 8) | ip6_dst[i + 1];
    }
    sum += (tcp_len >> 16) & 0xFFFF;
    sum += tcp_len & 0xFFFF;
    sum += 6; // Next header = TCP

    // TCP Header
    for (size_t i = 0; i < hdr_len; i += 2) {
        sum += (static_cast<uint16_t>(tcp_hdr[i]) << 8) | tcp_hdr[i + 1];
    }

    // Payload
    for (size_t i = 0; i < (payload_len & ~1); i += 2) {
        sum += (static_cast<uint16_t>(payload[i]) << 8) | payload[i + 1];
    }
    if (payload_len & 1) {
        sum += static_cast<uint16_t>(payload[payload_len - 1]) << 8;
    }

    while (sum >> 16) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return static_cast<uint16_t>(~sum);
}

bool VirtualTcpStream::send_packet(uint8_t flags, const uint8_t* payload, size_t payload_len, int64_t custom_seq) {
    CdTunnel::LifetimeLease tunnel_use(tunnel_lifetime_, false);
    if (!tunnel_use) return false;
    size_t tcp_len = 0;
    size_t total_len = 0;
    if ((payload_len > 0 && !payload) || custom_seq < -1 ||
        (custom_seq > static_cast<int64_t>(std::numeric_limits<uint32_t>::max())) ||
        !validate_tcp_packet_size(payload_len, mtu_, &tcp_len, &total_len) ||
        (payload_len > 0 && (mss_ == 0 || payload_len > mss_))) {
        return false;
    }

    uint8_t stack_buf[kTcpStackBufferSize];
    uint8_t* packet = stack_buf;
    std::vector<uint8_t> heap_buf;
    if (total_len > sizeof(stack_buf)) {
        try {
            heap_buf.resize(total_len);
        } catch (const std::bad_alloc&) {
            return false;
        } catch (const std::length_error&) {
            return false;
        }
        packet = heap_buf.data();
    }

    // IPv6 Header (40 bytes)
    packet[0] = 0x60; // Version 6
    packet[1] = 0x00;
    packet[2] = 0x00;
    packet[3] = 0x00;
    packet[4] = static_cast<uint8_t>((tcp_len >> 8) & 0xFF);
    packet[5] = static_cast<uint8_t>(tcp_len & 0xFF);
    packet[6] = 6;    // Next header: TCP
    packet[7] = 64;   // Hop limit
    std::memcpy(&packet[8], client_ip6_, 16);
    std::memcpy(&packet[24], server_ip6_, 16);

    uint32_t effective_seq = (custom_seq >= 0) ? static_cast<uint32_t>(custom_seq) : seq_num_;

    // TCP Header (20 bytes)
    uint8_t* tcp = &packet[40];
    tcp[0] = static_cast<uint8_t>((src_port_ >> 8) & 0xFF);
    tcp[1] = static_cast<uint8_t>(src_port_ & 0xFF);
    tcp[2] = static_cast<uint8_t>((dst_port_ >> 8) & 0xFF);
    tcp[3] = static_cast<uint8_t>(dst_port_ & 0xFF);
    tcp[4] = static_cast<uint8_t>((effective_seq >> 24) & 0xFF);
    tcp[5] = static_cast<uint8_t>((effective_seq >> 16) & 0xFF);
    tcp[6] = static_cast<uint8_t>((effective_seq >> 8) & 0xFF);
    tcp[7] = static_cast<uint8_t>(effective_seq & 0xFF);
    tcp[8] = static_cast<uint8_t>((ack_num_ >> 24) & 0xFF);
    tcp[9] = static_cast<uint8_t>((ack_num_ >> 16) & 0xFF);
    tcp[10] = static_cast<uint8_t>((ack_num_ >> 8) & 0xFF);
    tcp[11] = static_cast<uint8_t>(ack_num_ & 0xFF);
    tcp[12] = 0x50; // Data offset: 5 words (20 bytes)
    tcp[13] = flags;
    tcp[14] = static_cast<uint8_t>((kTcpDefaultWindowSize >> 8) & 0xFF);
    tcp[15] = static_cast<uint8_t>(kTcpDefaultWindowSize & 0xFF);
    tcp[16] = 0x00; // Checksum placeholder
    tcp[17] = 0x00;
    tcp[18] = 0x00; // Urgent pointer
    tcp[19] = 0x00;

    if (payload && payload_len > 0) {
        std::memcpy(&packet[60], payload, payload_len);
    }

    uint16_t csum = checksum(client_ip6_, server_ip6_, tcp_len, tcp, 20, payload, payload_len);
    tcp[16] = static_cast<uint8_t>((csum >> 8) & 0xFF);
    tcp[17] = static_cast<uint8_t>(csum & 0xFF);

    return (tunnel_use.get()->send_packet(packet, total_len) == RPPAIRING_E_SUCCESS);
}

int VirtualTcpStream::handle_incoming_packet(const uint8_t* buf, size_t received) {
    if (!buf || received == 0) {
        std::lock_guard<std::mutex> lock(stream_mutex_);
        connected_ = false;
        cv_.notify_all();
        return -1;
    }
    if (received < 40 || (buf[0] >> 4) != 6 || buf[6] != 6) return -2;
    const size_t ipv6_payload_len = (static_cast<size_t>(buf[4]) << 8) | buf[5];
    if (ipv6_payload_len < 20 || ipv6_payload_len > kTcpMaximumIPv6Payload ||
        received != 40 + ipv6_payload_len || (mtu_ != 0 && received > mtu_)) return -2;

    uint16_t in_src_port = (static_cast<uint16_t>(buf[40]) << 8) | buf[41];
    uint16_t in_dst_port = (static_cast<uint16_t>(buf[42]) << 8) | buf[43];

    if (in_src_port != dst_port_ || in_dst_port != src_port_) return 0;

    uint32_t in_seq = (static_cast<uint32_t>(buf[44]) << 24) | (static_cast<uint32_t>(buf[45]) << 16) | (static_cast<uint32_t>(buf[46]) << 8) | buf[47];
    uint32_t in_ack = (static_cast<uint32_t>(buf[48]) << 24) | (static_cast<uint32_t>(buf[49]) << 16) | (static_cast<uint32_t>(buf[50]) << 8) | buf[51];
    uint8_t in_flags = buf[53];
    uint16_t in_win = (static_cast<uint16_t>(buf[54]) << 8) | buf[55];
    const size_t tcp_hdr_len = static_cast<size_t>(buf[52] >> 4) * 4;
    if (tcp_hdr_len < 20 || tcp_hdr_len > ipv6_payload_len) return -2;

    const size_t payload_offset = 40 + tcp_hdr_len;
    const size_t payload_len = received - payload_offset;
    if (payload_len > mss_) return -2;

    bool send_ack = false;
    bool send_syn_ack = false;
    bool notify = false;
    int result = 0;

    {
        std::lock_guard<std::mutex> lock(stream_mutex_);

        if (in_flags & TCP_ACK) {
            peer_ack_num_ = in_ack;
            // Drain acknowledged segments from unacked queue (matching jktcp adapter.rs)
            while (!unacked_.empty()) {
                const auto& seg = unacked_.front();
                uint32_t seg_end = seg.seq + static_cast<uint32_t>(seg.data.size());
                if (static_cast<int32_t>(in_ack - seg_end) >= 0) {
                    bytes_in_flight_ = (bytes_in_flight_ >= seg.data.size()) ? (bytes_in_flight_ - seg.data.size()) : 0;
                    unacked_.pop_front();
                } else {
                    break;
                }
            }

            peer_window_ = in_win;
            notify = true;
        }

        if (in_flags & TCP_RST) {
            connected_ = false;
            cv_.notify_all();
            return -1;
        }

        if ((in_flags & TCP_SYN) && (in_flags & TCP_ACK)) {
            ack_num_ = in_seq + 1;
            seq_num_++;
            peer_ack_num_ = in_ack;
            connected_ = true;
            send_syn_ack = true;
            notify = true;
            result = 1;
        } else if (payload_len > 0) {
            if (in_seq == ack_num_) {
                // Expected in-order segment: accept and buffer
                if (payload_len > kTcpMaximumReceiveBuffer - std::min(rx_buffer_.size(), kTcpMaximumReceiveBuffer)) {
                    connected_ = false;
                    cv_.notify_all();
                    return -2;
                }
                try {
                    rx_buffer_.insert(rx_buffer_.end(), &buf[payload_offset], &buf[payload_offset + payload_len]);
                } catch (const std::bad_alloc&) {
                    connected_ = false;
                    cv_.notify_all();
                    return -2;
                } catch (const std::length_error&) {
                    connected_ = false;
                    cv_.notify_all();
                    return -2;
                }
                ack_num_ = in_seq + static_cast<uint32_t>(payload_len); // TCP sequence arithmetic wraps modulo 2^32.
                send_ack = true;
                notify = true;
                result = static_cast<int>(payload_len);
            } else {
                // Duplicate or out-of-order segment: re-ACK with current ack_num_
                send_ack = true;
            }
        } else if (in_flags & TCP_FIN) {
            ack_num_ = in_seq + 1;
            connected_ = false;
            send_ack = true;
            notify = true;
            result = -1;
        } else if (in_flags & TCP_ACK) {
            result = 2; // Pure ACK processed
        }
    }

    // Call send_packet outside stream_mutex_ to avoid lock contention / inversion
    if (send_syn_ack) {
        std::cout << "[VirtualTcp] Received SYN-ACK from port " << in_src_port << "! Sending ACK..." << std::endl;
        send_packet(TCP_ACK);
    } else if (send_ack) {
        send_packet(TCP_ACK);
    }

    if (notify) {
        cv_.notify_all();
    }

    return result;
}

bool VirtualTcpStream::connect(const std::string& server_ip6, uint16_t dest_port, int timeout_ms) {
    CdTunnel::LifetimeLease tunnel_use(tunnel_lifetime_, false);
    if (!tunnel_use) return false;
    CdTunnel* tunnel = tunnel_use.get();
    if (connected_) return true;
    size_t validated_mss = 0;
    rppairing_tunnel_info_t info{};
    if (!tunnel->copy_info(&info) || dest_port == 0 || timeout_ms <= 0 || timeout_ms > kTcpMaximumBlockingDurationMs ||
        !validate_tcp_mtu(info.mtu, &validated_mss)) return false;

    if (inet_pton(AF_INET6, info.client_address, client_ip6_) != 1) return false;
    if (inet_pton(AF_INET6, server_ip6.c_str(), server_ip6_) != 1) return false;

    // Pick a random ephemeral source port 50000-65000 (thread-safe)
    thread_local static std::random_device rd;
    thread_local static std::mt19937 gen(rd());
    std::uniform_int_distribution<uint16_t> port_dis(50000, 65000);
    std::uniform_int_distribution<uint32_t> seq_dis(10000, 1000000);

    src_port_ = port_dis(gen);
    dst_port_ = dest_port;
    seq_num_ = seq_dis(gen);
    ack_num_ = 0;
    peer_ack_num_ = seq_num_;
    peer_window_ = kTcpDefaultWindowSize;
    mtu_ = info.mtu;
    mss_ = validated_mss;
    unacked_.clear();
    bytes_in_flight_ = 0;
    connected_ = false;

    if (!tunnel->register_stream(src_port_, this)) {
        src_port_ = 0;
        return false;
    }

    // Send SYN
    std::cout << "[VirtualTcp] Sending SYN from port " << src_port_ << " to port " << dst_port_ << " (seq " << seq_num_ << ")..." << std::endl;
    if (!send_packet(TCP_SYN)) {
        tunnel->unregister_stream(src_port_);
        return false;
    }

    // Wait for SYN-ACK event (zero polling)
    std::unique_lock<std::mutex> lock(stream_mutex_);
    cv_.wait_for(lock, std::chrono::milliseconds(timeout_ms), [this] { return connected_; });
    const bool did_connect = connected_;

    if (!did_connect) {
        std::cout << "[VirtualTcp] SYN timeout on port " << src_port_ << std::endl;
        lock.unlock();
        tunnel->unregister_stream(src_port_);
    } else {
        std::cout << "[VirtualTcp] Stream connected successfully on port " << src_port_ << " to " << dst_port_ << std::endl;
        lock.unlock();
    }

    return did_connect;
}

void VirtualTcpStream::close() {
    CdTunnel::LifetimeLease tunnel_use(tunnel_lifetime_, true);
    // Remove every registration for this object and drain active reader leases
    // before reading or changing stream state. No stream mutex is held while
    // unregister waits, so a packet handler can finish its own critical section.
    if (tunnel_use) tunnel_use.get()->unregister_stream_instance(this);

    bool should_send_fin = false;
    {
        std::lock_guard<std::mutex> lock(stream_mutex_);
        should_send_fin = connected_;
    }
    if (should_send_fin) send_packet(TCP_FIN | TCP_ACK);

    {
        std::lock_guard<std::mutex> lock(stream_mutex_);
        if (should_send_fin) seq_num_++;
        connected_ = false;
        src_port_ = 0;
        rx_buffer_.clear();
        unacked_.clear();
        bytes_in_flight_ = 0;
        cv_.notify_all();
    }
}

bool VirtualTcpStream::send(const uint8_t* data, size_t len) {
    if (!connected_ || (len > 0 && !data) || len > static_cast<size_t>(std::numeric_limits<ptrdiff_t>::max()) || mss_ == 0) return false;
    if (len == 0) return true;

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(kTcpMaximumBlockingDurationMs);
    size_t sent = 0;
    while (sent < len) {
        size_t effective_window = std::min<size_t>(kTcpDefaultSendWindow, peer_window_);
        size_t chunk_len = std::min(len - sent, mss_);
        if (chunk_len == 0 || chunk_len > kTcpMaximumIPv6Payload - 20) return false;
        uint32_t current_seq = 0;

        {
            std::unique_lock<std::mutex> lock(stream_mutex_);
            while (connected_ && bytes_in_flight_ >= effective_window) {
                const auto now = std::chrono::steady_clock::now();
                if (now >= deadline) {
                    connected_ = false;
                    cv_.notify_all();
                    return false;
                }
                uint64_t current_rto_ms = kTcpInitialRtoMs;
                if (!unacked_.empty()) {
                    current_rto_ms = kTcpInitialRtoMs << std::min<uint32_t>(unacked_.front().retries, 6);
                }
                const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
                const auto wait_ms = std::min<int64_t>(static_cast<int64_t>(current_rto_ms), remaining + 1);

                if (cv_.wait_for(lock, std::chrono::milliseconds(wait_ms)) == std::cv_status::timeout) {
                    if (!unacked_.empty()) {
                        auto& head = unacked_.front();
                        if (head.retries >= kTcpMaxRetries) {
                            connected_ = false;
                            return false;
                        }
                        head.retries++;
                        head.sent_at = std::chrono::steady_clock::now();
                        uint32_t retransmit_seq = head.seq;
                        std::vector<uint8_t> retransmit_data;
                        try {
                            retransmit_data = head.data;
                        } catch (const std::bad_alloc&) {
                            connected_ = false;
                            cv_.notify_all();
                            return false;
                        } catch (const std::length_error&) {
                            connected_ = false;
                            cv_.notify_all();
                            return false;
                        }

                        lock.unlock();
                        const bool resent = send_packet(TCP_PSH | TCP_ACK, retransmit_data.data(), retransmit_data.size(), retransmit_seq);
                        lock.lock();
                        if (!resent) {
                            connected_ = false;
                            cv_.notify_all();
                            return false;
                        }
                    }
                }
            }
            if (!connected_) return false;

            current_seq = seq_num_;
            UnackedSegment seg;
            seg.seq = current_seq;
            if (chunk_len > std::numeric_limits<size_t>::max() - bytes_in_flight_) return false;
            try {
                seg.data.assign(data + sent, data + sent + chunk_len);
                seg.sent_at = std::chrono::steady_clock::now();
                seg.retries = 0;
                unacked_.push_back(std::move(seg));
            } catch (const std::bad_alloc&) {
                return false;
            } catch (const std::length_error&) {
                return false;
            }
            bytes_in_flight_ += chunk_len;
            seq_num_ += static_cast<uint32_t>(chunk_len); // TCP sequence arithmetic is modulo 2^32.
        }

        if (!send_packet(TCP_PSH | TCP_ACK, data + sent, chunk_len, current_seq)) {
            std::lock_guard<std::mutex> lock(stream_mutex_);
            connected_ = false;
            cv_.notify_all();
            return false;
        }

        sent += chunk_len;
    }
    return true;
}

int VirtualTcpStream::recv(uint8_t* buf, size_t max_len, int timeout_ms) {
    if ((max_len > 0 && !buf) || max_len > static_cast<size_t>(std::numeric_limits<ptrdiff_t>::max()) ||
        timeout_ms < 0 || timeout_ms > kTcpMaximumBlockingDurationMs) return -2;
    std::unique_lock<std::mutex> lock(stream_mutex_);

    // Wait for incoming packet event (zero polling)
    cv_.wait_for(lock, std::chrono::milliseconds(timeout_ms), [this] {
        return !rx_buffer_.empty() || !connected_;
    });

    if (!rx_buffer_.empty()) {
        size_t to_copy = std::min(max_len, rx_buffer_.size());
        to_copy = std::min(to_copy, static_cast<size_t>(std::numeric_limits<int>::max()));
        if (to_copy > 0) std::memcpy(buf, rx_buffer_.data(), to_copy);
        rx_buffer_.erase(rx_buffer_.begin(), rx_buffer_.begin() + to_copy);
        return static_cast<int>(to_copy);
    }

    if (!connected_) return -1;
    return 0; // Timeout
}

bool VirtualTcpStream::recv_exact(uint8_t* buf, size_t len, int timeout_ms) {
    return recv_exact_status(buf, len, timeout_ms) == TcpReceiveResult::Complete;
}

TcpReceiveResult VirtualTcpStream::recv_exact_status(uint8_t* buf, size_t len, int timeout_ms, size_t* out_received) {
    if (out_received) *out_received = 0;
    if ((len > 0 && !buf) || len > kTcpMaximumExactReceive || timeout_ms < 0 ||
        timeout_ms > kTcpMaximumBlockingDurationMs) return TcpReceiveResult::InvalidArgument;
    if (len == 0) return TcpReceiveResult::Complete;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    size_t total = 0;
    while (total < len) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            if (out_received) *out_received = total;
            return total == 0 ? TcpReceiveResult::Timeout : TcpReceiveResult::PartialTimeout;
        }
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
        const int rem_ms = static_cast<int>(std::min<int64_t>(remaining + 1, std::numeric_limits<int>::max()));
        const int result = recv(buf + total, len - total, rem_ms);
        if (result < 0) {
            if (out_received) *out_received = total;
            return TcpReceiveResult::Disconnected;
        }
        if (result == 0) {
            if (out_received) *out_received = total;
            return total == 0 ? TcpReceiveResult::Timeout : TcpReceiveResult::PartialTimeout;
        }
        const size_t received = static_cast<size_t>(result);
        if (received > len - total) {
            if (out_received) *out_received = total;
            return TcpReceiveResult::InvalidArgument;
        }
        total += received;
    }
    if (out_received) *out_received = total;
    return TcpReceiveResult::Complete;
}

} // namespace rppairing

//
//  rppairing_transport.cpp
//  librppairing
//
//  Created by Magesh K on 23/08/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

#include "rppairing_transport.h"
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <cstring>
#include <cerrno>
#include <chrono>
#include <algorithm>

namespace rppairing {

static const char MAGIC[9] = {'R', 'P', 'P', 'a', 'i', 'r', 'i', 'n', 'g'};

Transport::Transport() : fd_(-1) {}

Transport::~Transport() {
    disconnect();
}

bool Transport::connect(const char* host, uint16_t port, int timeout_ms) {
    disconnect();

    struct addrinfo hints;
    std::memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    char port_str[16];
    std::snprintf(port_str, sizeof(port_str), "%u", port);

    struct addrinfo* res = NULL;
    if (getaddrinfo(host, port_str, &hints, &res) != 0 || !res) {
        return false;
    }

    int sock = -1;
    for (struct addrinfo* p = res; p != NULL; p = p->ai_next) {
        sock = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (sock < 0) continue;

#ifdef SO_NOSIGPIPE
        const int no_sigpipe = 1;
        if (setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe)) != 0) {
            close(sock);
            sock = -1;
            continue;
        }
#endif

        int flags = fcntl(sock, F_GETFL, 0);
        fcntl(sock, F_SETFL, flags | O_NONBLOCK);

        int c_res = ::connect(sock, p->ai_addr, p->ai_addrlen);
        if (c_res == 0) {
            fcntl(sock, F_SETFL, flags);
            break;
        }

        struct pollfd pfd;
        pfd.fd = sock;
        pfd.events = POLLOUT;
        int poll_res = poll(&pfd, 1, timeout_ms);
        if (poll_res > 0 && (pfd.revents & POLLOUT) && !(pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
            int so_error = 0;
            socklen_t len = sizeof(so_error);
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &so_error, &len);
            if (so_error == 0) {
                fcntl(sock, F_SETFL, flags);
                int flag = 1;
                setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, (char*)&flag, sizeof(int));
                break;
            }
        }

        close(sock);
        sock = -1;
    }

    freeaddrinfo(res);
    fd_ = sock;
    return (fd_ >= 0);
}

void Transport::disconnect() {
    if (fd_ >= 0) {
        close(fd_);
        fd_ = -1;
    }
}

bool Transport::send_exact(const uint8_t* data, size_t len, int timeout_ms) {
    if (fd_ < 0 || (len != 0 && !data) || timeout_ms <= 0) return false;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    int flags = MSG_DONTWAIT;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    size_t total_sent = 0;
    while (total_sent < len) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) return false;
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);
        struct pollfd descriptor = {fd_, POLLOUT, 0};
        const int ready = poll(&descriptor, 1, static_cast<int>(std::max<int64_t>(1, remaining.count())));
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || !(descriptor.revents & POLLOUT)) return false;

        const ssize_t sent = ::send(fd_, data + total_sent, len - total_sent, flags);
        if (sent < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (sent <= 0) return false;
        total_sent += static_cast<size_t>(sent);
    }
    return true;
}

bool Transport::recv_exact(uint8_t* buf, size_t len, int timeout_ms) {
    if (timeout_ms < 0) return false;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    return recv_exact_until(buf, len, deadline) == ReceiveStatus::success;
}

ReceiveStatus Transport::recv_exact_until(
    uint8_t* buf,
    size_t len,
    std::chrono::steady_clock::time_point deadline
) {
    if (fd_ < 0) return ReceiveStatus::disconnected;
    if (len > 0 && !buf) return ReceiveStatus::ioFailure;
    size_t total_read = 0;
    while (total_read < len) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) return ReceiveStatus::timeout;
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);
        const int timeout_ms = static_cast<int>(std::max<int64_t>(1, remaining.count()));

        struct pollfd pfd = {};
        pfd.fd = fd_;
        pfd.events = POLLIN;
        const int poll_result = poll(&pfd, 1, timeout_ms);
        if (poll_result == 0) return ReceiveStatus::timeout;
        if (poll_result < 0) {
            if (errno == EINTR) continue;
            return ReceiveStatus::ioFailure;
        }
        if ((pfd.revents & POLLIN) == 0) {
            if (pfd.revents & (POLLHUP | POLLNVAL)) return ReceiveStatus::disconnected;
            return ReceiveStatus::ioFailure;
        }

        const ssize_t count = ::read(fd_, buf + total_read, len - total_read);
        if (count == 0) return ReceiveStatus::disconnected;
        if (count < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            return ReceiveStatus::ioFailure;
        }
        total_read += static_cast<size_t>(count);
    }
    return ReceiveStatus::success;
}

bool Transport::send_message(const std::string& json_str, int timeout_ms) {
    if (json_str.size() > 0xFFFF) return false;
    uint16_t len = static_cast<uint16_t>(json_str.size());

    std::vector<uint8_t> frame;
    frame.insert(frame.end(), MAGIC, MAGIC + 9);
    frame.push_back(static_cast<uint8_t>((len >> 8) & 0xFF));
    frame.push_back(static_cast<uint8_t>(len & 0xFF));
    frame.insert(frame.end(), json_str.begin(), json_str.end());

    return send_exact(frame.data(), frame.size(), timeout_ms);
}

bool Transport::recv_message(std::string& out_json_str, int timeout_ms) {
    return recv_message_status(out_json_str, timeout_ms) == ReceiveStatus::success;
}

ReceiveStatus Transport::recv_message_status(std::string& out_json_str, int timeout_ms) {
    if (fd_ < 0) return ReceiveStatus::disconnected;
    if (timeout_ms < 0) return ReceiveStatus::ioFailure;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    uint8_t header[11];
    ReceiveStatus status = recv_exact_until(header, sizeof(header), deadline);
    if (status != ReceiveStatus::success) return status;

    if (std::memcmp(header, MAGIC, 9) != 0) {
        return ReceiveStatus::malformedFrame;
    }

    uint16_t length = (static_cast<uint16_t>(header[9]) << 8) | static_cast<uint16_t>(header[10]);
    if (length == 0) {
        out_json_str.clear();
        return ReceiveStatus::success;
    }
    std::vector<uint8_t> body(length);
    status = recv_exact_until(body.data(), length, deadline);
    if (status != ReceiveStatus::success) return status;

    out_json_str.assign(reinterpret_cast<const char*>(body.data()), length);
    return ReceiveStatus::success;
}

} // namespace rppairing

import Foundation
import XCTest

final class BSTDEV0030Tests: XCTestCase {
    func testBoundedRPKNativeParsersAndArithmeticUnderSanitizers() throws {
        #if os(macOS)
        let root = repositoryRoot
        let dependency = root.appendingPathComponent("Dependencies/RemotePairingKit")
        let sourceDirectory = dependency.appendingPathComponent("src")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTDEV0030-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let harness = scratch.appendingPathComponent("bounded_rpk_harness.cpp")
        let executable = scratch.appendingPathComponent("bounded_rpk_harness")
        try Self.nativeHarness.write(to: harness, atomically: true, encoding: .utf8)
        let pkgConfig = try runProcess(
            executable: "/opt/homebrew/bin/pkg-config",
            arguments: ["--cflags", "--libs", "openssl"],
            currentDirectory: root
        )
        XCTAssertEqual(pkgConfig.status, 0, pkgConfig.output)
        let opensslFlags = pkgConfig.output.split(whereSeparator: \.isWhitespace).map(String.init)
        let nativeSources = try FileManager.default.contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: nil)
            .filter {
                $0.pathExtension == "cpp" &&
                    !["rppairing.cpp", "rppairing_cdtunnel.cpp", "rppairing_tcp.cpp", "rppairing_rsd.cpp"].contains($0.lastPathComponent)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let compilerArguments = [
            "/usr/bin/clang++", "-std=c++17", "-Wno-deprecated-declarations", "-fsanitize=address,undefined",
            "-fno-omit-frame-pointer", "-pthread", "-I", dependency.path,
            "-I", dependency.appendingPathComponent("include").path, "-I", sourceDirectory.path,
            harness.path
        ] + nativeSources.map(\.path) + opensslFlags + ["-o", executable.path]
        let compilation = try runProcess(executable: "/usr/bin/env", arguments: compilerArguments, currentDirectory: root)
        XCTAssertEqual(compilation.status, 0, compilation.output)

        let execution = try runProcess(executable: executable.path, arguments: [], currentDirectory: root)
        XCTAssertEqual(execution.status, 0, execution.output)
        XCTAssertTrue(execution.output.contains("PASS"), execution.output)
        print(execution.output.trimmingCharacters(in: .whitespacesAndNewlines))
        #else
        throw XCTSkip("The sanitizer harness runs on the macOS host; simulator destinations only compile this test target.")
        #endif
    }

    func testRPKPublicHeaderCompilesAsC11() throws {
        #if os(macOS)
        let root = repositoryRoot
        let dependency = root.appendingPathComponent("Dependencies/RemotePairingKit")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTDEV0030-C11-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let probe = scratch.appendingPathComponent("abi_probe.c")
        let object = scratch.appendingPathComponent("abi_probe.o")
        try """
        #include <rppairing/rppairing.h>
        #include <stddef.h>
        _Static_assert(offsetof(rppairing_tunnel_info_t, server_rsd_port) == 192, "tunnel port ABI offset");
        _Static_assert(offsetof(rppairing_tunnel_info_t, mtu) == 196, "tunnel MTU ABI offset");
        _Static_assert(sizeof(rppairing_tunnel_info_t) == 200, "tunnel info ABI size");
        _Static_assert(offsetof(rppairing_pairing_context_t, expected_peer_identifier) == 104,
                       "pairing context peer identifier ABI offset");
        _Static_assert(offsetof(rppairing_pairing_context_t, expected_peer_public_key) == 168,
                       "pairing context peer key ABI offset");
        _Static_assert(sizeof(rppairing_pairing_context_t) == 200, "pairing context ABI size");
        int main(void) {
            rppairing_tunnel_info_t tunnel = {0};
            rppairing_pairing_context_t context = {0};
            rppairing_pairing_result_t result = {0};
            return (int)(tunnel.mtu + context.device_generation + result.peer_key_authenticated);
        }
        """.write(to: probe, atomically: true, encoding: .utf8)
        let result = try runProcess(
            executable: "/usr/bin/clang",
            arguments: ["-std=c11", "-Wall", "-Wextra", "-Werror", "-c", "-I",
                        dependency.appendingPathComponent("include").path, probe.path, "-o", object.path],
            currentDirectory: root
        )
        XCTAssertEqual(result.status, 0, result.output)
        #else
        throw XCTSkip("The C11 ABI probe is a host compiler check.")
        #endif
    }

    private var repositoryRoot: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root
    }

    #if os(macOS)
    private func runProcess(executable: String, arguments: [String], currentDirectory: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
    #endif

    private static let nativeHarness = #"""
    #include "src/rppairing.cpp"
    #include "src/rppairing_cdtunnel.cpp"
    #include "src/rppairing_tcp.cpp"
    #include "src/rppairing_rsd.cpp"
    #include <array>
    #include <atomic>
    #include <arpa/inet.h>
    #include <chrono>
    #include <condition_variable>
    #include <cstdint>
    #include <cstdlib>
    #include <cstring>
    #include <deque>
    #include <functional>
    #include <iostream>
    #include <limits>
    #include <map>
    #include <mutex>
    #include <pthread.h>
    #include <signal.h>
    #include <string>
    #include <stdexcept>
    #include <thread>
    #include <utility>
    #include <vector>
    #include <sys/socket.h>
    #include <netinet/in.h>
    #include <unistd.h>

    using namespace rppairing;

    static size_t assertions = 0;
    static void check(bool condition, const char *label) {
        ++assertions;
        if (!condition) {
            std::cerr << "FAIL " << label << "\n";
            std::exit(1);
        }
    }
    static void ignore_test_signal(int) {}

    static void test_u32(std::vector<uint8_t>& out, uint32_t value) {
        for (unsigned i = 0; i < 4; ++i) out.push_back(static_cast<uint8_t>(value >> (i * 8)));
    }
    static void test_u64(std::vector<uint8_t>& out, uint64_t value) {
        for (unsigned i = 0; i < 8; ++i) out.push_back(static_cast<uint8_t>(value >> (i * 8)));
    }
    using Bytes = std::vector<uint8_t>;
    static Bytes node_string(const std::string& value) {
        Bytes out; test_u32(out, XPC_TYPE_STRING); test_u32(out, static_cast<uint32_t>(value.size() + 1));
        out.insert(out.end(), value.begin(), value.end()); out.push_back(0);
        while (out.size() % 4) out.push_back(0);
        return out;
    }
    static Bytes node_uint(uint64_t value) {
        Bytes out; test_u32(out, XPC_TYPE_UINT64); test_u64(out, value); return out;
    }
    static Bytes node_int(int64_t value) {
        Bytes out; test_u32(out, XPC_TYPE_INT64); test_u64(out, static_cast<uint64_t>(value)); return out;
    }
    static Bytes node_bool(bool value) {
        Bytes out; test_u32(out, XPC_TYPE_BOOL); out.push_back(value ? 1 : 0); out.insert(out.end(), 3, 0); return out;
    }
    static Bytes node_data(const Bytes& data) {
        Bytes out; test_u32(out, XPC_TYPE_DATA); test_u32(out, static_cast<uint32_t>(data.size()));
        out.insert(out.end(), data.begin(), data.end()); while (out.size() % 4) out.push_back(0); return out;
    }
    static Bytes node_array(const std::vector<Bytes>& values) {
        Bytes content; test_u32(content, static_cast<uint32_t>(values.size()));
        for (const Bytes& value : values) content.insert(content.end(), value.begin(), value.end());
        Bytes out; test_u32(out, XPC_TYPE_ARRAY); test_u32(out, static_cast<uint32_t>(content.size()));
        out.insert(out.end(), content.begin(), content.end()); return out;
    }
    static Bytes node_dict_pairs(const std::vector<std::pair<std::string, Bytes>>& pairs) {
        Bytes content; test_u32(content, static_cast<uint32_t>(pairs.size()));
        for (const auto& entry : pairs) {
            content.insert(content.end(), entry.first.begin(), entry.first.end()); content.push_back(0);
            const size_t padding = (4 - ((entry.first.size() + 1) % 4)) % 4;
            content.insert(content.end(), padding, 0);
            content.insert(content.end(), entry.second.begin(), entry.second.end());
        }
        Bytes out; test_u32(out, XPC_TYPE_DICTIONARY); test_u32(out, static_cast<uint32_t>(content.size()));
        out.insert(out.end(), content.begin(), content.end()); return out;
    }
    static Bytes node_dict(const std::map<std::string, Bytes>& entries) {
        std::vector<std::pair<std::string, Bytes>> pairs(entries.begin(), entries.end());
        return node_dict_pairs(pairs);
    }
    static Bytes xpc_object(const Bytes& root) {
        Bytes out; test_u32(out, XPC_OBJECT_MAGIC); test_u32(out, XPC_OBJECT_VERSION);
        out.insert(out.end(), root.begin(), root.end()); return out;
    }
    static Bytes xpc_wrapper(const Bytes& body) {
        Bytes out; test_u32(out, XPC_WRAPPER_MAGIC); test_u32(out, XPC_FLAG_DATA | XPC_FLAG_ALWAYS_SET);
        test_u64(out, body.size()); test_u64(out, 42); out.insert(out.end(), body.begin(), body.end()); return out;
    }
    static Bytes service_node(const Bytes& port, bool include_entitlement = true, bool include_properties = true) {
        std::vector<std::pair<std::string, Bytes>> service;
        if (include_entitlement) service.emplace_back("Entitlement", node_string("com.apple.test"));
        service.emplace_back("Port", port);
        if (include_properties) {
            service.emplace_back("Properties", node_dict({
                {"Features", node_array({node_string("feature-a")})},
                {"ServiceVersion", node_int(1)},
                {"UsesRemoteXPC", node_bool(true)}
            }));
        }
        return node_dict_pairs(service);
    }
    static Bytes response_node(const Bytes& service, const std::string& service_name = "com.apple.test") {
        return node_dict({
            {"MessagingProtocolVersion", node_uint(7)},
            {"Properties", node_dict({})},
            {"Services", node_dict({{service_name, service}})},
            {"UUID", node_string("00000000-0000-0000-0000-000000000001")}
        });
    }
    static std::array<uint8_t, 9> h2_header(uint32_t length, uint8_t type, uint8_t flags, uint32_t stream) {
        return {static_cast<uint8_t>(length >> 16), static_cast<uint8_t>(length >> 8), static_cast<uint8_t>(length),
                type, flags, static_cast<uint8_t>(stream >> 24), static_cast<uint8_t>(stream >> 16),
                static_cast<uint8_t>(stream >> 8), static_cast<uint8_t>(stream)};
    }

    static Bytes ipv6_tcp_packet(size_t payload_length, uint8_t version = 6, uint8_t next_header = 6) {
        Bytes packet(kIpv6HeaderLength + payload_length, 0);
        packet[0] = static_cast<uint8_t>(version << 4);
        packet[4] = static_cast<uint8_t>(payload_length >> 8);
        packet[5] = static_cast<uint8_t>(payload_length);
        packet[6] = next_header;
        for (size_t i = kIpv6HeaderLength; i < packet.size(); ++i) packet[i] = static_cast<uint8_t>(i & 0xff);
        return packet;
    }

    class FixtureTunnel final : public CdTunnel {
    public:
        void activate() {
            std::lock_guard<std::mutex> lock(mutex_);
            transport_open_ = true;
            mark_transport_established();
            mark_connection_usable();
        }

        void append(const Bytes& bytes) {
            std::lock_guard<std::mutex> lock(mutex_);
            input_.insert(input_.end(), bytes.begin(), bytes.end());
        }

        void plan(std::initializer_list<int> actions) {
            std::lock_guard<std::mutex> lock(mutex_);
            read_actions_.insert(read_actions_.end(), actions.begin(), actions.end());
        }

        void plan_send_result(TlsOperationStatus status, size_t completed_bytes = 0) {
            std::lock_guard<std::mutex> lock(mutex_);
            planned_send_status_ = status;
            planned_send_bytes_ = completed_bytes;
            has_planned_send_ = true;
        }

        void block_read_until_interrupted() {
            std::lock_guard<std::mutex> lock(mutex_);
            block_read_ = true;
        }

        bool wait_for_read(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return read_calls_ > 0; });
        }

        bool wait_for_interrupt(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return interrupt_calls_ > 0; });
        }

        size_t read_calls() const { std::lock_guard<std::mutex> lock(mutex_); return read_calls_; }
        size_t send_calls() const { std::lock_guard<std::mutex> lock(mutex_); return send_calls_; }
        size_t interrupt_calls() const { std::lock_guard<std::mutex> lock(mutex_); return interrupt_calls_; }
        size_t disconnect_calls() const { std::lock_guard<std::mutex> lock(mutex_); return disconnect_calls_; }
        size_t unread_bytes() const { std::lock_guard<std::mutex> lock(mutex_); return input_.size() - offset_; }
        void throw_during_interrupt() { std::lock_guard<std::mutex> lock(mutex_); throw_on_interrupt_ = true; }
        void throw_during_disconnect() { std::lock_guard<std::mutex> lock(mutex_); throw_on_disconnect_ = true; }

    protected:
        int receive_transport(uint8_t* buffer, size_t length, int) override {
            std::unique_lock<std::mutex> lock(mutex_);
            ++read_calls_;
            changed_.notify_all();
            if (block_read_) {
                changed_.wait(lock, [this] { return interrupted_; });
                return -1;
            }
            if (!read_actions_.empty()) {
                const int action = read_actions_.front();
                read_actions_.pop_front();
                if (action <= 0) return action;
                const size_t amount = std::min({length, static_cast<size_t>(action), input_.size() - offset_});
                if (amount == 0) return 0;
                std::memcpy(buffer, input_.data() + offset_, amount);
                offset_ += amount;
                return action; // May intentionally report more than requested to test the guard.
            }
            const size_t amount = std::min(length, input_.size() - offset_);
            if (amount == 0) return 0;
            std::memcpy(buffer, input_.data() + offset_, amount);
            offset_ += amount;
            return static_cast<int>(amount);
        }

        TlsTransferResult send_transport_until(const uint8_t*, size_t length, std::chrono::steady_clock::time_point) override {
            std::lock_guard<std::mutex> lock(mutex_);
            ++send_calls_;
            if (has_planned_send_) {
                has_planned_send_ = false;
                return {planned_send_status_, planned_send_bytes_};
            }
            return transport_open_
                ? TlsTransferResult{TlsOperationStatus::Complete, length}
                : TlsTransferResult{TlsOperationStatus::Disconnected, 0};
        }

        void interrupt_transport() override {
            std::lock_guard<std::mutex> lock(mutex_);
            ++interrupt_calls_;
            interrupted_ = true;
            transport_open_ = false;
            changed_.notify_all();
            if (throw_on_interrupt_) throw std::runtime_error("injected interrupt cleanup failure");
        }

        void disconnect_transport() override {
            std::lock_guard<std::mutex> lock(mutex_);
            ++disconnect_calls_;
            transport_open_ = false;
            if (throw_on_disconnect_) throw std::runtime_error("injected disconnect cleanup failure");
        }

    private:
        mutable std::mutex mutex_;
        std::condition_variable changed_;
        Bytes input_;
        size_t offset_ = 0;
        std::deque<int> read_actions_;
        size_t read_calls_ = 0;
        size_t send_calls_ = 0;
        size_t interrupt_calls_ = 0;
        size_t disconnect_calls_ = 0;
        bool transport_open_ = false;
        bool block_read_ = false;
        bool interrupted_ = false;
        bool throw_on_interrupt_ = false;
        bool throw_on_disconnect_ = false;
        bool has_planned_send_ = false;
        TlsOperationStatus planned_send_status_ = TlsOperationStatus::Complete;
        size_t planned_send_bytes_ = 0;
    };

    static const uint8_t kTestPsk[] = {0x41, 0x29, 0x7c, 0x10, 0x55, 0xa2, 0xfe, 0x03};

    static unsigned int test_psk_server_callback(
        SSL*, const char*, unsigned char* psk, unsigned int max_psk_length
    ) {
        if (sizeof(kTestPsk) > max_psk_length) return 0;
        std::memcpy(psk, kTestPsk, sizeof(kTestPsk));
        return static_cast<unsigned int>(sizeof(kTestPsk));
    }

    class LoopbackPskServer final {
    public:
        using Action = std::function<void(SSL*)>;

        explicit LoopbackPskServer(
            Action action = {}, bool stall_before_tls = false, bool hold_after_tls = false,
            size_t initial_read_bytes = 0, bool reset_after_accept = false
        ) : action_(std::move(action)), stall_before_tls_(stall_before_tls), hold_after_tls_(hold_after_tls),
            initial_read_bytes_(initial_read_bytes), reset_after_accept_(reset_after_accept) {
            listener_ = socket(AF_INET, SOCK_STREAM, 0);
            check(listener_ >= 0, "loopback TLS listener created");
            int reuse = 1;
            setsockopt(listener_, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
            sockaddr_in address{};
            address.sin_family = AF_INET;
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            address.sin_port = 0;
            check(bind(listener_, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0,
                  "loopback TLS listener bound");
            socklen_t address_length = sizeof(address);
            check(getsockname(listener_, reinterpret_cast<sockaddr*>(&address), &address_length) == 0,
                  "loopback TLS port obtained");
            port_ = ntohs(address.sin_port);
            check(listen(listener_, 1) == 0, "loopback TLS listener started");
            worker_ = std::thread([this] { run(); });
        }

        ~LoopbackPskServer() {
            release();
            if (listener_ >= 0) {
                shutdown(listener_, SHUT_RDWR);
                close(listener_);
                listener_ = -1;
            }
            if (worker_.joinable()) worker_.join();
        }

        uint16_t port() const { return port_; }

        bool wait_for_accept(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return accepted_; });
        }

        bool wait_for_handshake(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return handshake_complete_ || server_done_; });
        }

        bool wait_for_initial_data(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return initial_data_read_ > 0 || server_done_; });
        }

        size_t initial_data_read() const { std::lock_guard<std::mutex> lock(mutex_); return initial_data_read_; }

        void release() {
            std::lock_guard<std::mutex> lock(mutex_);
            released_ = true;
            changed_.notify_all();
        }

        bool server_done() const { std::lock_guard<std::mutex> lock(mutex_); return server_done_; }

    private:
        void wait_until_released() {
            std::unique_lock<std::mutex> lock(mutex_);
            changed_.wait(lock, [this] { return released_; });
        }

        void run() {
            const int client = accept(listener_, nullptr, nullptr);
            {
                std::lock_guard<std::mutex> lock(mutex_);
                accepted_ = client >= 0;
                changed_.notify_all();
            }
            if (client < 0) {
                finish();
                return;
            }
            if (reset_after_accept_) {
                linger reset{1, 0};
                setsockopt(client, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset));
                close(client);
                finish();
                return;
            }
            if (stall_before_tls_) {
                wait_until_released();
                close(client);
                finish();
                return;
            }

            SSL_CTX* context = SSL_CTX_new(TLS_server_method());
            if (!context) {
                close(client);
                finish();
                return;
            }
            SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION);
            SSL_CTX_set_max_proto_version(context, TLS1_2_VERSION);
            SSL_CTX_set_security_level(context, 0);
            const bool configured = SSL_CTX_set_cipher_list(
                context, "PSK-AES256-CBC-SHA384:PSK-AES128-CBC-SHA"
            ) == 1;
            SSL_CTX_set_psk_server_callback(context, test_psk_server_callback);
            SSL* ssl = configured ? SSL_new(context) : nullptr;
            if (ssl) SSL_set_fd(ssl, client);
            const bool accepted = ssl && SSL_accept(ssl) == 1;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                handshake_complete_ = accepted;
                changed_.notify_all();
            }
            if (accepted && hold_after_tls_) {
                if (action_) action_(ssl);
                if (initial_read_bytes_ > 0) {
                    Bytes prefix(initial_read_bytes_);
                    size_t total = 0;
                    while (total < prefix.size()) {
                        const int amount = SSL_read(ssl, prefix.data() + total, static_cast<int>(prefix.size() - total));
                        if (amount <= 0) break;
                        total += static_cast<size_t>(amount);
                    }
                    std::lock_guard<std::mutex> lock(mutex_);
                    initial_data_read_ = total;
                    changed_.notify_all();
                }
                wait_until_released();
            } else if (accepted && action_) {
                action_(ssl);
            }
            if (ssl) SSL_free(ssl);
            SSL_CTX_free(context);
            close(client);
            finish();
        }

        void finish() {
            std::lock_guard<std::mutex> lock(mutex_);
            server_done_ = true;
            changed_.notify_all();
        }

        int listener_ = -1;
        uint16_t port_ = 0;
        Action action_;
        bool stall_before_tls_ = false;
        bool hold_after_tls_ = false;
        size_t initial_read_bytes_ = 0;
        bool reset_after_accept_ = false;
        mutable std::mutex mutex_;
        std::condition_variable changed_;
        bool accepted_ = false;
        bool handshake_complete_ = false;
        bool released_ = false;
        bool server_done_ = false;
        size_t initial_data_read_ = 0;
        std::thread worker_;
    };

    int main() {
        // Exercise the adapted TLS transport against real loopback TLS-PSK peers.
        {
            std::atomic<bool> server_received{false};
            const Bytes expected{0x10, 0x20, 0x30, 0x40, 0x50, 0x60};
            LoopbackPskServer server([&](SSL* ssl) {
                Bytes received(expected.size());
                size_t total = 0;
                while (total < received.size()) {
                    const int amount = SSL_read(ssl, received.data() + total, static_cast<int>(received.size() - total));
                    if (amount <= 0) break;
                    total += static_cast<size_t>(amount);
                }
                server_received = total == expected.size() && received == expected;
            });
            TlsPskClient client;
            const auto connect_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            check(client.connect_until("127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), connect_deadline) ==
                      TlsOperationStatus::Complete && client.is_connected(),
                  "loopback TLS-PSK handshake completes with nonblocking client socket");
            std::atomic<int> blocked_read_result{99};
            std::thread blocked_reader([&] {
                uint8_t byte = 0;
                blocked_read_result = client.recv(&byte, sizeof(byte), -1);
            });
            std::this_thread::sleep_for(std::chrono::milliseconds(40));
            const TlsTransferResult sent = client.send(expected.data(), expected.size(), 500);
            check(sent.status == TlsOperationStatus::Complete && sent.completed_bytes == expected.size(),
                  "TLS writer progresses while the peer-facing reader waits indefinitely");
            for (int i = 0; i < 100 && !server_received.load(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(5));
            check(server_received.load(), "loopback TLS peer receives the complete application write");
            client.interrupt();
            blocked_reader.join();
            check(blocked_read_result == -1, "TLS receive cancellation wakes the indefinite reader");
            client.disconnect();
        }
        {
            LoopbackPskServer server({}, true, false);
            TlsPskClient client;
            const auto started = std::chrono::steady_clock::now();
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), started + std::chrono::milliseconds(120)
            );
            const auto elapsed = std::chrono::steady_clock::now() - started;
            check(server.wait_for_accept(std::chrono::milliseconds(1000)), "TLS timeout peer accepts TCP before stalling handshake");
            check(result == TlsOperationStatus::TimedOut && !client.is_connected(),
                  "TLS handshake timeout returns an explicit timeout without publishing a connection");
            check(elapsed < std::chrono::seconds(2), "TLS handshake wait remains within its monotonic deadline bound");
            server.release();
        }
        {
            LoopbackPskServer server({}, false, false, 0, true);
            TlsPskClient client;
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk),
                std::chrono::steady_clock::now() + std::chrono::seconds(2)
            );
            check(server.wait_for_accept(std::chrono::milliseconds(1000)), "reset peer accepts then resets TLS socket");
            check(result == TlsOperationStatus::Disconnected && !client.is_connected(),
                  "peer reset during TLS negotiation remains a disconnected, unpublished session");
            client.disconnect();
            client.disconnect();
            check(!client.is_connected(), "repeated TLS failure cleanup remains safe and terminal");
        }
        {
            struct sigaction action{};
            struct sigaction previous{};
            action.sa_handler = ignore_test_signal;
            sigemptyset(&action.sa_mask);
            action.sa_flags = 0;
            check(sigaction(SIGUSR1, &action, &previous) == 0, "temporary EINTR test handler installed");
            LoopbackPskServer server({}, true, false);
            TlsPskClient client;
            std::atomic<TlsOperationStatus> connect_result{TlsOperationStatus::TLSFailure};
            std::atomic<bool> connector_started{false};
            pthread_t connector_thread{};
            const auto started = std::chrono::steady_clock::now();
            std::thread connector([&] {
                connector_thread = pthread_self();
                connector_started.store(true);
                connect_result = client.connect_until(
                    "127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), started + std::chrono::milliseconds(220)
                );
            });
            check(server.wait_for_accept(std::chrono::milliseconds(1000)), "EINTR peer accepts TCP while TLS waits");
            while (!connector_started.load()) std::this_thread::yield();
            std::this_thread::sleep_for(std::chrono::milliseconds(40));
            check(pthread_kill(connector_thread, SIGUSR1) == 0, "signal interrupts the TLS polling thread");
            connector.join();
            sigaction(SIGUSR1, &previous, nullptr);
            const auto elapsed = std::chrono::steady_clock::now() - started;
            check(connect_result == TlsOperationStatus::TimedOut,
                  "interrupted TLS poll continues against the original deadline");
            check(elapsed < std::chrono::seconds(1), "EINTR cannot extend the handshake wait without bound");
            server.release();
        }
        {
            LoopbackPskServer server({}, true, false);
            TlsPskClient client;
            std::atomic<TlsOperationStatus> connect_result{TlsOperationStatus::TLSFailure};
            const auto started = std::chrono::steady_clock::now();
            std::thread connector([&] {
                connect_result = client.connect_until(
                    "127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), started + std::chrono::seconds(5)
                );
            });
            check(server.wait_for_accept(std::chrono::milliseconds(1000)), "cancelled TLS peer accepts TCP before handshake");
            client.interrupt();
            connector.join();
            check(connect_result == TlsOperationStatus::Cancelled && !client.is_connected(),
                  "TLS connect cancellation is distinct from handshake failure and never publishes a session");
            check(std::chrono::steady_clock::now() - started < std::chrono::seconds(2),
                  "TLS connect cancellation promptly interrupts the handshake poll");
            client.disconnect();
            server.release();
        }
        {
            LoopbackPskServer server({}, false, true, 1);
            TlsPskClient client;
            check(client.connect_until("127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk),
                                       std::chrono::steady_clock::now() + std::chrono::seconds(2)) ==
                      TlsOperationStatus::Complete,
                  "send-timeout peer completes TLS before withholding reads");
            check(server.wait_for_handshake(std::chrono::milliseconds(1000)), "send-timeout peer is ready and not reading");
            Bytes large(16 * 1024 * 1024, 0x5a);
            const auto started = std::chrono::steady_clock::now();
            const TlsTransferResult result = client.send(large.data(), large.size(), 120);
            check(server.wait_for_initial_data(std::chrono::milliseconds(500)) && server.initial_data_read() > 0,
                  "timeout fixture observes a real partial TLS transfer before withholding further reads");
            check(result.status == TlsOperationStatus::TimedOut && result.completed_bytes < large.size(),
                  "large TLS send stops at its finite deadline with an incomplete or unknown transfer");
            check(std::chrono::steady_clock::now() - started < std::chrono::seconds(2) && !client.is_connected(),
                  "timed-out TLS send is bounded and makes the uncertain stream unusable");
            server.release();
            client.disconnect();
        }
        {
            LoopbackPskServer server({}, false, true);
            TlsPskClient client;
            check(client.connect_until("127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk),
                                       std::chrono::steady_clock::now() + std::chrono::seconds(2)) ==
                      TlsOperationStatus::Complete,
                  "send-cancellation peer completes TLS before withholding reads");
            check(server.wait_for_handshake(std::chrono::milliseconds(1000)), "send-cancellation peer is ready");
            Bytes large(16 * 1024 * 1024, 0x6b);
            std::atomic<TlsOperationStatus> send_result{TlsOperationStatus::TLSFailure};
            std::thread sender([&] {
                send_result = client.send(large.data(), large.size(), 5000).status;
            });
            std::this_thread::sleep_for(std::chrono::milliseconds(60));
            client.interrupt();
            sender.join();
            check(send_result == TlsOperationStatus::Cancelled && !client.is_connected(),
                  "TLS send cancellation interrupts polling and reports an unknown incomplete transfer");
            server.release();
            client.disconnect();
        }
        {
            LoopbackPskServer server({}, true, false);
            CdTunnel tunnel;
            rppairing_tunnel_info_t output{};
            std::memset(&output, 0x3c, sizeof(output));
            const rppairing_error_t result = tunnel.connect(
                "127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), &output, 120
            );
            check(server.wait_for_accept(std::chrono::milliseconds(1000)), "CDTunnel timeout peer accepts TCP before TLS stalls");
            check(result == RPPAIRING_E_TIMEOUT && !tunnel.is_open(),
                  "CDTunnel surfaces the shared TCP and TLS connection deadline as timeout");
            check(output.server_rsd_port == 0x3c3c && output.server_address[0] == 0x3c,
                  "timed-out TLS connection does not publish tunnel output");
            server.release();
        }
        {
            LoopbackPskServer server({}, true, false);
            CdTunnel tunnel;
            rppairing_tunnel_info_t output{};
            std::memset(&output, 0x5a, sizeof(output));
            std::atomic<rppairing_error_t> connect_result{RPPAIRING_E_UNKNOWN_ERROR};
            std::thread connector([&] {
                connect_result = tunnel.connect(
                    "127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), &output, 5000
                );
            });
            check(server.wait_for_accept(std::chrono::milliseconds(1000)), "CDTunnel peer accepts TCP during TLS negotiation");
            tunnel.close();
            connector.join();
            check(connect_result == RPPAIRING_E_CONN_FAILED && !tunnel.is_open(),
                  "closing during TLS negotiation cancels the connection attempt");
            check(output.server_rsd_port == 0x5a5a && output.server_address[0] == 0x5a,
                  "failed or cancelled TLS handshake never publishes tunnel information");
            server.release();
        }
        {
            std::atomic<bool> response_sent{false};
            LoopbackPskServer server([&](SSL* ssl) {
                auto read_exact = [ssl](uint8_t* output, size_t length) {
                    size_t total = 0;
                    while (total < length) {
                        const int amount = SSL_read(ssl, output + total, static_cast<int>(length - total));
                        if (amount <= 0) return false;
                        total += static_cast<size_t>(amount);
                    }
                    return true;
                };
                uint8_t header[10]{};
                if (!read_exact(header, sizeof(header))) return;
                const size_t request_length = (static_cast<size_t>(header[8]) << 8) | header[9];
                Bytes request(request_length);
                if (!read_exact(request.data(), request.size())) return;
                const std::string json = "{\"type\":\"clientHandshakeResponse\",\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1234,\"mtu\":16000,\"netmask\":\"ffff::\"}";
                Bytes frame{'C', 'D', 'T', 'u', 'n', 'n', 'e', 'l',
                            static_cast<uint8_t>(json.size() >> 8), static_cast<uint8_t>(json.size())};
                frame.insert(frame.end(), json.begin(), json.end());
                size_t total = 0;
                while (total < frame.size()) {
                    const int amount = SSL_write(ssl, frame.data() + total, static_cast<int>(frame.size() - total));
                    if (amount <= 0) return;
                    total += static_cast<size_t>(amount);
                }
                response_sent = true;
            }, false, true);
            CdTunnel tunnel;
            rppairing_tunnel_info_t info{};
            check(tunnel.connect("127.0.0.1", server.port(), kTestPsk, sizeof(kTestPsk), &info, 2000) == RPPAIRING_E_SUCCESS &&
                  tunnel.is_open() && response_sent.load(),
                  "loopback peer establishes a complete CDTunnel handshake before blocked-send test");
            const Bytes packet = ipv6_tcp_packet(UINT16_MAX);
            std::atomic<bool> writer_started{false};
            std::atomic<bool> close_returned{false};
            std::atomic<bool> success_after_close{false};
            std::thread writer([&] {
                writer_started = true;
                for (;;) {
                    const rppairing_error_t status = tunnel.send_packet(packet.data(), packet.size());
                    if (status == RPPAIRING_E_SUCCESS) {
                        if (close_returned.load()) success_after_close = true;
                        continue;
                    }
                    break;
                }
            });
            while (!writer_started.load()) std::this_thread::yield();
            std::this_thread::sleep_for(std::chrono::milliseconds(80));
            const auto close_started = std::chrono::steady_clock::now();
            tunnel.close();
            close_returned = true;
            writer.join();
            check(std::chrono::steady_clock::now() - close_started < std::chrono::seconds(2),
                  "CdTunnel close interrupts a blocked or backpressured TLS sender promptly");
            check(!success_after_close.load() && !tunnel.is_open(),
                  "terminal close cannot be followed by a successful packet-send result");
            server.release();
        }

        // MTU and packet arithmetic boundaries, including the full 16-bit MTU.
        size_t mss = 0, tcp_size = 0, packet_size = 0;
        check(!validate_tcp_mtu(0, &mss), "zero MTU rejected");
        check(!validate_tcp_mtu(59, &mss), "MTU below headers rejected");
        check(!validate_tcp_mtu(60, &mss), "zero effective MSS rejected");
        check(validate_tcp_mtu(61, &mss) && mss == 1, "minimum positive MSS accepted");
        check(validate_tcp_mtu(65535, &mss) && mss == 65475, "MTU 65535 accepted without narrowing");
        check(!validate_tcp_mtu(65536, &mss), "MTU 65536 rejected");
        check(!validate_tcp_mtu(65537, &mss), "MTU 65537 rejected");
        ParsedTunnelHandshake peer{};
        const std::string valid_peer = "{\"type\":\"clientHandshakeResponse\",\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":65535,\"mtu\":65535,\"netmask\":\"ffff::\"}";
        check(parse_cdtunnel_handshake_json(valid_peer, peer) && peer.server_rsd_port == 65535 && peer.mtu == 65535,
              "peer maximum port and MTU parsed without narrowing");
        check(validate_tcp_mtu(peer.mtu, &mss), "peer maximum MTU accepted by TCP validator");
        check(!parse_cdtunnel_handshake_json("{\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1,\"mtu\":65536}", peer),
              "peer MTU 65536 rejected before narrowing");
        check(!parse_cdtunnel_handshake_json("{\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":65536,\"mtu\":16000}", peer),
              "peer port 65536 rejected before narrowing");
        check(!parse_cdtunnel_handshake_json("{\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1,\"mtu\":-1}", peer),
              "negative peer MTU rejected");
        check(!parse_cdtunnel_handshake_json("{\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1,\"mtu\":18446744073709551616}", peer),
              "overflowing peer MTU rejected");
        check(!parse_cdtunnel_handshake_json("{\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1,\"mtu\":1,\"mtu\":2}", peer),
              "duplicate peer MTU rejected");
        check(!parse_cdtunnel_handshake_json("{\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1,\"mtu\":\"16000\"}", peer),
              "wrong peer MTU type rejected");
        check(!parse_cdtunnel_handshake_json("{\"metadata\":{\"mtu\":65535},\"address\":\"fd00::1\",\"serverAddress\":\"fd00::2\",\"serverRSDPort\":1}", peer),
              "nested metadata cannot satisfy top-level MTU");
        check(validate_tcp_packet_size(0, 61, &tcp_size, &packet_size) && tcp_size == 20 && packet_size == 60,
              "zero TCP payload preserves header packet");
        check(validate_tcp_packet_size(65475, 65535, &tcp_size, &packet_size) && packet_size == 65535,
              "maximum MTU payload accepted");
        check(!validate_tcp_packet_size(65476, 65535, &tcp_size, &packet_size), "payload above MTU rejected");
        check(!validate_tcp_packet_size(std::numeric_limits<size_t>::max(), 65535, nullptr, nullptr), "size overflow rejected");
        check(validate_tcp_packet_size(65474, 65535, nullptr, nullptr), "payload immediately below maximum accepted");
        check(!validate_tcp_packet_size(65476, 65535, nullptr, nullptr), "payload immediately above maximum rejected");
        check(!validate_tcp_packet_size(1, 60, nullptr, nullptr), "MSS underflow rejected");
        check(validate_tcp_packet_size(1, 61, nullptr, nullptr), "one byte valid at minimum MTU");
        {
            CdTunnel tunnel;
            VirtualTcpStream stream(tunnel);
            uint8_t truncated[59] = {};
            truncated[0] = 0x60; truncated[5] = 20; truncated[6] = 6;
            check(stream.handle_incoming_packet(truncated, sizeof(truncated)) == -2, "truncated IPv6/TCP packet rejected");
            uint8_t bad_offset[60] = {};
            bad_offset[0] = 0x60; bad_offset[5] = 20; bad_offset[6] = 6; bad_offset[52] = 0xf0;
            check(stream.handle_incoming_packet(bad_offset, sizeof(bad_offset)) == -2, "invalid TCP header offset rejected");
            check(stream.recv_exact_status(nullptr, 1, 1) == TcpReceiveResult::InvalidArgument, "null exact-read buffer rejected");
            check(stream.recv_exact_status(nullptr, 0, 1) == TcpReceiveResult::Complete, "empty exact read is bounded");
        }

        // HTTP/2 header validation and all frame-controlled resource budgets.
        H2FrameHeader frame{};
        const auto data_header = h2_header(0, H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT);
        check(parse_h2_frame_header(data_header.data(), data_header.size(), frame), "valid empty DATA frame accepted");
        check(frame.length == 0 && frame.stream_id == 1, "frame header decoded");
        check(!parse_h2_frame_header(data_header.data(), 8, frame), "truncated frame header rejected");
        const auto huge_header = h2_header(0x00ffffff, H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT);
        check(!parse_h2_frame_header(huge_header.data(), huge_header.size(), frame), "0xffffff frame rejected before allocation");
        const auto over_header = h2_header(16385, H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT);
        check(!parse_h2_frame_header(over_header.data(), over_header.size(), frame), "frame above 16 KiB rejected");
        const auto max_header = h2_header(16384, H2_FRAME_DATA, H2_FLAG_NONE, H2_STREAM_ROOT);
        check(parse_h2_frame_header(max_header.data(), max_header.size(), frame), "16 KiB frame boundary accepted");
        const auto wrong_stream = h2_header(0, H2_FRAME_DATA, H2_FLAG_NONE, 5);
        check(!parse_h2_frame_header(wrong_stream.data(), wrong_stream.size(), frame), "unexpected DATA stream rejected");
        const auto bad_settings = h2_header(5, H2_FRAME_SETTINGS, H2_FLAG_NONE, 0);
        check(!parse_h2_frame_header(bad_settings.data(), bad_settings.size(), frame), "invalid SETTINGS length rejected");
        const auto extension = h2_header(3, 0xa0, 0, 17);
        check(parse_h2_frame_header(extension.data(), extension.size(), frame), "unknown extension frame is bounded and ignored");
        const uint8_t extension_bytes[3] = {1, 2, 3};
        check(validate_h2_frame_payload(frame, extension_bytes, sizeof(extension_bytes)), "unknown frame payload safely skipped");
        const auto padded_data = h2_header(2, H2_FRAME_DATA, 0x08, 1);
        check(parse_h2_frame_header(padded_data.data(), padded_data.size(), frame), "padded DATA header accepted");
        const uint8_t excessive_padding[2] = {2, 0};
        check(!validate_h2_frame_payload(frame, excessive_padding, sizeof(excessive_padding)), "excessive DATA padding rejected");
        H2SequenceState sequence{};
        H2FrameHeader continuation{};
        const auto headers_open = h2_header(0, H2_FRAME_HEADERS, 0, H2_STREAM_ROOT);
        check(parse_h2_frame_header(headers_open.data(), headers_open.size(), continuation) &&
              accept_h2_sequence(sequence, continuation) && sequence.continuation_stream == H2_STREAM_ROOT,
              "fragmented HEADERS starts continuation sequence");
        check(!accept_h2_sequence(sequence, frame), "interleaved extension frame rejected during continuation");
        const auto wrong_continuation = h2_header(0, 9, 0x04, H2_STREAM_REPLY);
        check(parse_h2_frame_header(wrong_continuation.data(), wrong_continuation.size(), continuation) &&
              !accept_h2_sequence(sequence, continuation), "wrong continuation stream rejected");
        const auto final_continuation = h2_header(0, 9, 0x04, H2_STREAM_ROOT);
        check(parse_h2_frame_header(final_continuation.data(), final_continuation.size(), continuation) &&
              accept_h2_sequence(sequence, continuation) && sequence.continuation_stream == 0,
              "matching final continuation accepted");
        check(!accept_h2_sequence(sequence, continuation), "unsolicited continuation rejected");
        size_t bounded = 0;
        check(bounded_size_add(kRsdMaxAggregateBytes - 1, 1, kRsdMaxAggregateBytes, bounded) && bounded == kRsdMaxAggregateBytes,
              "aggregate exact boundary accepted");
        check(!bounded_size_add(kRsdMaxAggregateBytes, 1, kRsdMaxAggregateBytes, bounded), "aggregate overflow rejected");
        check(!bounded_size_add(std::numeric_limits<size_t>::max(), 1, std::numeric_limits<size_t>::max(), bounded),
              "size addition overflow rejected");
        size_t processed = 0;
        for (size_t i = 0; i < kRsdMaxFrames; ++i) check(consume_rsd_frame_budget(processed), "frame budget slot accepted");
        check(!consume_rsd_frame_budget(processed), "frame budget exhaustion rejected");
        const auto now = std::chrono::steady_clock::now();
        check(deadline_remaining_ms(now, now) == 0, "expired deadline stops parser");
        check(deadline_remaining_ms(now + std::chrono::seconds(1), now) > 0, "live deadline has bounded remainder");

        // Typed XPC envelope and RSD service table using the accepted wire format.
        const Bytes valid_object = xpc_object(response_node(service_node(node_string("65535"))));
        XpcValue decoded{};
        check(decode_xpc_object(valid_object.data(), valid_object.size(), decoded), "valid typed XPC object decoded");
        std::map<std::string, RsdService> services;
        check(decode_rsd_response(decoded, services), "valid RSD response and service table decoded");
        check(services.size() == 1 && services.at("com.apple.test").port == 65535, "port 65535 preserved");
        check(services.at("com.apple.test").name == "com.apple.test" &&
              services.at("com.apple.test").entitlement == "com.apple.test" &&
              services.at("com.apple.test").uses_remote_xpc, "all service fields initialized");
        const Bytes missing_protocol_object = xpc_object(node_dict({
            {"Properties", node_dict({})}, {"Services", node_dict({{"com.apple.test", service_node(node_string("1234"))}})},
            {"UUID", node_string("uuid")}
        }));
        check(decode_xpc_object(missing_protocol_object.data(), missing_protocol_object.size(), decoded) &&
              !decode_rsd_response(decoded, services), "missing RSD protocol field rejected");
        const Bytes wrong_properties_object = xpc_object(node_dict({
            {"MessagingProtocolVersion", node_uint(7)}, {"Properties", node_string("wrong")},
            {"Services", node_dict({{"com.apple.test", service_node(node_string("1234"))}})},
            {"UUID", node_string("uuid")}
        }));
        check(decode_xpc_object(wrong_properties_object.data(), wrong_properties_object.size(), decoded) &&
              !decode_rsd_response(decoded, services), "unexpected RSD Properties type rejected");
        size_t consumed = 0;
        XpcValue wrapped{};
        const Bytes wrapped_bytes = xpc_wrapper(valid_object);
        check(decode_xpc_envelope(wrapped_bytes.data(), 10, consumed, wrapped) == EnvelopeResult::Incomplete,
              "partial XPC wrapper remains partial");
        check(decode_xpc_envelope(wrapped_bytes.data(), wrapped_bytes.size(), consumed, wrapped) == EnvelopeResult::Complete &&
              consumed == wrapped_bytes.size(), "complete XPC wrapper accepted");
        Bytes bad_envelope(24, 0); bad_envelope[0] = 0x92; bad_envelope[1] = 0x0b; bad_envelope[2] = 0xb0; bad_envelope[3] = 0x29;
        for (unsigned i = 8; i < 16; ++i) bad_envelope[i] = 0xff;
        check(decode_xpc_envelope(bad_envelope.data(), bad_envelope.size(), consumed, wrapped) == EnvelopeResult::Invalid,
              "overflowing XPC envelope length rejected");

        const auto invalid_service = [&](const Bytes& service, const std::string& name = "com.apple.test") {
            XpcValue root{};
            const Bytes object = xpc_object(response_node(service, name));
            if (!decode_xpc_object(object.data(), object.size(), root)) return true;
            std::map<std::string, RsdService> output{{"sentinel", RsdService{"sentinel", 1234, "ent", false}}};
            const bool accepted = decode_rsd_services(root, output);
            return !accepted && output.size() == 1 && output.at("sentinel").port == 1234;
        };
        check(invalid_service(service_node(node_string("0"))), "port zero rejected without changing last-good output");
        check(invalid_service(service_node(node_string("65536"))), "port 65536 rejected");
        check(invalid_service(service_node(node_int(-1))), "negative port rejected");
        check(invalid_service(service_node(node_uint(std::numeric_limits<uint64_t>::max()))), "full-width port overflow rejected");
        check(invalid_service(service_node(node_string("12x"))), "malformed port rejected");
        check(invalid_service(service_node(node_bool(true))), "unexpected port type rejected");
        check(invalid_service(service_node(node_string("1234"), false)), "missing entitlement rejected");
        check(invalid_service(service_node(node_string("1234")), "com..apple.bad"), "invalid service name rejected");
        check(invalid_service(node_string("not-a-dictionary")), "service record type rejected");
        check(invalid_service(service_node(node_string("1234"), true, false), "broken"), "invalid service identifier rejected");
        const Bytes duplicate_required = node_dict_pairs({
            {"Entitlement", node_string("com.apple.test")}, {"Port", node_string("1234")}, {"Port", node_string("4321")}
        });
        check(invalid_service(duplicate_required), "duplicate required fields rejected");
        const Bytes duplicate_services = node_dict_pairs({{"com.apple.test", service_node(node_string("1234"))},
                                                          {"com.apple.test", service_node(node_string("4321"))}});
        const Bytes duplicate_root = xpc_object(node_dict({
            {"MessagingProtocolVersion", node_uint(7)}, {"Properties", node_dict({})},
            {"Services", duplicate_services}, {"UUID", node_string("uuid")}
        }));
        check(!decode_xpc_object(duplicate_root.data(), duplicate_root.size(), decoded), "duplicate service key rejected by XPC decoder");

        // Malformed XPC tags, lengths, nesting, element counts and byte budgets.
        Bytes unknown_type; test_u32(unknown_type, XPC_OBJECT_MAGIC); test_u32(unknown_type, XPC_OBJECT_VERSION); test_u32(unknown_type, 0xdeadbeef);
        check(!decode_xpc_object(unknown_type.data(), unknown_type.size(), decoded), "unknown XPC type rejected");
        Bytes truncated_string; test_u32(truncated_string, XPC_OBJECT_MAGIC); test_u32(truncated_string, XPC_OBJECT_VERSION);
        test_u32(truncated_string, XPC_TYPE_STRING); test_u32(truncated_string, 16); truncated_string.push_back('x');
        check(!decode_xpc_object(truncated_string.data(), truncated_string.size(), decoded), "truncated string rejected");
        Bytes bad_dict; test_u32(bad_dict, XPC_OBJECT_MAGIC); test_u32(bad_dict, XPC_OBJECT_VERSION);
        test_u32(bad_dict, XPC_TYPE_DICTIONARY); test_u32(bad_dict, 3);
        check(!decode_xpc_object(bad_dict.data(), bad_dict.size(), decoded), "short dictionary body rejected");
        Bytes too_many; test_u32(too_many, XPC_OBJECT_MAGIC); test_u32(too_many, XPC_OBJECT_VERSION);
        test_u32(too_many, XPC_TYPE_ARRAY); test_u32(too_many, 4); test_u32(too_many, 4097);
        check(!decode_xpc_object(too_many.data(), too_many.size(), decoded), "excessive element count rejected");
        Bytes too_deep = node_string("leaf");
        for (int i = 0; i < 18; ++i) too_deep = node_array({too_deep});
        const Bytes too_deep_object = xpc_object(too_deep);
        check(!decode_xpc_object(too_deep_object.data(), too_deep_object.size(), decoded), "excessive nesting rejected");
        Bytes oversize_string; test_u32(oversize_string, XPC_OBJECT_MAGIC); test_u32(oversize_string, XPC_OBJECT_VERSION);
        test_u32(oversize_string, XPC_TYPE_STRING); test_u32(oversize_string, 4098);
        check(!decode_xpc_object(oversize_string.data(), oversize_string.size(), decoded), "oversized string rejected before allocation");
        Bytes oversize_data; test_u32(oversize_data, XPC_OBJECT_MAGIC); test_u32(oversize_data, XPC_OBJECT_VERSION);
        test_u32(oversize_data, XPC_TYPE_DATA); test_u32(oversize_data, 262145);
        check(!decode_xpc_object(oversize_data.data(), oversize_data.size(), decoded), "oversized binary data rejected before allocation");
        const Bytes valid_data_object = xpc_object(node_dict({{"Data", node_data(Bytes{1, 2, 3, 4})}}));
        check(decode_xpc_object(valid_data_object.data(), valid_data_object.size(), decoded), "bounded binary field accepted");
        Bytes bad_array; test_u32(bad_array, XPC_OBJECT_MAGIC); test_u32(bad_array, XPC_OBJECT_VERSION);
        test_u32(bad_array, XPC_TYPE_ARRAY); test_u32(bad_array, 4); test_u32(bad_array, 1);
        check(!decode_xpc_object(bad_array.data(), bad_array.size(), decoded), "truncated array rejected");

        // Exact/alias selection: no prefix, substring or ambiguous dispatch.
        std::map<std::string, RsdService> selection{
            {"com.apple.good.remote", RsdService{"com.apple.good.remote", 44, "ent", false}},
            {"com.apple.good.remote.trusted", RsdService{"com.apple.good.remote.trusted", 45, "ent", false}},
            {"com.apple.good-extra", RsdService{"com.apple.good-extra", 46, "ent", false}}
        };
        check(select_service_port(selection, "com.apple.good") == 0, "ambiguous service aliases fail closed");
        selection.erase("com.apple.good.remote.trusted");
        check(select_service_port(selection, "com.apple.good") == 44, "single validated alias selected");
        check(select_service_port(selection, "com.apple.good-ex") == 0, "prefix match cannot dispatch unrelated service");
        check(select_service_port(selection, "apple") == 0, "substring match cannot dispatch unrelated service");
        check(select_service_port(selection, "com.apple.good-extra") == 46, "exact service name selected");

        // CD tunnel receive framing uses the production recv_packet path over a controlled transport seam.
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(packet);
            std::array<uint8_t, 128> output{};
            output.fill(0xA5);
            size_t received = 0;
            const auto result = tunnel.recv_packet(output.data(), output.size(), &received, 1000);
            check(result == RPPAIRING_E_SUCCESS && received == packet.size(), "valid complete IPv6/TCP packet received");
            check(std::memcmp(output.data(), packet.data(), packet.size()) == 0, "complete packet published byte-for-byte");
            check(tunnel.is_open(), "valid packet keeps tunnel usable");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(packet);
            tunnel.plan({3, 17, 20, 7, 13});
            std::array<uint8_t, 128> output{};
            size_t received = 0;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_SUCCESS &&
                  received == packet.size() && std::memcmp(output.data(), packet.data(), packet.size()) == 0,
                  "partial TLS transport reads accumulate to one valid packet");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            const Bytes following = ipv6_tcp_packet(20);
            tunnel.append(packet);
            tunnel.append(following);
            std::array<uint8_t, 50> output{};
            output.fill(0xA5);
            size_t received = 88;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_INVALID_ARG,
                  "advertised packet larger than destination rejects");
            check(received == 0 && output[0] == 0xA5 && !tunnel.is_open(), "oversize failure publishes no partial packet and invalidates connection");
            check(tunnel.unread_bytes() == packet.size() + following.size() - kIpv6HeaderLength,
                  "oversize packet payload is not drained or reinterpreted");
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_CONN_FAILED,
                  "oversize packet cannot be followed by a successful read on same connection");
            const Bytes write_packet = ipv6_tcp_packet(20);
            check(tunnel.send_packet(write_packet.data(), write_packet.size()) == RPPAIRING_E_CONN_FAILED && tunnel.send_calls() == 0,
                  "oversize packet cannot be followed by a successful write on same connection");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes invalid = ipv6_tcp_packet(20, 4, 6);
            const Bytes following = ipv6_tcp_packet(20);
            tunnel.append(invalid);
            tunnel.append(following);
            std::array<uint8_t, 128> output{};
            output.fill(0xA5);
            size_t received = 99;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_MALFORMED_MESSAGE,
                  "invalid IPv6 version is terminal malformed framing");
            check(received == 0 && output[0] == 0xA5 && !tunnel.is_open(), "invalid header does not publish partial packet");
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_CONN_FAILED,
                  "bytes resembling a valid packet cannot resynchronize an invalid stream");
            check(tunnel.read_calls() == 1, "invalid packet stops before reading subsequent frame bytes");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes unsupported = ipv6_tcp_packet(20, 6, 17);
            tunnel.append(unsupported);
            std::array<uint8_t, 128> output{};
            size_t received = 9;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_MALFORMED_MESSAGE &&
                  received == 0 && !tunnel.is_open(), "unsupported next-header invalidates packet stream");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes short_tcp = ipv6_tcp_packet(19);
            tunnel.append(short_tcp);
            std::array<uint8_t, 128> output{};
            size_t received = 1;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_MALFORMED_MESSAGE &&
                  received == 0 && !tunnel.is_open(), "IPv6/TCP payload shorter than TCP header is rejected");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(Bytes(packet.begin(), packet.begin() + 9));
            tunnel.plan({9, 0});
            std::array<uint8_t, 128> output{};
            output.fill(0xA5);
            size_t received = 9;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TIMEOUT,
                  "truncated IPv6 header times out");
            check(received == 0 && output[0] == 0xA5 && !tunnel.is_open(), "partial header timeout invalidates without publication");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(Bytes(packet.begin(), packet.begin() + 45));
            tunnel.plan({40, 5, 0});
            std::array<uint8_t, 128> output{};
            output.fill(0xA5);
            size_t received = 9;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TIMEOUT,
                  "truncated IPv6 payload times out");
            check(received == 0 && output[0] == 0xA5 && !tunnel.is_open(), "partial payload timeout invalidates without publication");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(packet);
            tunnel.plan({40, -1});
            std::array<uint8_t, 128> output{};
            output.fill(0xA5);
            size_t received = 9;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TUNNEL_FAILED,
                  "transport disconnect during payload preserves transport failure");
            check(received == 0 && output[0] == 0xA5 && !tunnel.is_open(), "payload disconnect never publishes partial packet");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            tunnel.plan({0, 0});
            std::array<uint8_t, 128> output{};
            size_t received = 1;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TIMEOUT &&
                  tunnel.is_open() && received == 0 && tunnel.read_calls() == 1,
                  "zero-byte receive means finite timeout and terminates without retry");
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TIMEOUT &&
                  tunnel.is_open() && tunnel.read_calls() == 2,
                  "repeated zero-byte timeouts do not spin or poison an aligned stream");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            tunnel.append(ipv6_tcp_packet(20));
            std::array<uint8_t, 128> output{};
            size_t received = 9;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 0) == RPPAIRING_E_TIMEOUT &&
                  received == 0 && tunnel.read_calls() == 0 && tunnel.is_open(),
                  "expired deadline performs no receive and leaves an aligned stream usable");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(Bytes(packet.begin(), packet.begin() + 8));
            tunnel.plan({8, 0});
            std::array<uint8_t, 128> output{};
            size_t received = 0;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TIMEOUT &&
                  received == 0 && !tunnel.is_open(), "zero after partial header is terminal");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes packet = ipv6_tcp_packet(20);
            tunnel.append(Bytes(packet.begin(), packet.begin() + 46));
            tunnel.plan({40, 6, 0});
            std::array<uint8_t, 128> output{};
            size_t received = 0;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_TIMEOUT &&
                  received == 0 && !tunnel.is_open(), "zero after partial payload is terminal");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            tunnel.append(ipv6_tcp_packet(20));
            tunnel.plan({41});
            std::array<uint8_t, 128> output{};
            size_t received = 0;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_UNKNOWN_ERROR &&
                  received == 0 && !tunnel.is_open(), "transport over-report is rejected and invalidates");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            tunnel.throw_during_interrupt();
            const Bytes invalid = ipv6_tcp_packet(20, 4, 6);
            tunnel.append(invalid);
            std::array<uint8_t, 128> output{};
            size_t received = 0;
            check(tunnel.recv_packet(output.data(), output.size(), &received, 1000) == RPPAIRING_E_MALFORMED_MESSAGE,
                  "cleanup exception cannot replace primary malformed-frame error");
            tunnel.close();
            tunnel.close();
            check(tunnel.interrupt_calls() == 1 && tunnel.disconnect_calls() == 1,
                  "repeated failure and close release transport exactly once");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            const Bytes write_packet = ipv6_tcp_packet(20);
            check(tunnel.send_packet(write_packet.data(), write_packet.size()) == RPPAIRING_E_SUCCESS && tunnel.send_calls() == 1,
                  "valid packet write remains supported before invalidation");
            tunnel.close();
            check(tunnel.send_packet(write_packet.data(), write_packet.size()) == RPPAIRING_E_CONN_FAILED,
                  "write after connection invalidation is rejected");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            tunnel.plan_send_result(TlsOperationStatus::TimedOut, 9);
            const Bytes write_packet = ipv6_tcp_packet(20);
            check(tunnel.send_packet(write_packet.data(), write_packet.size()) == RPPAIRING_E_TIMEOUT,
                  "partial or unknown packet send preserves the timeout result");
            check(!tunnel.is_open() && tunnel.send_calls() == 1 && tunnel.interrupt_calls() == 1,
                  "timed-out packet send invalidates once and is never silently replayed");
            tunnel.close();
            check(tunnel.disconnect_calls() == 1, "timed-out transport drains and disconnects exactly once");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            tunnel.block_read_until_interrupted();
            std::array<uint8_t, 128> output{};
            size_t received = 0;
            std::atomic<int> receive_result{RPPAIRING_E_UNKNOWN_ERROR};
            std::thread reader([&] {
                receive_result = tunnel.recv_packet(output.data(), output.size(), &received, 60000);
            });
            check(tunnel.wait_for_read(std::chrono::milliseconds(1000)), "blocked native receive entered fixture");
            tunnel.close();
            reader.join();
            check(receive_result == RPPAIRING_E_TUNNEL_FAILED && received == 0,
                  "close interrupts active borrower and preserves disconnect result");
            check(tunnel.interrupt_calls() == 1 && tunnel.disconnect_calls() == 1,
                  "cleanup waits for receive borrower and disconnects once");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            tunnel.register_stream(1234, &stream);
            check(tunnel.wait_for_interrupt(std::chrono::milliseconds(1000)), "reader loop terminates on zero-byte no-progress");
            tunnel.close();
            check(tunnel.read_calls() == 1 && tunnel.interrupt_calls() == 1 && tunnel.disconnect_calls() == 1,
                  "reader loop cannot busy-loop on zero-byte reads");
        }
        {
            FixtureTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            const Bytes invalid = ipv6_tcp_packet(20, 4, 6);
            const Bytes following = ipv6_tcp_packet(20);
            tunnel.append(invalid);
            tunnel.append(following);
            tunnel.register_stream(1234, &stream);
            Bytes output(invalid.size());
            check(tunnel.recv_packet(output.data(), output.size(), nullptr, 1000) == RPPAIRING_E_UNAVAILABLE,
                  "manual packet receive cannot compete with background demultiplexer");
            check(tunnel.wait_for_interrupt(std::chrono::milliseconds(1000)), "reader invalidates rather than byte-scanning malformed frame");
            tunnel.close();
            check(tunnel.read_calls() == 1 && !tunnel.is_open(), "background reader never resynchronizes through untrusted bytes");
        }

        // Failed C ABI calls clear output parameters instead of publishing stale endpoints/results.
        rppairing_tunnel_t tunnel_handle = reinterpret_cast<rppairing_tunnel_t>(uintptr_t(1));
        rppairing_tunnel_info_t tunnel_info{};
        std::memset(&tunnel_info, 0x7f, sizeof(tunnel_info));
        check(rppairing_tunnel_connect(nullptr, 1, nullptr, 0, &tunnel_info, &tunnel_handle) == RPPAIRING_E_INVALID_ARG &&
              tunnel_handle == nullptr && tunnel_info.server_rsd_port == 0 && tunnel_info.mtu == 0,
              "invalid tunnel C ABI input clears outputs");
        rppairing_rsd_t rsd_handle = reinterpret_cast<rppairing_rsd_t>(uintptr_t(1));
        check(rppairing_rsd_connect(nullptr, &rsd_handle) == RPPAIRING_E_INVALID_ARG && rsd_handle == nullptr,
              "invalid RSD C ABI input clears handle");
        uint16_t service_port = 4567;
        check(rppairing_rsd_get_service_port(nullptr, "com.apple.test", &service_port) == RPPAIRING_E_INVALID_ARG && service_port == 0,
              "invalid service lookup clears endpoint");
        size_t received_packet_length = 123;
        check(rppairing_tunnel_recv_packet(nullptr, nullptr, 0, &received_packet_length, 0) == RPPAIRING_E_INVALID_ARG &&
              received_packet_length == 0, "invalid packet receive clears length");
        char* plist_output = reinterpret_cast<char*>(uintptr_t(1));
        size_t plist_length = 123;
        check(rppairing_service_stream_recv_plist(nullptr, &plist_output, &plist_length, 0) == RPPAIRING_E_INVALID_ARG &&
              plist_output == nullptr && plist_length == 0, "invalid service receive clears result");

        std::cout << "PASS " << assertions << " native assertions\n";
        return 0;
    }
    """#
}

import Foundation
import XCTest

final class BSTDEV0031Tests: XCTestCase {
    func testRPKTLSABIAndShutdownCorrectionsUnderSanitizers() throws {
        #if os(macOS)
        let root = repositoryRoot
        let dependency = root.appendingPathComponent("Dependencies/RemotePairingKit")
        let sourceDirectory = dependency.appendingPathComponent("src")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTDEV0031-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let harness = scratch.appendingPathComponent("rpk_lifecycle_harness.cpp")
        let cProbe = scratch.appendingPathComponent("rpk_abi_probe.c")
        let cObject = scratch.appendingPathComponent("rpk_abi_probe.o")
        let executable = scratch.appendingPathComponent("rpk_lifecycle_harness")
        try Self.nativeHarness.write(to: harness, atomically: true, encoding: .utf8)
        try Self.c11Probe.write(to: cProbe, atomically: true, encoding: .utf8)
        let sanitizer = ProcessInfo.processInfo.environment["BSTDEV0031_SANITIZER"] ?? "address,undefined"
        XCTAssertTrue(["address,undefined", "thread"].contains(sanitizer), "Unsupported native sanitizer selection")

        let pkgConfig = try runProcess(
            executable: "/opt/homebrew/bin/pkg-config",
            arguments: ["--cflags", "--libs", "openssl"],
            currentDirectory: root
        )
        XCTAssertEqual(pkgConfig.status, 0, pkgConfig.output)
        let opensslFlags = pkgConfig.output.split(whereSeparator: \.isWhitespace).map(String.init)
        let c11Compilation = try runProcess(
            executable: "/usr/bin/clang",
            arguments: ["-std=c11", "-Wall", "-Wextra", "-Werror", "-fsanitize=\(sanitizer)",
                        "-I", dependency.appendingPathComponent("include").path,
                        "-c", cProbe.path, "-o", cObject.path],
            currentDirectory: root
        )
        XCTAssertEqual(c11Compilation.status, 0, c11Compilation.output)

        let excluded = ["rppairing.cpp", "rppairing_cdtunnel.cpp", "rppairing_tcp.cpp", "rppairing_rsd.cpp"]
        let nativeSources = try FileManager.default.contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "cpp" && !excluded.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let compilation = try runProcess(
            executable: "/usr/bin/env",
            arguments: ["/usr/bin/clang++", "-std=c++17", "-Wno-deprecated-declarations", "-DRPPAIRING_TESTING",
                        "-fsanitize=\(sanitizer)", "-fno-omit-frame-pointer", "-pthread",
                        "-I", dependency.path, "-I", dependency.appendingPathComponent("include").path,
                        "-I", sourceDirectory.path, harness.path, cObject.path] + nativeSources.map(\.path) +
                opensslFlags + ["-o", executable.path],
            currentDirectory: root
        )
        XCTAssertEqual(compilation.status, 0, compilation.output)

        let execution = try runProcess(executable: executable.path, arguments: [], currentDirectory: root)
        XCTAssertEqual(execution.status, 0, execution.output)
        XCTAssertTrue(execution.output.contains("PASS"), execution.output)
        print(execution.output.trimmingCharacters(in: .whitespacesAndNewlines))
        #else
        throw XCTSkip("The native RPK sanitizer harness runs on the macOS host.")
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

    private static let c11Probe = #"""
    #include <rppairing/rppairing.h>
    #include <string.h>

    void rppairing_test_throw_next_abi_exception(int kind);

    int rpk_abi_probe(void) {
        rppairing_client_t client = (rppairing_client_t)1;
        rppairing_test_throw_next_abi_exception(1);
        if (rppairing_client_new("127.0.0.1", 1, NULL, &client) != RPPAIRING_E_UNAVAILABLE || client != NULL) return 1;
        client = (rppairing_client_t)1;
        rppairing_test_throw_next_abi_exception(2);
        if (rppairing_client_new("127.0.0.1", 1, NULL, &client) != RPPAIRING_E_UNKNOWN_ERROR || client != NULL) return 2;

        rppairing_tunnel_t tunnel = (rppairing_tunnel_t)1;
        rppairing_tunnel_info_t info;
        memset(&info, 0x7f, sizeof(info));
        if (rppairing_tunnel_connect(NULL, 1, NULL, 0, &info, &tunnel) != RPPAIRING_E_INVALID_ARG ||
            tunnel != NULL || info.mtu != 0 || info.server_rsd_port != 0) return 3;
        size_t received = 99;
        if (rppairing_tunnel_recv_packet(NULL, NULL, 0, &received, 0) != RPPAIRING_E_INVALID_ARG || received != 0) return 4;
        return 0;
    }
    """#

    private static let nativeHarness = #"""
    #include "src/rppairing.cpp"
    #include "src/rppairing_cdtunnel.cpp"
    #include "src/rppairing_tcp.cpp"
    #include "src/rppairing_rsd.cpp"
    #include "src/rppairing_tls_psk.h"
    #include <arpa/inet.h>
    #include <atomic>
    #include <condition_variable>
    #include <chrono>
    #include <cstring>
    #include <deque>
    #include <future>
    #include <iostream>
    #include <memory>
    #include <mutex>
    #include <vector>
    #include <thread>
    #include <openssl/ssl.h>
    #include <sys/socket.h>
    #include <netinet/in.h>
    #include <unistd.h>

    using namespace rppairing;
    static size_t assertions = 0;
    static const uint8_t test_psk[] = {0x41, 0x29, 0x7c, 0x10, 0x55, 0xa2, 0xfe, 0x03};
    static void check(bool condition, const char* label) {
        ++assertions;
        if (!condition) { std::cerr << "FAIL " << label << "\n"; std::exit(1); }
    }
    template <typename Predicate>
    static bool wait_until(Predicate predicate, std::chrono::milliseconds timeout) {
        const auto deadline = std::chrono::steady_clock::now() + timeout;
        while (std::chrono::steady_clock::now() < deadline) {
            if (predicate()) return true;
            std::this_thread::yield();
        }
        return predicate();
    }
    extern "C" int rpk_abi_probe(void);

    static unsigned int server_psk_callback(SSL*, const char* identity,
                                           unsigned char* output, unsigned int capacity) {
        if (!identity || identity[0] != '\0' || sizeof(test_psk) > capacity) return 0;
        std::memcpy(output, test_psk, sizeof(test_psk));
        return static_cast<unsigned int>(sizeof(test_psk));
    }
    static unsigned int wrong_server_psk_callback(SSL*, const char* identity,
                                                 unsigned char* output, unsigned int capacity) {
        static const uint8_t wrong_key[] = {0x01, 0x02, 0x03, 0x04};
        if (!identity || identity[0] != '\0' || sizeof(wrong_key) > capacity) return 0;
        std::memcpy(output, wrong_key, sizeof(wrong_key));
        return static_cast<unsigned int>(sizeof(wrong_key));
    }

    class PskPeer final {
    public:
        explicit PskPeer(int required_version = TLS1_2_VERSION,
                         bool wrong_key = false, bool unsupported_cipher = false)
            : required_version_(required_version), wrong_key_(wrong_key), unsupported_cipher_(unsupported_cipher) {
            listener_ = ::socket(AF_INET, SOCK_STREAM, 0);
            check(listener_ >= 0, "TLS peer socket created");
            int enabled = 1;
            setsockopt(listener_, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
            sockaddr_in address{};
            address.sin_family = AF_INET;
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            check(::bind(listener_, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0, "TLS peer bound");
            socklen_t length = sizeof(address);
            check(getsockname(listener_, reinterpret_cast<sockaddr*>(&address), &length) == 0, "TLS peer port read");
            port_ = ntohs(address.sin_port);
            check(::listen(listener_, 1) == 0, "TLS peer listening");
            context_ = SSL_CTX_new(TLS_server_method());
            check(context_ != nullptr, "TLS peer context created");
            check(SSL_CTX_set_min_proto_version(context_, required_version_) == 1, "TLS peer minimum version configured");
            check(SSL_CTX_set_max_proto_version(context_, required_version_) == 1, "TLS peer maximum version configured");
            SSL_CTX_set_psk_server_callback(context_, wrong_key_ ? wrong_server_psk_callback : server_psk_callback);
            const char* peer_ciphers = unsupported_cipher_
                ? "ECDHE-RSA-AES128-GCM-SHA256"
                : "PSK-AES256-CBC-SHA384:PSK-AES128-CBC-SHA";
            check(SSL_CTX_set_cipher_list(context_, peer_ciphers) == 1,
                  "TLS peer PSK cipher list configured");
            worker_ = std::thread([this] { serve(); });
        }
        ~PskPeer() {
            if (listener_ >= 0) { ::shutdown(listener_, SHUT_RDWR); ::close(listener_); }
            if (worker_.joinable()) worker_.join();
            listener_ = -1;
            if (context_) SSL_CTX_free(context_);
        }
        uint16_t port() const { return port_; }
        int version() const { return version_.load(); }
        bool allowed_cipher() const { return allowed_cipher_.load(); }
    private:
        void serve() {
            const int fd = ::accept(listener_, nullptr, nullptr);
            if (fd < 0) return;
            SSL* ssl = SSL_new(context_);
            if (!ssl) { ::close(fd); return; }
            if (SSL_set_fd(ssl, fd) == 1 && SSL_accept(ssl) == 1) {
                version_ = SSL_version(ssl);
                const char* name = SSL_get_cipher_name(ssl);
                allowed_cipher_ = name && (std::strcmp(name, "PSK-AES256-CBC-SHA384") == 0 ||
                                           std::strcmp(name, "PSK-AES128-CBC-SHA") == 0);
                SSL_shutdown(ssl);
            }
            SSL_free(ssl);
            ::shutdown(fd, SHUT_RDWR);
            ::close(fd);
        }
        int listener_ = -1;
        SSL_CTX* context_ = nullptr;
        uint16_t port_ = 0;
        int required_version_;
        bool wrong_key_;
        bool unsupported_cipher_;
        std::atomic<int> version_{0};
        std::atomic<bool> allowed_cipher_{false};
        std::thread worker_;
    };

    static std::vector<uint8_t> registry_test_packet(uint16_t destination_port) {
        std::vector<uint8_t> packet(60, 0);
        packet[0] = 0x60;
        packet[5] = 20;
        packet[6] = 6;
        packet[40] = 0;
        packet[41] = 1;
        packet[42] = static_cast<uint8_t>(destination_port >> 8);
        packet[43] = static_cast<uint8_t>(destination_port);
        packet[52] = 0x50;
        return packet;
    }

    class RegistryTunnel final : public CdTunnel {
    public:
        ~RegistryTunnel() { close(); }
        void activate() { mark_transport_established(); mark_connection_usable(); }
        int disconnects() const { return disconnects_.load(); }

        void enqueue_packet(uint16_t destination_port) {
            std::lock_guard<std::mutex> lock(mutex_);
            packets_.push_back(registry_test_packet(destination_port));
            changed_.notify_all();
        }

        void pause_dispatch_lookup_once() {
            std::lock_guard<std::mutex> lock(mutex_);
            pause_lookup_ = true;
            release_lookup_ = false;
            lookup_entered_ = false;
        }

        void pause_dispatch_admission_once() {
            std::lock_guard<std::mutex> lock(mutex_);
            pause_admission_ = true;
            release_admission_ = false;
            admission_entered_ = false;
        }

        void pause_dispatch_callback_once() {
            std::lock_guard<std::mutex> lock(mutex_);
            pause_dispatch_ = true;
            release_dispatch_ = false;
            dispatch_entered_ = false;
        }

        void pause_notification_once() {
            std::lock_guard<std::mutex> lock(mutex_);
            pause_notification_ = true;
            release_notification_ = false;
            notification_entered_ = false;
        }

        void release_dispatch_lookup() {
            std::lock_guard<std::mutex> lock(mutex_);
            release_lookup_ = true;
            changed_.notify_all();
        }

        void release_dispatch_admission() {
            std::lock_guard<std::mutex> lock(mutex_);
            release_admission_ = true;
            changed_.notify_all();
        }

        void release_dispatch() {
            std::lock_guard<std::mutex> lock(mutex_);
            release_dispatch_ = true;
            changed_.notify_all();
        }

        void release_notification() {
            std::lock_guard<std::mutex> lock(mutex_);
            release_notification_ = true;
            changed_.notify_all();
        }

        void arm_reader_self_close() {
            std::lock_guard<std::mutex> lock(mutex_);
            close_from_reader_ = true;
            release_reader_close_ = false;
            reader_close_entered_ = false;
        }

        void release_reader_self_close() {
            std::lock_guard<std::mutex> lock(mutex_);
            release_reader_close_ = true;
            changed_.notify_all();
        }

        bool wait_for_dispatch_lookup(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return lookup_entered_; });
        }

        bool wait_for_dispatch_admission(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return admission_entered_; });
        }

        bool wait_for_dispatch(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return dispatch_entered_; });
        }

        bool wait_for_notification(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return notification_entered_; });
        }

        bool wait_for_reader_self_close(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return reader_close_entered_; });
        }

        bool wait_for_reader_join(std::chrono::milliseconds timeout) {
            std::unique_lock<std::mutex> lock(mutex_);
            return changed_.wait_for(lock, timeout, [this] { return reader_join_waiting_; });
        }

        int dispatch_callbacks() const { std::lock_guard<std::mutex> lock(mutex_); return dispatch_callbacks_; }
        int notification_callbacks() const { std::lock_guard<std::mutex> lock(mutex_); return notification_callbacks_; }
        std::vector<uint16_t> notification_ports() const {
            std::lock_guard<std::mutex> lock(mutex_);
            return notification_ports_;
        }
        size_t notification_registry_access_count() const {
            std::lock_guard<std::mutex> lock(mutex_);
            return notification_registry_access_count_;
        }
        bool reentrant_registration_succeeded() const {
            std::lock_guard<std::mutex> lock(mutex_);
            return reentrant_registration_succeeded_;
        }
        size_t reentrant_registry_count() const {
            std::lock_guard<std::mutex> lock(mutex_);
            return reentrant_registry_count_;
        }
        void set_reentrant_registration(uint16_t port, VirtualTcpStream* stream) {
            std::lock_guard<std::mutex> lock(mutex_);
            reentrant_port_ = port;
            reentrant_stream_ = stream;
        }
        void set_reentrant_unregister(uint16_t port) {
            std::lock_guard<std::mutex> lock(mutex_);
            reentrant_unregister_port_ = port;
        }
        void set_close_from_dispatch(bool close_from_dispatch) {
            std::lock_guard<std::mutex> lock(mutex_);
            close_from_dispatch_ = close_from_dispatch;
        }

    protected:
        int receive_transport(uint8_t* buffer, size_t length, int) override {
            std::unique_lock<std::mutex> lock(mutex_);
            if (close_from_reader_) {
                close_from_reader_ = false;
                reader_close_entered_ = true;
                changed_.notify_all();
                changed_.wait(lock, [this] { return release_reader_close_; });
                lock.unlock();
                close();
                return -1;
            }
            changed_.wait(lock, [this] { return interrupted_ || !packets_.empty(); });
            if (!packets_.empty()) {
                std::vector<uint8_t> packet = std::move(packets_.front());
                packets_.pop_front();
                if (packet.size() > length) return -1;
                std::memcpy(buffer, packet.data(), packet.size());
                return static_cast<int>(packet.size());
            }
            return -1;
        }
        void interrupt_transport() override {
            std::lock_guard<std::mutex> lock(mutex_);
            interrupted_ = true;
            changed_.notify_all();
        }
        void disconnect_transport() override { ++disconnects_; }

    #if defined(RPPAIRING_TESTING)
        void before_stream_dispatch_lookup(uint16_t) override {
            std::unique_lock<std::mutex> lock(mutex_);
            if (!pause_lookup_) return;
            pause_lookup_ = false;
            lookup_entered_ = true;
            changed_.notify_all();
            changed_.wait(lock, [this] { return release_lookup_; });
        }

        void before_stream_dispatch_admission(uint16_t) override {
            std::unique_lock<std::mutex> lock(mutex_);
            if (!pause_admission_) return;
            pause_admission_ = false;
            admission_entered_ = true;
            changed_.notify_all();
            changed_.wait(lock, [this] { return release_admission_; });
        }

        void before_stream_dispatch_callback(uint16_t) override {
            VirtualTcpStream* reentrant_stream = nullptr;
            uint16_t reentrant_port = 0;
            uint16_t reentrant_unregister_port = 0;
            bool close_from_dispatch = false;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                reentrant_stream = reentrant_stream_;
                reentrant_port = reentrant_port_;
                reentrant_unregister_port = reentrant_unregister_port_;
                reentrant_unregister_port_ = 0;
                close_from_dispatch = close_from_dispatch_;
                close_from_dispatch_ = false;
                changed_.notify_all();
            }

            // This test-only callback deliberately re-enters registry APIs.
            // Production then invokes the real, non-virtual stream handler.
            if (reentrant_unregister_port != 0) unregister_stream(reentrant_unregister_port);
            if (reentrant_stream) {
                const size_t count = active_stream_count();
                const bool added = register_stream(reentrant_port, reentrant_stream);
                std::lock_guard<std::mutex> lock(mutex_);
                reentrant_registry_count_ = count;
                reentrant_registration_succeeded_ = added;
                reentrant_stream_ = nullptr;
            }
            if (close_from_dispatch) close();

            std::unique_lock<std::mutex> lock(mutex_);
            if (!pause_dispatch_) {
                ++dispatch_callbacks_;
                changed_.notify_all();
                return;
            }
            pause_dispatch_ = false;
            dispatch_entered_ = true;
            changed_.notify_all();
            changed_.wait(lock, [this] { return release_dispatch_; });
            ++dispatch_callbacks_;
            changed_.notify_all();
        }

        void before_stream_notification_callback(uint16_t port) override {
            const size_t registry_count = active_stream_count();
            std::unique_lock<std::mutex> lock(mutex_);
            ++notification_callbacks_;
            notification_ports_.push_back(port);
            notification_registry_access_count_ = registry_count;
            if (!pause_notification_) {
                changed_.notify_all();
                return;
            }
            pause_notification_ = false;
            notification_entered_ = true;
            changed_.notify_all();
            changed_.wait(lock, [this] { return release_notification_; });
        }

        void reader_join_waiting() override {
            std::lock_guard<std::mutex> lock(mutex_);
            reader_join_waiting_ = true;
            changed_.notify_all();
        }
    #endif

    private:
        mutable std::mutex mutex_;
        std::condition_variable changed_;
        std::deque<std::vector<uint8_t>> packets_;
        bool interrupted_ = false;
        bool close_from_reader_ = false;
        bool reader_close_entered_ = false;
        bool release_reader_close_ = false;
        bool pause_lookup_ = false;
        bool lookup_entered_ = false;
        bool release_lookup_ = false;
        bool pause_admission_ = false;
        bool admission_entered_ = false;
        bool release_admission_ = false;
        bool pause_dispatch_ = false;
        bool dispatch_entered_ = false;
        bool release_dispatch_ = false;
        bool pause_notification_ = false;
        bool notification_entered_ = false;
        bool release_notification_ = false;
        bool reader_join_waiting_ = false;
        int dispatch_callbacks_ = 0;
        int notification_callbacks_ = 0;
        std::vector<uint16_t> notification_ports_;
        size_t notification_registry_access_count_ = 0;
        uint16_t reentrant_port_ = 0;
        VirtualTcpStream* reentrant_stream_ = nullptr;
        size_t reentrant_registry_count_ = 0;
        bool reentrant_registration_succeeded_ = false;
        uint16_t reentrant_unregister_port_ = 0;
        bool close_from_dispatch_ = false;
        std::atomic<int> disconnects_{0};
    };

    int main() {
        check(rpk_abi_probe() == 0, "C11 caller links and observes initialized outputs and exception mappings");

        {
            TlsPskClient client;
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(1);
            check(client.connect_until("127.0.0.1", 1, nullptr, sizeof(test_psk), deadline) ==
                      TlsOperationStatus::InvalidArgument,
                  "TLS rejects null PSK pointer with nonzero length");
            check(client.connect_until("127.0.0.1", 1, test_psk, 0, deadline) ==
                      TlsOperationStatus::InvalidArgument,
                  "TLS rejects empty PSK");
            uint8_t oversized[257] = {};
            check(client.connect_until("127.0.0.1", 1, oversized, sizeof(oversized), deadline) ==
                      TlsOperationStatus::InvalidArgument,
                  "TLS rejects PSK above the callback protocol bound");
        }

        {
            TlsPskClient client;
            char identity[2] = {'x', 'x'};
            unsigned char key[8] = {};
            const unsigned int count = invoke_psk_callback_for_test(
                client, test_psk, sizeof(test_psk), identity, sizeof(identity), key, sizeof(key));
            check(count == sizeof(test_psk) && identity[0] == '\0' &&
                  std::memcmp(key, test_psk, sizeof(key)) == 0,
                  "PSK callback returns the complete key and required empty identity");
            check(invoke_psk_callback_for_test(client, test_psk, sizeof(test_psk), nullptr, 1, key, sizeof(key)) == 0,
                  "PSK callback rejects null identity output");
            check(invoke_psk_callback_for_test(client, test_psk, sizeof(test_psk), identity, 0, key, sizeof(key)) == 0,
                  "PSK callback rejects zero identity capacity");
            check(invoke_psk_callback_for_test(client, test_psk, sizeof(test_psk), identity, sizeof(identity), nullptr, sizeof(key)) == 0,
                  "PSK callback rejects null key output");
            check(invoke_psk_callback_for_test(client, test_psk, sizeof(test_psk), identity, sizeof(identity), key, 7) == 0,
                  "PSK callback rejects undersized key output without truncation");
            check(invoke_psk_callback_for_test(client, nullptr, sizeof(test_psk), identity, sizeof(identity), key, sizeof(key)) == 0,
                  "PSK callback rejects missing key material");
            uint8_t oversized[257] = {};
            check(invoke_psk_callback_for_test(client, oversized, sizeof(oversized), identity, sizeof(identity), key, sizeof(key)) == 0,
                  "PSK callback rejects over-limit key material");
        }

        {
            PskPeer peer;
            TlsPskClient client;
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", peer.port(), test_psk, sizeof(test_psk),
                std::chrono::steady_clock::now() + std::chrono::seconds(2));
            check(result == TlsOperationStatus::Complete && client.is_connected(), "accepted TLS-PSK peer completes handshake");
            check(client.negotiated_version() == TLS1_2_VERSION && peer.version() == TLS1_2_VERSION,
                  "client and peer independently report negotiated TLS 1.2");
            const std::string cipher = client.negotiated_cipher();
            check((cipher == "PSK-AES256-CBC-SHA384" || cipher == "PSK-AES128-CBC-SHA") && peer.allowed_cipher(),
                  "negotiated cipher is an accepted PSK suite on both endpoints");
            client.disconnect();
        }

        const TlsTestFault faults[] = {
            TlsTestFault::ContextAllocation,
            TlsTestFault::MinimumVersionSetter,
            TlsTestFault::MaximumVersionSetter,
            TlsTestFault::CipherListSetter,
            TlsTestFault::SSLAllocation,
            TlsTestFault::SocketBinding,
            TlsTestFault::UnexpectedVersion,
            TlsTestFault::UnexpectedCipher
        };
        for (TlsTestFault fault : faults) {
            PskPeer peer;
            TlsPskClient client;
            set_tls_test_fault(fault);
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", peer.port(), test_psk, sizeof(test_psk),
                std::chrono::steady_clock::now() + std::chrono::seconds(2));
            const TlsOperationStatus expected = fault == TlsTestFault::ContextAllocation ||
                                                fault == TlsTestFault::SSLAllocation
                ? TlsOperationStatus::Unavailable : TlsOperationStatus::TLSFailure;
            check(result == expected && !client.is_connected(), "TLS setup or negotiated-result fault fails closed");
            client.disconnect();
        }

        {
            PskPeer tls13_peer(TLS1_3_VERSION);
            TlsPskClient client;
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", tls13_peer.port(), test_psk, sizeof(test_psk),
                std::chrono::steady_clock::now() + std::chrono::seconds(2));
            check(result == TlsOperationStatus::TLSFailure && !client.is_connected(),
                  "TLS 1.3-only peer is rejected without protocol downgrade");
            client.disconnect();
        }
        {
            PskPeer peer(TLS1_2_VERSION, true, false);
            TlsPskClient client;
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", peer.port(), test_psk, sizeof(test_psk),
                std::chrono::steady_clock::now() + std::chrono::seconds(2));
            check(result == TlsOperationStatus::TLSFailure && !client.is_connected(),
                  "incorrect peer PSK fails authentication without publishing a session");
            client.disconnect();
        }
        {
            PskPeer peer(TLS1_2_VERSION, false, true);
            TlsPskClient client;
            const TlsOperationStatus result = client.connect_until(
                "127.0.0.1", peer.port(), test_psk, sizeof(test_psk),
                std::chrono::steady_clock::now() + std::chrono::seconds(2));
            check(result == TlsOperationStatus::TLSFailure && !client.is_connected(),
                  "peer offering no accepted PSK cipher fails without default-cipher fallback");
            client.disconnect();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream first(tunnel);
            VirtualTcpStream second(tunnel);
            check(!tunnel.register_stream(0, &first), "stream registry rejects reserved zero identifier");
            check(tunnel.register_stream(43210, &first), "stream registry accepts first unique stream");
            check(!tunnel.register_stream(43210, &second) && tunnel.active_stream_count() == 1,
                  "duplicate stream identifier cannot replace a live stream");
            tunnel.unregister_stream(43210);
            check(tunnel.active_stream_count() == 0, "stream unregister removes its registry entry");
            tunnel.register_stream(43211, &first);
            std::thread close_a([&] { tunnel.close(); });
            std::thread close_b([&] { tunnel.close(); });
            close_a.join();
            close_b.join();
            check(tunnel.active_stream_count() == 0 && tunnel.disconnects() == 1,
                  "concurrent close drains registry and disconnects exactly once");
            check(tunnel.notification_callbacks() == 1,
                  "concurrent terminal close claims one disconnect notification per registration");
            check(tunnel.notification_registry_access_count() == 0,
                  "disconnect callback re-enters registry observation and sees retiring streams outside the registry lock");
            check(!tunnel.register_stream(43212, &second), "terminal tunnel rejects new stream registrations");
            tunnel.close();
            check(tunnel.disconnects() == 1 && tunnel.notification_callbacks() == 1,
                  "repeated close does not repeat stream notification or transport cleanup");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            tunnel.arm_reader_self_close();
            check(tunnel.register_stream(44000, &stream), "reader self-close fixture registers stream");
            check(tunnel.wait_for_reader_self_close(std::chrono::seconds(2)),
                  "reader reaches the controlled self-close point");
            std::thread external_close([&] { tunnel.close(); });
            const bool external_close_waits_to_join = tunnel.wait_for_reader_join(std::chrono::seconds(2));
            tunnel.release_reader_self_close();
            external_close.join();
            check(external_close_waits_to_join, "external close reaches the explicit reader-join barrier");
            check(!tunnel.is_open() && tunnel.disconnects() == 1,
                  "concurrent reader self-close and external close avoid deadlock and release once");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            constexpr size_t stream_count = 32;
            std::vector<std::unique_ptr<VirtualTcpStream>> streams;
            streams.reserve(stream_count);
            for (size_t index = 0; index < stream_count; ++index) {
                streams.push_back(std::make_unique<VirtualTcpStream>(tunnel));
            }

            std::atomic<bool> begin{false};
            std::vector<int> accepted(stream_count, 0);
            std::vector<std::thread> workers;
            workers.reserve(stream_count);
            for (size_t index = 0; index < stream_count; ++index) {
                workers.emplace_back([&, index] {
                    while (!begin.load(std::memory_order_acquire)) std::this_thread::yield();
                    accepted[index] = tunnel.register_stream(
                        static_cast<uint16_t>(45000 + index), streams[index].get()) ? 1 : 0;
                });
            }
            begin.store(true, std::memory_order_release);
            for (auto& worker : workers) worker.join();
            size_t accepted_count = 0;
            for (int result : accepted) accepted_count += result == 1 ? 1 : 0;
            check(accepted_count == stream_count && tunnel.active_stream_count() == stream_count,
                  "concurrent unique stream creation retains every registry entry");

            workers.clear();
            begin.store(false, std::memory_order_release);
            for (size_t index = 0; index < stream_count; ++index) {
                workers.emplace_back([&, index] {
                    while (!begin.load(std::memory_order_acquire)) std::this_thread::yield();
                    tunnel.unregister_stream(static_cast<uint16_t>(45000 + index));
                });
            }
            begin.store(true, std::memory_order_release);
            for (auto& worker : workers) worker.join();
            check(tunnel.active_stream_count() == 0,
                  "concurrent stream removal drains the registry without invalidation");
            tunnel.close();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream first(tunnel);
            VirtualTcpStream second(tunnel);
            VirtualTcpStream third(tunnel);
            check(tunnel.register_stream(47003, &first) && tunnel.register_stream(47001, &second) &&
                  tunnel.register_stream(47002, &third),
                  "deterministic notification fixture registers streams in non-sorted order");
            tunnel.close();
            check(tunnel.notification_ports() == std::vector<uint16_t>({47001, 47002, 47003}),
                  "disconnect notifications follow stable ascending stream-identifier order");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            VirtualTcpStream reentrant_stream(tunnel);
            tunnel.set_reentrant_registration(46201, &reentrant_stream);
            check(tunnel.register_stream(46200, &stream), "packet dispatch fixture registers its destination stream");
            tunnel.enqueue_packet(46200);
            check(wait_until([&] { return tunnel.dispatch_callbacks() == 1; }, std::chrono::seconds(2)),
                  "reader dispatches a packet to the registered destination");
            check(wait_until([&] { return tunnel.reentrant_registry_count() != 0; }, std::chrono::seconds(2)),
                  "reentrant registry calls complete before their results are inspected");
            check(tunnel.reentrant_registry_count() == 1,
                  "dispatch callback can query the registry while its stream lease is active");
            check(tunnel.reentrant_registration_succeeded(),
                  "dispatch callback can register another stream without holding the registry lock");
            check(tunnel.active_stream_count() == 2,
                  "reentrant registration retains both unique stream entries");
            tunnel.unregister_stream(46200);
            tunnel.unregister_stream(46201);
            tunnel.close();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            auto stream = std::make_unique<VirtualTcpStream>(tunnel);
            check(tunnel.register_stream(46350, stream.get()), "explicit-removal fixture registers a stream");
            tunnel.pause_dispatch_callback_once();
            tunnel.enqueue_packet(46350);
            check(tunnel.wait_for_dispatch(std::chrono::seconds(2)),
                  "reader reaches packet dispatch before explicit unregister");

            std::atomic<bool> removal_started{false};
            std::atomic<bool> removal_completed{false};
            std::thread remover([&] {
                removal_started.store(true, std::memory_order_release);
                tunnel.unregister_stream(46350);
                stream.reset();
                removal_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return removal_started.load(std::memory_order_acquire); }, std::chrono::seconds(1)),
                  "explicit unregister starts during an active packet callback");
            check(wait_until([&] { return tunnel.active_stream_count() == 0; }, std::chrono::seconds(2)),
                  "explicit unregister removes the public registry entry");
            check(!wait_until([&] { return removal_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "explicit unregister retains the stream until the dispatch lease drains");
            tunnel.release_dispatch();
            remover.join();
            check(removal_completed.load(std::memory_order_acquire) && !stream,
                  "explicitly removed stream is destroyed only after dispatch returns");
            tunnel.close();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            auto stream = std::make_unique<VirtualTcpStream>(tunnel);
            check(tunnel.register_stream(46325, stream.get()),
                  "concurrent-unregister/destruction fixture registers a stream");
            tunnel.pause_dispatch_callback_once();
            tunnel.enqueue_packet(46325);
            check(tunnel.wait_for_dispatch(std::chrono::seconds(2)),
                  "dispatch holds its lease before concurrent unregister and destruction");

            std::atomic<bool> unregister_started{false};
            std::atomic<bool> unregister_completed{false};
            std::thread remover([&] {
                unregister_started.store(true, std::memory_order_release);
                tunnel.unregister_stream(46325);
                unregister_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return unregister_started.load(std::memory_order_acquire); },
                             std::chrono::seconds(1)),
                  "port-based unregister starts while dispatch is active");
            check(wait_until([&] { return tunnel.active_stream_count() == 0; }, std::chrono::seconds(2)),
                  "retiring stream is no longer available for packet admission");

            std::atomic<bool> destruction_started{false};
            std::atomic<bool> destruction_completed{false};
            std::thread destroyer([&] {
                destruction_started.store(true, std::memory_order_release);
                stream->close();
                stream.reset();
                destruction_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return destruction_started.load(std::memory_order_acquire); },
                             std::chrono::seconds(1)),
                  "stream destruction begins while port-based unregister is draining");
            check(!wait_until([&] { return destruction_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "destructor finds the retiring registration and waits for its dispatch lease");
            tunnel.release_dispatch();
            remover.join();
            destroyer.join();
            check(unregister_completed.load(std::memory_order_acquire) &&
                  destruction_completed.load(std::memory_order_acquire) && !stream &&
                  tunnel.dispatch_callbacks() == 1,
                  "port removal and destruction both complete only after the final callback");
            tunnel.close();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            auto stream = std::make_unique<VirtualTcpStream>(tunnel);
            check(tunnel.register_stream(46300, stream.get()), "active-removal fixture registers an owned stream");
            tunnel.pause_dispatch_callback_once();
            tunnel.enqueue_packet(46300);
            check(tunnel.wait_for_dispatch(std::chrono::seconds(2)), "reader holds a dispatch lease at the barrier");

            std::atomic<bool> removal_started{false};
            std::atomic<bool> removal_completed{false};
            std::thread remover([&] {
                removal_started.store(true, std::memory_order_release);
                stream->close();
                stream.reset();
                removal_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return removal_started.load(std::memory_order_acquire); }, std::chrono::seconds(1)),
                  "stream close begins while dispatch is active");
            check(wait_until([&] { return tunnel.active_stream_count() == 0; }, std::chrono::seconds(2)),
                  "stream removal detaches its registry entry before draining the active lease");
            check(!wait_until([&] { return removal_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "stream close and destruction wait while the packet lease is active");
            tunnel.release_dispatch();
            remover.join();
            check(removal_completed.load(std::memory_order_acquire) && !stream && tunnel.dispatch_callbacks() == 1,
                  "stream destruction follows completion of the final real dispatch callback");
            tunnel.close();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            check(tunnel.register_stream(46400, &stream), "shutdown-dispatch fixture registers a stream");
            tunnel.pause_dispatch_callback_once();
            tunnel.enqueue_packet(46400);
            check(tunnel.wait_for_dispatch(std::chrono::seconds(2)), "reader enters active dispatch before shutdown");

            std::atomic<bool> close_completed{false};
            std::thread closer([&] {
                tunnel.close();
                close_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return !tunnel.is_open(); }, std::chrono::seconds(2)),
                  "shutdown invalidates the tunnel while a dispatch lease is held");
            check(!wait_until([&] { return close_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "shutdown waits for reader termination and active dispatch completion");
            tunnel.release_dispatch();
            closer.join();
            check(close_completed.load(std::memory_order_acquire) && tunnel.dispatch_callbacks() == 1 &&
                  tunnel.notification_callbacks() == 1 && tunnel.disconnects() == 1,
                  "shutdown drains the admitted callback before one notification and one TLS cleanup");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            check(tunnel.register_stream(46425, &stream), "final-admission fixture registers a stream");
            tunnel.pause_dispatch_admission_once();
            tunnel.enqueue_packet(46425);
            check(tunnel.wait_for_dispatch_admission(std::chrono::seconds(2)),
                  "dispatch pauses after leasing but before its final generation admission check");

            std::atomic<bool> close_completed{false};
            std::thread closer([&] {
                tunnel.close();
                close_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return !tunnel.is_open(); }, std::chrono::seconds(2)),
                  "invalidation wins the admission race while dispatch is paused");
            tunnel.release_dispatch_admission();
            closer.join();
            check(close_completed.load(std::memory_order_acquire) && tunnel.dispatch_callbacks() == 0 &&
                  tunnel.notification_callbacks() == 1,
                  "dispatch rejected by the final check never invokes a stream callback");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            auto stream = std::make_unique<VirtualTcpStream>(tunnel);
            check(tunnel.register_stream(46450, stream.get()),
                  "shutdown/destruction fixture registers an owned stream");
            tunnel.pause_dispatch_callback_once();
            tunnel.enqueue_packet(46450);
            check(tunnel.wait_for_dispatch(std::chrono::seconds(2)),
                  "dispatch is admitted and paused immediately before the stream handler");

            std::atomic<bool> close_completed{false};
            std::thread closer([&] {
                tunnel.close();
                close_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return !tunnel.is_open(); }, std::chrono::seconds(2)),
                  "terminal invalidation begins after dispatch admission");
            std::atomic<bool> destruction_started{false};
            std::atomic<bool> destruction_completed{false};
            std::thread destroyer([&] {
                destruction_started.store(true, std::memory_order_release);
                stream->close();
                stream.reset();
                destruction_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return destruction_started.load(std::memory_order_acquire); },
                             std::chrono::seconds(1)),
                  "stream destruction starts after tunnel shutdown has invalidated the connection");
            check(!wait_until([&] { return destruction_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "destruction finds the still-discoverable registration and waits for the admitted lease");
            check(!close_completed.load(std::memory_order_acquire),
                  "shutdown cannot release tunnel resources while its admitted reader callback is paused");
            tunnel.release_dispatch();
            destroyer.join();
            closer.join();
            check(destruction_completed.load(std::memory_order_acquire) && close_completed.load(std::memory_order_acquire) &&
                  !stream && tunnel.disconnects() == 1 && tunnel.dispatch_callbacks() == 1,
                  "dispatch, stream destruction and terminal cleanup each complete once after lease release");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            check(tunnel.register_stream(46475, &stream), "self-retirement fixture registers its stream");
            tunnel.set_reentrant_unregister(46475);
            tunnel.set_reentrant_registration(46476, &stream);
            tunnel.enqueue_packet(46475);
            check(wait_until([&] { return tunnel.dispatch_callbacks() == 1; }, std::chrono::seconds(2)),
                  "callback can request its own stream retirement without waiting on its lease");
            check(!tunnel.reentrant_registration_succeeded(),
                  "the same stream cannot be re-registered while its old registration retires");
            check(tunnel.active_stream_count() == 0,
                  "self-retirement becomes unavailable immediately and erases after lease release");
            tunnel.close();
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            check(tunnel.register_stream(46490, &stream), "callback-close fixture registers its stream");
            tunnel.set_close_from_dispatch(true);
            tunnel.enqueue_packet(46490);
            check(wait_until([&] { return !tunnel.is_open(); }, std::chrono::seconds(2)),
                  "callback can initiate invalidation without self-joining");
            std::thread closer([&] { tunnel.close(); });
            closer.join();
            check(tunnel.dispatch_callbacks() == 1 && tunnel.disconnects() == 1,
                  "external close completes callback-requested shutdown exactly once");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            check(tunnel.register_stream(46500, &stream), "notification-removal fixture registers a stream");
            tunnel.pause_notification_once();
            std::atomic<bool> close_completed{false};
            std::thread closer([&] {
                tunnel.close();
                close_completed.store(true, std::memory_order_release);
            });
            check(tunnel.wait_for_notification(std::chrono::seconds(2)),
                  "terminal notification holds its own stream lease outside the registry lock");

            std::atomic<bool> removal_started{false};
            std::atomic<bool> removal_completed{false};
            std::thread remover([&] {
                removal_started.store(true, std::memory_order_release);
                tunnel.unregister_stream(46500);
                removal_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return removal_started.load(std::memory_order_acquire); }, std::chrono::seconds(1)),
                  "stream removal begins during terminal notification");
            check(!wait_until([&] { return removal_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "removal waits for the notification lease without holding the registry lock");
            tunnel.release_notification();
            remover.join();
            closer.join();
            check(removal_completed.load(std::memory_order_acquire) && close_completed.load(std::memory_order_acquire) &&
                  tunnel.notification_callbacks() == 1 && tunnel.disconnects() == 1,
                  "concurrent removal and terminal notification retire the stream exactly once");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            auto stream = std::make_unique<VirtualTcpStream>(tunnel);
            check(tunnel.register_stream(46550, stream.get()),
                  "close-retirement fixture registers an owned stream");
            tunnel.pause_notification_once();
            std::atomic<bool> close_completed{false};
            std::thread closer([&] {
                tunnel.close();
                close_completed.store(true, std::memory_order_release);
            });
            check(tunnel.wait_for_notification(std::chrono::seconds(2)),
                  "close retains a retiring registry entry while its terminal lease is active");
            check(tunnel.active_stream_count() == 0,
                  "terminally retiring entry is hidden from new stream admission");

            std::atomic<bool> destruction_started{false};
            std::atomic<bool> destruction_completed{false};
            std::thread destroyer([&] {
                destruction_started.store(true, std::memory_order_release);
                stream->close();
                stream.reset();
                destruction_completed.store(true, std::memory_order_release);
            });
            check(wait_until([&] { return destruction_started.load(std::memory_order_acquire); },
                             std::chrono::seconds(1)),
                  "stream destructor starts while close is draining a notification lease");
            check(!wait_until([&] { return destruction_completed.load(std::memory_order_acquire); },
                              std::chrono::milliseconds(50)),
                  "destructor finds the close-retiring entry and waits for its active lease");
            tunnel.release_notification();
            destroyer.join();
            closer.join();
            check(!stream && destruction_completed.load(std::memory_order_acquire) &&
                  close_completed.load(std::memory_order_acquire) && tunnel.notification_callbacks() == 1 &&
                  tunnel.disconnects() == 1,
                  "close, terminal notification and stream destruction drain exactly once");
        }

        {
            RegistryTunnel tunnel;
            tunnel.activate();
            VirtualTcpStream stream(tunnel);
            check(tunnel.register_stream(46600, &stream), "stale-reader fixture registers a stream");
            tunnel.pause_dispatch_lookup_once();
            tunnel.enqueue_packet(46600);
            check(tunnel.wait_for_dispatch_lookup(std::chrono::seconds(2)),
                  "reader pauses before generation-checked stream acquisition");
            std::thread closer([&] { tunnel.close(); });
            check(wait_until([&] { return !tunnel.is_open(); }, std::chrono::seconds(2)),
                  "terminal invalidation occurs before stale packet acquisition resumes");
            check(!tunnel.register_stream(46601, &stream),
                  "registration remains rejected after terminal invalidation");
            tunnel.release_dispatch_lookup();
            closer.join();
            check(tunnel.dispatch_callbacks() == 0 && tunnel.notification_callbacks() == 1,
                  "stale reader packet is not dispatched after generation invalidation");
        }

        {
            auto tunnel = std::make_unique<RegistryTunnel>();
            tunnel->activate();
            auto stream = std::make_unique<VirtualTcpStream>(*tunnel);
            tunnel.reset();
            check(!stream->connect("::1", 1, 1),
                  "ordinary stream operations fail closed after the tunnel lifetime gate is retired");
            stream->close();
            stream.reset();
        }

        std::cout << "PASS " << assertions << " BSTDEV0031 native assertions\n";
        return 0;
    }
    """#
}

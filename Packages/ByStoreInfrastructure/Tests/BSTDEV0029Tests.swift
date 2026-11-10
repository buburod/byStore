import Foundation
import XCTest

final class BSTDEV0029Tests: XCTestCase {
    func testPinnedRPKSourceAndLicenseArePresent() throws {
        let root = repositoryRoot
        let source = root.appendingPathComponent("Dependencies/RemotePairingKit/src/rppairing.cpp")
        let license = root.appendingPathComponent("Dependencies/RemotePairingKit/LICENSE")
        let sourceText = try String(contentsOf: source, encoding: .utf8)
        let licenseText = try String(contentsOf: license, encoding: .utf8)

        XCTAssertTrue(sourceText.contains("byStore adaptation: bind pairing to an operation context"))
        XCTAssertTrue(licenseText.contains("GNU AFFERO GENERAL PUBLIC LICENSE"))
        XCTAssertTrue(sourceText.contains("verify_pair_verify_state2"))
        XCTAssertTrue(sourceText.contains("verify_pair_setup_state6"))
        XCTAssertTrue(sourceText.contains("RPPAIRING_E_UNAVAILABLE"))
        XCTAssertFalse(sourceText.contains("dummy_irk"))
        XCTAssertFalse(sourceText.contains("dummy_mac"))
    }

    func testNativePairingProtocolAndRecordHarness() throws {
        #if os(macOS)
        let root = repositoryRoot
        let dependency = root.appendingPathComponent("Dependencies/RemotePairingKit")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTDEV0029-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let harness = scratch.appendingPathComponent("pairing_harness.cpp")
        let executable = scratch.appendingPathComponent("pairing_harness")
        try Self.nativeHarness.write(to: harness, atomically: true, encoding: .utf8)

        let pkgConfig = try runProcess(
            executable: "/usr/bin/env",
            arguments: ["pkg-config", "--cflags", "--libs", "openssl"],
            currentDirectory: root
        )
        XCTAssertEqual(pkgConfig.status, 0, pkgConfig.output)
        let opensslFlags = pkgConfig.output.split(whereSeparator: \.isWhitespace).map(String.init)
        let sourceDirectory = dependency.appendingPathComponent("src")
        let nativeSources = try FileManager.default.contentsOfDirectory(
            at: sourceDirectory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "cpp" && $0.lastPathComponent != "rppairing.cpp" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let compilerArguments = [
            "clang++", "-std=c++17", "-Wno-deprecated-declarations", "-fsanitize=address,undefined",
            "-fno-omit-frame-pointer", "-pthread",
            "-I", dependency.path,
            "-I", dependency.appendingPathComponent("include").path,
            "-I", sourceDirectory.path,
            harness.path
        ] + nativeSources.map(\.path) + opensslFlags + ["-o", executable.path]

        let compilation = try runProcess(
            executable: "/usr/bin/env",
            arguments: compilerArguments,
            currentDirectory: root
        )
        XCTAssertEqual(compilation.status, 0, compilation.output)

        let execution = try runProcess(executable: executable.path, arguments: [], currentDirectory: root)
        XCTAssertEqual(execution.status, 0, execution.output)
        XCTAssertTrue(execution.output.contains("PASS"), execution.output)
        print(execution.output.trimmingCharacters(in: .whitespacesAndNewlines))
        #else
        throw XCTSkip("The native C++ harness runs on the macOS host; Simulator builds only compile this test target.")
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
    #define RPPAIRING_ENABLE_TEST_FIXTURES 1
    #include "src/rppairing.cpp"
    #include <arpa/inet.h>
    #include <poll.h>
    #include <sys/socket.h>
    #include <unistd.h>
    #include <array>
    #include <atomic>
    #include <cstring>
    #include <cstdlib>
    #include <iostream>
    #include <string>
    #include <thread>
    #include <vector>
    #include <openssl/bn.h>
    #include <openssl/crypto.h>

    using namespace rppairing;

    static std::atomic<int> checks{0};
    static void check(bool value, const char *label) {
        ++checks;
        if (!value) {
            std::cerr << "FAIL " << label << "\n";
            std::exit(1);
        }
    }

    static std::vector<uint8_t> bytes(const std::string& value) {
        return std::vector<uint8_t>(value.begin(), value.end());
    }

    static std::vector<uint8_t> encode(const std::vector<TlvEntry>& entries) {
        return Tlv8::serialize(entries);
    }

    static bool extract_outbound_pairing_data(const std::string& json, std::string& data) {
        PairingJsonValue root;
        if (!PairingJsonParser(json).parse(root)) return false;
        const PairingJsonValue *message = pairing_json_member(root, "message");
        const PairingJsonValue *plain = message ? pairing_json_member(*message, "plain") : nullptr;
        const PairingJsonValue *payload = plain ? pairing_json_member(*plain, "_0") : nullptr;
        const PairingJsonValue *event = payload ? pairing_json_member(*payload, "event") : nullptr;
        const PairingJsonValue *eventPayload = event ? pairing_json_member(*event, "_0") : nullptr;
        const PairingJsonValue *pairingData = eventPayload ? pairing_json_member(*eventPayload, "pairingData") : nullptr;
        const PairingJsonValue *pairingPayload = pairingData ? pairing_json_member(*pairingData, "_0") : nullptr;
        const PairingJsonValue *value = pairingPayload ? pairing_json_member(*pairingPayload, "data") : nullptr;
        if (!value || value->kind != PairingJsonValue::Kind::string) return false;
        data = value->string_value;
        return true;
    }

    static std::vector<uint8_t> state2Payload(
        const uint8_t shared[32], const uint8_t hostX[32], const uint8_t peerX[32],
        const uint8_t peerPrivate[32], const std::string& peerIdentifier
    ) {
        std::vector<uint8_t> signedMessage(peerX, peerX + 32);
        signedMessage.insert(signedMessage.end(), peerIdentifier.begin(), peerIdentifier.end());
        signedMessage.insert(signedMessage.end(), hostX, hostX + 32);
        uint8_t signature[64] = {};
        check(Crypto::ed25519_sign(peerPrivate, signedMessage.data(), signedMessage.size(), signature), "peer signing");
        const std::vector<TlvEntry> inner = {
            {RPPAIRING_TLV_IDENTIFIER, bytes(peerIdentifier)},
            {RPPAIRING_TLV_SIGNATURE, std::vector<uint8_t>(signature, signature + 64)}
        };
        const std::vector<uint8_t> plaintext = encode(inner);
        uint8_t key[32] = {};
        const char salt[] = "Pair-Verify-Encrypt-Salt";
        const char info[] = "Pair-Verify-Encrypt-Info";
        check(Crypto::hkdf_sha512(reinterpret_cast<const uint8_t *>(salt), sizeof(salt) - 1,
                                  shared, 32, info, sizeof(info) - 1, key, sizeof(key)), "verify HKDF");
        uint8_t nonce[12] = {0, 0, 0, 0, 'P', 'V', '-', 'M', 's', 'g', '0', '2'};
        std::vector<uint8_t> encrypted;
        check(Crypto::chacha20_poly1305_encrypt(key, nonce, nullptr, 0,
                                                plaintext.data(), plaintext.size(), encrypted), "state2 AEAD");
        return encode({
            {RPPAIRING_TLV_STATE, {0x02}},
            {RPPAIRING_TLV_PUBLIC_KEY, std::vector<uint8_t>(peerX, peerX + 32)},
            {RPPAIRING_TLV_ENCRYPTED_DATA, encrypted}
        });
    }

    static std::vector<uint8_t> state6Payload(
        const uint8_t sessionKey[64], const uint8_t peerPrivate[32], const uint8_t peerPublic[32],
        const std::string& identifier, size_t infoLength, bool corruptSignature = false,
        bool includeInfo = true
    ) {
        uint8_t accessoryX[32] = {};
        const char accessorySalt[] = "Pair-Setup-Accessory-Sign-Salt";
        const char accessoryInfo[] = "Pair-Setup-Accessory-Sign-Info";
        check(Crypto::hkdf_sha512(reinterpret_cast<const uint8_t *>(accessorySalt), sizeof(accessorySalt) - 1,
                                  sessionKey, 64, accessoryInfo, sizeof(accessoryInfo) - 1,
                                  accessoryX, sizeof(accessoryX)), "accessory HKDF");
        std::vector<uint8_t> message(accessoryX, accessoryX + 32);
        message.insert(message.end(), identifier.begin(), identifier.end());
        message.insert(message.end(), peerPublic, peerPublic + 32);
        uint8_t signature[64] = {};
        check(Crypto::ed25519_sign(peerPrivate, message.data(), message.size(), signature), "accessory signing");
        if (corruptSignature) signature[0] ^= 0x80;
        std::vector<uint8_t> info(infoLength, 0x5a);
        std::vector<TlvEntry> inner = {
            {RPPAIRING_TLV_IDENTIFIER, bytes(identifier)},
            {RPPAIRING_TLV_PUBLIC_KEY, std::vector<uint8_t>(peerPublic, peerPublic + 32)},
            {RPPAIRING_TLV_SIGNATURE, std::vector<uint8_t>(signature, signature + 64)}
        };
        if (includeInfo) inner.push_back({RPPAIRING_TLV_INFO, info});
        const std::vector<uint8_t> plaintext = encode(inner);
        uint8_t key[32] = {};
        const char setupSalt[] = "Pair-Setup-Encrypt-Salt";
        const char setupInfo[] = "Pair-Setup-Encrypt-Info";
        check(Crypto::hkdf_sha512(reinterpret_cast<const uint8_t *>(setupSalt), sizeof(setupSalt) - 1,
                                  sessionKey, 64, setupInfo, sizeof(setupInfo) - 1, key, sizeof(key)), "setup HKDF");
        uint8_t nonce[12] = {0, 0, 0, 0, 'P', 'S', '-', 'M', 's', 'g', '0', '6'};
        std::vector<uint8_t> encrypted;
        check(Crypto::chacha20_poly1305_encrypt(key, nonce, nullptr, 0,
                                                plaintext.data(), plaintext.size(), encrypted), "state6 AEAD");
        return encode({
            {RPPAIRING_TLV_STATE, {0x06}},
            {RPPAIRING_TLV_ENCRYPTED_DATA, encrypted}
        });
    }

    static std::string plistFor(const rppairing_identity_t& identity) {
        char *xml = nullptr;
        size_t length = 0;
        check(rppairing_identity_to_plist(&identity, &xml, &length) == RPPAIRING_E_SUCCESS, "identity serialization");
        std::string result(xml, length);
        rppairing_plist_free(xml);
        return result;
    }

    static std::string replaceOnce(std::string source, const std::string& oldValue, const std::string& newValue) {
        const size_t position = source.find(oldValue);
        if (position == std::string::npos) return {};
        source.replace(position, oldValue.size(), newValue);
        return source;
    }

    struct QuietServer {
        int listener = -1;
        uint16_t port = 0;
        std::vector<uint8_t> received;
        std::thread worker;

        QuietServer() {
            listener = ::socket(AF_INET, SOCK_STREAM, 0);
            check(listener >= 0, "server socket");
            sockaddr_in address = {};
            address.sin_family = AF_INET;
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            address.sin_port = 0;
            check(::bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0, "server bind");
            socklen_t length = sizeof(address);
            check(::getsockname(listener, reinterpret_cast<sockaddr *>(&address), &length) == 0, "server address");
            port = ntohs(address.sin_port);
            check(::listen(listener, 1) == 0, "server listen");
            worker = std::thread([this]() {
                int connection = ::accept(listener, nullptr, nullptr);
                if (connection >= 0) {
                    pollfd item = {connection, POLLIN, 0};
                    if (::poll(&item, 1, 250) > 0 && (item.revents & POLLIN)) {
                        uint8_t buffer[1024];
                        const ssize_t count = ::read(connection, buffer, sizeof(buffer));
                        if (count > 0) received.assign(buffer, buffer + count);
                    }
                    ::close(connection);
                }
            });
        }

        ~QuietServer() {
            finish();
            if (listener >= 0) ::close(listener);
        }

        void finish() {
            if (worker.joinable()) worker.join();
        }
    };

    static rppairing_pairing_context_t validContext(rppairing_pairing_intent_t intent) {
        rppairing_pairing_context_t context = {};
        for (size_t i = 0; i < 16; ++i) {
            context.device_id[i] = static_cast<uint8_t>(i + 1);
            context.operation_id[i] = static_cast<uint8_t>(i + 21);
            context.attempt_id[i] = static_cast<uint8_t>(i + 41);
            if (intent == RPPAIRING_INTENT_ENROLL_NEW_PEER) context.consent_id[i] = static_cast<uint8_t>(i + 61);
        }
        timespec now = {};
        check(clock_gettime(CLOCK_MONOTONIC, &now) == 0, "monotonic clock");
        context.deadline_monotonic_ns = static_cast<uint64_t>(now.tv_sec) * 1000000000ULL +
                                        static_cast<uint64_t>(now.tv_nsec) + 10000000000ULL;
        context.device_generation = 4;
        context.pairing_generation = 8;
        context.session_generation = 12;
        context.intent = intent;
        if (intent == RPPAIRING_INTENT_ENROLL_NEW_PEER) {
            context.consent = RPPAIRING_CONSENT_FOREGROUND_APPROVED;
        }
        return context;
    }

    static int pinCallbackCalls = 0;
    static const char *pinCallback(void *) {
        ++pinCallbackCalls;
        return "123456";
    }

    static bool readExact(int socket, uint8_t *buffer, size_t length) {
        size_t offset = 0;
        while (offset < length) {
            const ssize_t count = ::recv(socket, buffer + offset, length - offset, 0);
            if (count <= 0) return false;
            offset += static_cast<size_t>(count);
        }
        return true;
    }

    static bool readMessage(int socket, std::string& message) {
        uint8_t header[11] = {};
        if (!readExact(socket, header, sizeof(header))) return false;
        static const uint8_t magic[9] = {'R','P','P','a','i','r','i','n','g'};
        if (std::memcmp(header, magic, sizeof(magic)) != 0) return false;
        const size_t length = (static_cast<size_t>(header[9]) << 8) | header[10];
        std::vector<uint8_t> body(length);
        if (!readExact(socket, body.data(), body.size())) return false;
        message.assign(body.begin(), body.end());
        return true;
    }

    static bool sendMessage(int socket, const std::string& message) {
        static const uint8_t magic[9] = {'R','P','P','a','i','r','i','n','g'};
        if (message.size() > 65535) return false;
        std::vector<uint8_t> frame(magic, magic + sizeof(magic));
        frame.push_back(static_cast<uint8_t>((message.size() >> 8) & 0xff));
        frame.push_back(static_cast<uint8_t>(message.size() & 0xff));
        frame.insert(frame.end(), message.begin(), message.end());
        size_t offset = 0;
        while (offset < frame.size()) {
            const ssize_t count = ::send(socket, frame.data() + offset, frame.size() - offset, 0);
            if (count <= 0) return false;
            offset += static_cast<size_t>(count);
        }
        return true;
    }

    static std::string validHandshakeAck() {
        return "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"forRequestIdentifier\":0,\"_1\":{\"handshake\":{\"_0\":{}}}}}}},\"originatedBy\":\"device\",\"sequenceNumber\":0}";
    }

    struct MockVerifyPeer {
        int listener = -1;
        uint16_t port = 0;
        std::thread worker;
        std::array<uint8_t, 32> peerPrivate = {};
        std::array<uint8_t, 32> peerPublic = {};
        std::array<uint8_t, 32> expectedHostPublic = {};
        std::string expectedHostIdentifier;
        bool corruptState2Tag = false;
        bool omitState4Data = false;
        uint8_t finalState = 0x04;
        bool includeFinalError = false;
        uint32_t delayBeforeState2Milliseconds = 0;
        bool suppressState2Response = false;
        std::string handshakeAck;
        bool receivedPairVerifyState1 = false;
        bool receivedState3 = false;
        bool verifiedHostProof = false;

        MockVerifyPeer(bool corrupt, bool omit, uint8_t final, bool error,
                       const rppairing_identity_t& hostIdentity, uint32_t delayMilliseconds = 0,
                       bool suppressState2 = false,
                       const std::string& acknowledgement = validHandshakeAck())
            : corruptState2Tag(corrupt), omitState4Data(omit), finalState(final), includeFinalError(error),
              delayBeforeState2Milliseconds(delayMilliseconds), suppressState2Response(suppressState2),
              handshakeAck(acknowledgement) {
            check(Crypto::ed25519_keypair(peerPrivate.data(), peerPublic.data()), "mock peer keypair");
            std::memcpy(expectedHostPublic.data(), hostIdentity.public_key, expectedHostPublic.size());
            expectedHostIdentifier = hostIdentity.identifier;
            listener = ::socket(AF_INET, SOCK_STREAM, 0);
            check(listener >= 0, "verify listener socket");
            sockaddr_in address = {};
            address.sin_family = AF_INET;
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            address.sin_port = 0;
            check(::bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0, "verify listener bind");
            socklen_t length = sizeof(address);
            check(::getsockname(listener, reinterpret_cast<sockaddr *>(&address), &length) == 0, "verify listener address");
            port = ntohs(address.sin_port);
            check(::listen(listener, 1) == 0, "verify listener listen");
            worker = std::thread([this]() { serve(); });
        }

        ~MockVerifyPeer() {
            finish();
            if (listener >= 0) ::close(listener);
        }

        void finish() {
            if (worker.joinable()) worker.join();
        }

        void serve() {
            const int connection = ::accept(listener, nullptr, nullptr);
            if (connection < 0) return;
            std::string message;
            if (!readMessage(connection, message) || !sendMessage(connection, handshakeAck)) {
                ::close(connection);
                return;
            }
            if (!readMessage(connection, message)) {
                ::close(connection);
                return;
            }
            receivedPairVerifyState1 = true;
            std::vector<uint8_t> requestBytes;
            std::vector<TlvEntry> requestEntries;
            std::vector<uint8_t> hostEphemeral;
            std::string outboundData;
            if (!extract_outbound_pairing_data(message, outboundData) ||
                !strict_base64_decode(outboundData, requestBytes) ||
                !Tlv8::deserialize(requestBytes.data(), requestBytes.size(), requestEntries) ||
                !unique_field(requestEntries, RPPAIRING_TLV_PUBLIC_KEY, 32, hostEphemeral)) {
                ::close(connection);
                return;
            }
            if (delayBeforeState2Milliseconds > 0) {
                std::this_thread::sleep_for(std::chrono::milliseconds(delayBeforeState2Milliseconds));
            }
            if (suppressState2Response) {
                ::close(connection);
                return;
            }
            std::array<uint8_t, 32> peerEphemeralPrivate = {}, peerEphemeralPublic = {}, shared = {};
            if (!Crypto::x25519_keypair(peerEphemeralPrivate.data(), peerEphemeralPublic.data()) ||
                !Crypto::x25519_dh(peerEphemeralPrivate.data(), hostEphemeral.data(), shared.data())) {
                ::close(connection);
                return;
            }
            const std::vector<uint8_t> state2 = state2Payload(
                shared.data(), hostEphemeral.data(), peerEphemeralPublic.data(), peerPrivate.data(), "peer-identifier-42"
            );
            std::vector<uint8_t> responseBytes = state2;
            if (corruptState2Tag) {
                std::vector<TlvEntry> entries;
                if (Tlv8::deserialize(state2.data(), state2.size(), entries)) {
                    for (TlvEntry& entry : entries) {
                        if (entry.type == RPPAIRING_TLV_ENCRYPTED_DATA) entry.data.back() ^= 1;
                    }
                    responseBytes = encode(entries);
                }
            }
            const std::string state2Json = "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" +
                Crypto::base64_encode(responseBytes.data(), responseBytes.size()) + "\",\"kind\":\"verifyManualPairing\"}}}}}";
            if (!sendMessage(connection, state2Json)) {
                ::close(connection);
                return;
            }
            if (readMessage(connection, message)) {
                receivedState3 = true;
                std::vector<uint8_t> state3Bytes;
                std::vector<TlvEntry> state3Entries;
                std::vector<uint8_t> encrypted, plaintext;
                const char salt[] = "Pair-Verify-Encrypt-Salt";
                const char info[] = "Pair-Verify-Encrypt-Info";
                uint8_t nonce[12] = {0,0,0,0,'P','V','-','M','s','g','0','3'};
                uint8_t key[32] = {};
            std::string outboundData;
            if (extract_outbound_pairing_data(message, outboundData) &&
                strict_base64_decode(outboundData, state3Bytes) &&
                    Tlv8::deserialize(state3Bytes.data(), state3Bytes.size(), state3Entries) &&
                    only_allowed_fields(state3Entries, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_ENCRYPTED_DATA}) &&
                    unique_state(state3Entries, 0x03) &&
                    unique_chunked_field(state3Entries, RPPAIRING_TLV_ENCRYPTED_DATA, encrypted) &&
                    Crypto::hkdf_sha512(reinterpret_cast<const uint8_t *>(salt), sizeof(salt) - 1,
                                        shared.data(), shared.size(), info, sizeof(info) - 1, key, sizeof(key)) &&
                    Crypto::chacha20_poly1305_decrypt(key, nonce, nullptr, 0, encrypted.data(), encrypted.size(), plaintext)) {
                    std::vector<TlvEntry> proof;
                    std::string hostIdentifier;
                    std::vector<uint8_t> signature;
                    if (Tlv8::deserialize(plaintext.data(), plaintext.size(), proof) &&
                        only_allowed_fields(proof, {RPPAIRING_TLV_IDENTIFIER, RPPAIRING_TLV_SIGNATURE}) &&
                        unique_identifier(proof, RPPAIRING_TLV_IDENTIFIER, hostIdentifier) &&
                        unique_field(proof, RPPAIRING_TLV_SIGNATURE, 64, signature) &&
                        hostIdentifier == expectedHostIdentifier) {
                        std::vector<uint8_t> signedMessage(hostEphemeral.begin(), hostEphemeral.end());
                        signedMessage.insert(signedMessage.end(), hostIdentifier.begin(), hostIdentifier.end());
                        signedMessage.insert(signedMessage.end(), peerEphemeralPublic.begin(), peerEphemeralPublic.end());
                        verifiedHostProof = Crypto::ed25519_verify(
                            expectedHostPublic.data(), signedMessage.data(), signedMessage.size(), signature.data()
                        );
                    }
                }
                if (!omitState4Data) {
                    std::vector<TlvEntry> finalEntries = {{RPPAIRING_TLV_STATE, {finalState}}};
                    if (includeFinalError) finalEntries.push_back({RPPAIRING_TLV_ERROR_RESPONSE, {1}});
                    const std::vector<uint8_t> finalBytes = encode(finalEntries);
                    const std::string finalJson = "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" +
                        Crypto::base64_encode(finalBytes.data(), finalBytes.size()) +
                        "\",\"kind\":\"verifyManualPairing\"}}}}}";
                    sendMessage(connection, finalJson);
                } else {
                    sendMessage(connection, "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{}}}}}");
                }
            }
            ::close(connection);
        }
    };

    struct MockSrpServer {
        BIGNUM *N = nullptr;
        BIGNUM *g = nullptr;
        BIGNUM *b = nullptr;
        BIGNUM *A = nullptr;
        BIGNUM *B = nullptr;
        BIGNUM *k = nullptr;
        BIGNUM *v = nullptr;
        BIGNUM *u = nullptr;
        BIGNUM *S = nullptr;
        BN_CTX *context = nullptr;
        std::array<uint8_t, 16> salt{};
        std::array<uint8_t, 64> key{};
        std::array<uint8_t, 64> clientProof{};
        std::array<uint8_t, 64> serverProof{};

        MockSrpServer() {
            context = BN_CTX_new();
            N = BN_new(); g = BN_new(); b = BN_new(); A = BN_new(); B = BN_new();
            k = BN_new(); v = BN_new(); u = BN_new(); S = BN_new();
            const char *prime =
                "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
                "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
                "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
                "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
                "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D"
                "C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F"
                "83655D23DCA3AD961C62F356208552BB9ED529077096966D"
                "670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B"
                "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9"
                "DE2BCBF6955817183995497CEA956AE515D2261898FA0510"
                "15728E5A8AACAA68FFFFFFFFFFFFFFFF";
            BN_hex2bn(&N, prime);
            BN_set_word(g, 5);
            for (size_t index = 0; index < salt.size(); ++index) salt[index] = static_cast<uint8_t>(index + 1);
        }

        ~MockSrpServer() {
            if (N) BN_free(N); if (g) BN_free(g); if (b) BN_clear_free(b); if (A) BN_free(A);
            if (B) BN_free(B); if (k) BN_free(k); if (v) BN_clear_free(v); if (u) BN_free(u);
            if (S) BN_clear_free(S); if (context) BN_CTX_free(context);
            OPENSSL_cleanse(key.data(), key.size());
        }

        static std::vector<uint8_t> padded(const BIGNUM *number) {
            std::vector<uint8_t> result(384, 0);
            if (BN_bn2binpad(number, result.data(), static_cast<int>(result.size())) != static_cast<int>(result.size())) return {};
            return result;
        }

        bool prepare(const std::string& pin) {
            if (!context || !BN_rand(b, 256, BN_RAND_TOP_ANY, BN_RAND_BOTTOM_ANY)) return false;
            const std::vector<uint8_t> nBytes = padded(N), gBytes = padded(g);
            std::array<uint8_t, 64> hashInner = {}, xHash = {}, kHash = {};
            std::vector<uint8_t> input(nBytes);
            input.insert(input.end(), gBytes.begin(), gBytes.end());
            Crypto::sha512(input.data(), input.size(), kHash.data());
            if (!BN_bin2bn(kHash.data(), kHash.size(), k)) return false;

            const std::string userAndPin = "Pair-Setup:" + pin;
            Crypto::sha512(reinterpret_cast<const uint8_t *>(userAndPin.data()), userAndPin.size(), hashInner.data());
            std::vector<uint8_t> saltAndInner(salt.begin(), salt.end());
            saltAndInner.insert(saltAndInner.end(), hashInner.begin(), hashInner.end());
            Crypto::sha512(saltAndInner.data(), saltAndInner.size(), xHash.data());
            BIGNUM *x = BN_bin2bn(xHash.data(), xHash.size(), nullptr);
            BIGNUM *gb = BN_new(); BIGNUM *kv = BN_new();
            const bool serverReady = x && gb && kv && BN_mod_exp(v, g, x, N, context) &&
                BN_mod_exp(gb, g, b, N, context) && BN_mod_mul(kv, k, v, N, context) &&
                BN_mod_add(B, kv, gb, N, context);
            if (x) BN_clear_free(x); if (gb) BN_free(gb); if (kv) BN_free(kv);
            OPENSSL_cleanse(hashInner.data(), hashInner.size());
            OPENSSL_cleanse(xHash.data(), xHash.size());
            OPENSSL_cleanse(kHash.data(), kHash.size());
            return serverReady;
        }

        bool complete(const std::vector<uint8_t>& clientPublic) {
            if (!context || clientPublic.size() != 384 || !BN_bin2bn(clientPublic.data(), 384, A)) return false;
            const std::vector<uint8_t> nBytes = padded(N), gBytes = padded(g);
            const std::vector<uint8_t> aBytes = padded(A), bBytes = padded(B);
            std::array<uint8_t, 64> hashN = {}, hashG = {}, uHash = {}, kHash = {};
            Crypto::sha512(nBytes.data(), nBytes.size(), hashN.data());
            Crypto::sha512(gBytes.data(), gBytes.size(), hashG.data());
            std::vector<uint8_t> input(nBytes);
            input.insert(input.end(), gBytes.begin(), gBytes.end());
            Crypto::sha512(input.data(), input.size(), kHash.data());
            if (!BN_bin2bn(kHash.data(), kHash.size(), k)) return false;
            input = aBytes;
            input.insert(input.end(), bBytes.begin(), bBytes.end());
            Crypto::sha512(input.data(), input.size(), uHash.data());
            if (!BN_bin2bn(uHash.data(), uHash.size(), u) || BN_is_zero(u)) return false;

            BIGNUM *vu = BN_new(); BIGNUM *av = BN_new();
            if (!vu || !av || !BN_mod_exp(vu, v, u, N, context) ||
                !BN_mod_mul(av, A, vu, N, context) || !BN_mod_exp(S, av, b, N, context)) {
                if (vu) BN_free(vu); if (av) BN_free(av);
                return false;
            }
            BN_free(vu); BN_free(av);
            const std::vector<uint8_t> sBytes = padded(S);
            Crypto::sha512(sBytes.data(), sBytes.size(), key.data());

            std::array<uint8_t, 64> hXor = {}, hashUser = {};
            for (size_t index = 0; index < hXor.size(); ++index) hXor[index] = hashN[index] ^ hashG[index];
            const std::string user = "Pair-Setup";
            Crypto::sha512(reinterpret_cast<const uint8_t *>(user.data()), user.size(), hashUser.data());
            input.assign(hXor.begin(), hXor.end());
            input.insert(input.end(), hashUser.begin(), hashUser.end());
            input.insert(input.end(), salt.begin(), salt.end());
            input.insert(input.end(), aBytes.begin(), aBytes.end());
            input.insert(input.end(), bBytes.begin(), bBytes.end());
            input.insert(input.end(), key.begin(), key.end());
            Crypto::sha512(input.data(), input.size(), clientProof.data());
            input = aBytes;
            input.insert(input.end(), clientProof.begin(), clientProof.end());
            input.insert(input.end(), key.begin(), key.end());
            Crypto::sha512(input.data(), input.size(), serverProof.data());
            OPENSSL_cleanse(hashN.data(), hashN.size()); OPENSSL_cleanse(hashG.data(), hashG.size());
            OPENSSL_cleanse(uHash.data(), uHash.size()); OPENSSL_cleanse(kHash.data(), kHash.size());
            return true;
        }

        std::vector<uint8_t> serverPublic() const { return padded(B); }
    };

    struct MockSetupPeer {
        int listener = -1;
        uint16_t port = 0;
        std::thread worker;
        std::atomic<bool> receivedState3{false};
        std::atomic<bool> receivedState5{false};
        std::atomic<bool> verifiedClientProof{false};
        std::atomic<bool> verifiedHostMetadata{false};
        std::atomic<int> stage{0};
        std::array<uint8_t, 32> peerPrivate{};
        std::array<uint8_t, 32> peerPublic{};

        MockSetupPeer() {
            listener = ::socket(AF_INET, SOCK_STREAM, 0);
            sockaddr_in address = {};
            address.sin_family = AF_INET;
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            address.sin_port = 0;
            check(listener >= 0 && ::bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0,
                  "setup peer socket bind");
            socklen_t length = sizeof(address);
            check(::getsockname(listener, reinterpret_cast<sockaddr *>(&address), &length) == 0, "setup peer socket name");
            port = ntohs(address.sin_port);
            check(::listen(listener, 1) == 0, "setup peer listen");
            check(Crypto::ed25519_keypair(peerPrivate.data(), peerPublic.data()), "setup peer identity generated");
            worker = std::thread([this] { serve(); });
        }

        ~MockSetupPeer() { finish(); if (listener >= 0) ::close(listener); }
        void finish() { if (worker.joinable()) worker.join(); }

        void serve() {
            const int connection = ::accept(listener, nullptr, nullptr);
            if (connection < 0) return;
            std::string message;
            std::string encoded;
            std::vector<uint8_t> bytesIn;
            std::vector<TlvEntry> entries;
            MockSrpServer srp;
            bool okay = readMessage(connection, message) && extract_outbound_pairing_data(message, encoded) &&
                strict_base64_decode(encoded, bytesIn) && Tlv8::deserialize(bytesIn.data(), bytesIn.size(), entries) &&
                only_allowed_fields(entries, {RPPAIRING_TLV_METHOD, RPPAIRING_TLV_STATE}) &&
                unique_state(entries, 0x01) && srp.prepare("123456");
            if (okay) stage = 1;
            // The State 1 request has no client public value; wait for the host's
            // response only after receiving the protocol's State 2 challenge.
            if (okay) {
                const std::vector<uint8_t> serverState2 = encode({
                    {RPPAIRING_TLV_STATE, {0x02}},
                    {RPPAIRING_TLV_SALT, std::vector<uint8_t>(srp.salt.begin(), srp.salt.end())},
                    {RPPAIRING_TLV_PUBLIC_KEY, srp.serverPublic()}
                });
                const std::string reply = "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" +
                    Crypto::base64_encode(serverState2.data(), serverState2.size()) +
                    "\",\"kind\":\"setupManualPairing\",\"startNewSession\":false}}}}}";
                okay = sendMessage(connection, reply);
                if (okay) stage = 2;
            }
            if (okay) {
                okay = readMessage(connection, message) && extract_outbound_pairing_data(message, encoded) &&
                    strict_base64_decode(encoded, bytesIn) && Tlv8::deserialize(bytesIn.data(), bytesIn.size(), entries) &&
                    only_allowed_fields(entries, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_PUBLIC_KEY, RPPAIRING_TLV_PROOF}) &&
                    unique_state(entries, 0x03);
                std::vector<uint8_t> clientPublic, clientProof;
                if (okay) okay = unique_chunked_field(entries, RPPAIRING_TLV_PUBLIC_KEY, clientPublic) &&
                                 clientPublic.size() == 384 &&
                                 unique_field(entries, RPPAIRING_TLV_PROOF, 64, clientProof) &&
                                 srp.complete(clientPublic) &&
                                 std::equal(clientProof.begin(), clientProof.end(), srp.clientProof.begin());
                if (okay) { receivedState3 = true; verifiedClientProof = true; }
                if (okay) stage = 3;
            }
            if (okay) {
                const std::vector<uint8_t> serverState4 = encode({
                    {RPPAIRING_TLV_STATE, {0x04}},
                    {RPPAIRING_TLV_PROOF, std::vector<uint8_t>(srp.serverProof.begin(), srp.serverProof.end())}
                });
                const std::string reply = "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" +
                    Crypto::base64_encode(serverState4.data(), serverState4.size()) +
                    "\",\"kind\":\"setupManualPairing\",\"startNewSession\":false}}}}}";
                okay = sendMessage(connection, reply);
                if (okay) stage = 4;
            }
            if (okay) {
                okay = readMessage(connection, message) && extract_outbound_pairing_data(message, encoded) &&
                    strict_base64_decode(encoded, bytesIn) && Tlv8::deserialize(bytesIn.data(), bytesIn.size(), entries) &&
                    only_allowed_fields(entries, {RPPAIRING_TLV_STATE, RPPAIRING_TLV_ENCRYPTED_DATA}) && unique_state(entries, 0x05);
                std::vector<uint8_t> encrypted, plaintext;
                if (okay) okay = unique_chunked_field(entries, RPPAIRING_TLV_ENCRYPTED_DATA, encrypted);
                uint8_t setupKey[32] = {};
                const char setupSalt[] = "Pair-Setup-Encrypt-Salt";
                const char setupInfo[] = "Pair-Setup-Encrypt-Info";
                if (okay) okay = Crypto::hkdf_sha512(reinterpret_cast<const uint8_t *>(setupSalt), sizeof(setupSalt) - 1,
                    srp.key.data(), srp.key.size(), setupInfo, sizeof(setupInfo) - 1, setupKey, sizeof(setupKey));
                uint8_t nonce[12] = {0, 0, 0, 0, 'P', 'S', '-', 'M', 's', 'g', '0', '5'};
                if (okay) okay = Crypto::chacha20_poly1305_decrypt(setupKey, nonce, nullptr, 0,
                    encrypted.data(), encrypted.size(), plaintext);
                OPENSSL_cleanse(setupKey, sizeof(setupKey));
                std::vector<TlvEntry> inner;
                std::vector<uint8_t> hostPublic, signature, hostInfo;
                std::string hostIdentifier;
                if (okay) okay = Tlv8::deserialize(plaintext.data(), plaintext.size(), inner) &&
                    only_allowed_fields(inner, {RPPAIRING_TLV_IDENTIFIER, RPPAIRING_TLV_PUBLIC_KEY,
                                                RPPAIRING_TLV_SIGNATURE, RPPAIRING_TLV_INFO}) &&
                    unique_identifier(inner, RPPAIRING_TLV_IDENTIFIER, hostIdentifier) &&
                    unique_field(inner, RPPAIRING_TLV_PUBLIC_KEY, 32, hostPublic) &&
                    unique_field(inner, RPPAIRING_TLV_SIGNATURE, 64, signature) &&
                    unique_chunked_field(inner, RPPAIRING_TLV_INFO, hostInfo);
                uint8_t controllerX[32] = {};
                const char controllerSalt[] = "Pair-Setup-Controller-Sign-Salt";
                const char controllerInfo[] = "Pair-Setup-Controller-Sign-Info";
                if (okay) okay = Crypto::hkdf_sha512(reinterpret_cast<const uint8_t *>(controllerSalt), sizeof(controllerSalt) - 1,
                    srp.key.data(), srp.key.size(), controllerInfo, sizeof(controllerInfo) - 1, controllerX, sizeof(controllerX));
                std::vector<uint8_t> signedMessage(controllerX, controllerX + sizeof(controllerX));
                signedMessage.insert(signedMessage.end(), hostIdentifier.begin(), hostIdentifier.end());
                signedMessage.insert(signedMessage.end(), hostPublic.begin(), hostPublic.end());
                if (okay) okay = Crypto::ed25519_verify(hostPublic.data(), signedMessage.data(), signedMessage.size(), signature.data());
                OPENSSL_cleanse(controllerX, sizeof(controllerX));
                OpackValue info;
                if (okay) okay = Opack::decode(hostInfo.data(), hostInfo.size(), info) && info.type == OpackType::Dict;
                const auto alt = info.dict_val.find("altIRK");
                const auto bt = info.dict_val.find("btAddr");
                const auto mac = info.dict_val.find("mac");
                const auto serial = info.dict_val.find("remotepairing_serial_number");
                const auto account = info.dict_val.find("accountID");
                const auto model = info.dict_val.find("model");
                const auto name = info.dict_val.find("name");
                if (okay) okay = alt != info.dict_val.end() && alt->second.type == OpackType::Data && alt->second.data_val.size() == 16 &&
                    bt != info.dict_val.end() && bt->second.type == OpackType::String && bt->second.string_val == "02:34:56:78:9A:BC" &&
                    mac != info.dict_val.end() && mac->second.type == OpackType::Data && mac->second.data_val ==
                        std::vector<uint8_t>({0x02, 0x34, 0x56, 0x78, 0x9a, 0xbc}) &&
                    serial != info.dict_val.end() && serial->second.type == OpackType::String && serial->second.string_val == "BSTEST000001" &&
                    account != info.dict_val.end() && account->second.type == OpackType::String && account->second.string_val == hostIdentifier &&
                    model != info.dict_val.end() && model->second.type == OpackType::String && model->second.string_val == "SyntheticHost1,1" &&
                    name != info.dict_val.end() && name->second.type == OpackType::String && name->second.string_val == "Synthetic Pairing Host";
                OPENSSL_cleanse(plaintext.data(), plaintext.size());
                if (okay) { receivedState5 = true; verifiedHostMetadata = true; }
                if (okay) stage = 5;
            }
            if (okay) {
                const std::vector<uint8_t> state6 = state6Payload(srp.key.data(), peerPrivate.data(), peerPublic.data(),
                                                                  "setup-peer-77", 400);
                const std::string reply = "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"" +
                    Crypto::base64_encode(state6.data(), state6.size()) +
                    "\",\"kind\":\"setupManualPairing\",\"startNewSession\":false}}}}}";
                okay = sendMessage(connection, reply);
                if (okay) stage = 6;
            }
            if (!okay) std::cerr << "Synthetic setup peer stopped at stage " << stage.load() << "\n";
            ::close(connection);
        }
    };

    static void runPairVerifyCase(
        const rppairing_identity_t& hostIdentity,
        bool corruptState2Tag,
        bool wrongPinnedKey,
        bool omitState4Data,
        uint8_t finalState,
        bool finalError,
        rppairing_error_t expectedError,
        bool expectedState3,
        uint64_t deadlineWindowMilliseconds = 10000,
        uint32_t peerDelayMilliseconds = 0,
        bool suppressState2Response = false,
        bool wrongPeerIdentifier = false,
        const std::string& handshakeAck = validHandshakeAck(),
        bool expectedPairVerifyState1 = true
    ) {
        MockVerifyPeer peer(corruptState2Tag, omitState4Data, finalState, finalError,
                            hostIdentity, peerDelayMilliseconds, suppressState2Response, handshakeAck);
        const rppairing_identity_t originalHostIdentity = hostIdentity;
        rppairing_client_t client = nullptr;
        check(rppairing_client_new("127.0.0.1", peer.port, "test-host", &client) == RPPAIRING_E_SUCCESS,
              "pair verify client connected");
        rppairing_pairing_context_t context = validContext(RPPAIRING_INTENT_VERIFY_TRUSTED_PEER);
        timespec start = {};
        check(clock_gettime(CLOCK_MONOTONIC, &start) == 0, "pair context deadline clock");
        context.deadline_monotonic_ns = static_cast<uint64_t>(start.tv_sec) * 1000000000ULL +
            static_cast<uint64_t>(start.tv_nsec) + deadlineWindowMilliseconds * 1000000ULL;
        std::memcpy(context.expected_peer_identifier, "peer-identifier-42", sizeof("peer-identifier-42"));
        std::memcpy(context.expected_peer_public_key, peer.peerPublic.data(), peer.peerPublic.size());
        if (wrongPinnedKey) context.expected_peer_public_key[0] ^= 0x80;
        if (wrongPeerIdentifier) {
            std::memset(context.expected_peer_identifier, 0, sizeof(context.expected_peer_identifier));
            std::memcpy(context.expected_peer_identifier, "different-peer", sizeof("different-peer"));
        }
        check(rppairing_client_set_pairing_context(client, &context) == RPPAIRING_E_SUCCESS,
              "pair verify context frozen");
        rppairing_pairing_context_t changedContext = context;
        ++changedContext.device_generation;
        check(rppairing_client_set_pairing_context(client, &changedContext) == RPPAIRING_E_INVALID_ARG,
              "frozen context cannot be replaced with another device generation");
        const rppairing_error_t actual = rppairing_pair_verify(client, &hostIdentity);
        check(actual == expectedError, "pair verify status matches expected fail-closed result");
        rppairing_pairing_result_t result = {};
        if (expectedError == RPPAIRING_E_SUCCESS) {
            check(rppairing_client_get_pairing_result(client, &result) == RPPAIRING_E_SUCCESS,
                  "authenticated peer result published");
            check(result.peer_key_authenticated, "result explicitly authenticates only the peer key");
            check(!result.device_binding_qualified, "physical device binding remains explicitly unqualified");
            check(result.context.device_generation == context.device_generation &&
                  result.context.pairing_generation == context.pairing_generation &&
                  result.context.session_generation == context.session_generation,
                  "result preserves frozen generations");
            check(std::memcmp(&result.context, &context, sizeof(context)) == 0,
                  "result cannot be published under another frozen operation context");
            check(std::string(result.peer_identifier) == "peer-identifier-42", "authenticated peer identifier returned");
            check(std::equal(result.peer_public_key, result.peer_public_key + 32, peer.peerPublic.begin()),
                  "authenticated peer key returned");
            uint8_t expectedFingerprint[32] = {};
            SHA256(peer.peerPublic.data(), peer.peerPublic.size(), expectedFingerprint);
            check(std::equal(result.peer_key_fingerprint_sha256,
                             result.peer_key_fingerprint_sha256 + 32, expectedFingerprint),
                  "peer key fingerprint matches verified key");
            uint8_t sharedKey[64] = {};
            size_t sharedKeyLength = sizeof(sharedKey);
            check(rppairing_get_encryption_key(client, sharedKey, &sharedKeyLength) == RPPAIRING_E_SUCCESS &&
                  sharedKeyLength == 32, "session key exposed only after verification completion");
            check(rppairing_pair_verify(client, &hostIdentity) == RPPAIRING_E_INVALID_ARG,
                  "duplicate pair attempt cannot complete twice");
            check(rppairing_client_get_pairing_result(client, &result) == RPPAIRING_E_SUCCESS && result.peer_key_authenticated,
                  "duplicate attempt preserves the last authenticated result");
        } else {
            check(rppairing_client_get_pairing_result(client, &result) == RPPAIRING_E_NOT_FOUND,
                  "failed pair verification publishes no peer result");
            uint8_t sharedKey[64] = {};
            size_t sharedKeyLength = sizeof(sharedKey);
            check(rppairing_get_encryption_key(client, sharedKey, &sharedKeyLength) == RPPAIRING_E_NOT_FOUND,
                  "failed pair verification exposes no session key");
        }
        rppairing_client_free(client);
        peer.finish();
        check(peer.receivedPairVerifyState1 == expectedPairVerifyState1,
              "Pair-Verify State 1 advances only after a valid handshake acknowledgement");
        check(peer.receivedState3 == expectedState3, "State 3 sent only after peer proof passes");
        check(std::memcmp(&hostIdentity, &originalHostIdentity, sizeof(hostIdentity)) == 0,
              "pair verification never mutates the caller's last-good pairing identity");
        if (expectedState3) check(peer.verifiedHostProof, "server verifies byStore host proof transcript");
    }

    int main() {
        const std::string validPairingJson =
            "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"AQ==\",\"kind\":\"verifyManualPairing\"}}}}}";
        std::string parsedData;
        check(parse_pairing_event(validPairingJson, "verifyManualPairing", parsedData) == PairingEventStatus::data &&
              parsedData == "AQ==", "expected pairing event path and kind accepted");
        check(parse_pairing_event(validPairingJson, "setupManualPairing", parsedData) == PairingEventStatus::invalidStructure,
              "wrong pairing message kind rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"AQ==\",\"data\":\"Ag==\",\"kind\":\"verifyManualPairing\"}}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::malformedJson,
              "duplicate pairing data key rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"d\\u0061ta\":\"AQ==\",\"data\":\"Ag==\",\"kind\":\"verifyManualPairing\"}}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::malformedJson,
              "escaped duplicate pairing key rejected after decoding");
        check(parse_pairing_event(
                  "{\"device\":{\"data\":\"AQ==\"},\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"kind\":\"verifyManualPairing\",\"payload\":\"AQ==\"}}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::invalidStructure,
              "unrelated nested data cannot satisfy the expected path");
        check(parse_pairing_event("[]", "verifyManualPairing", parsedData) == PairingEventStatus::invalidStructure,
              "array root rejected");
        check(parse_pairing_event("{\"event\":[]}", "verifyManualPairing", parsedData) == PairingEventStatus::invalidStructure,
              "array event rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"AQ==\\x\",\"kind\":\"verifyManualPairing\"}}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::malformedJson,
              "invalid JSON escape rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":\"AQ==\",\"kind\":\"verifyManualPairing\"}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::malformedJson,
              "truncated JSON rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"pairingData\":{\"_0\":{\"data\":[\"AQ==\"],\"kind\":\"verifyManualPairing\"}}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::invalidStructure,
              "unexpected data array rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"awaitingUserConsent\":{},\"pairingData\":{\"_0\":{\"data\":\"AQ==\",\"kind\":\"verifyManualPairing\"}}}}}",
                  "verifyManualPairing", parsedData) == PairingEventStatus::invalidStructure,
              "ambiguous consent and pairing data event rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"awaitingUserConsent\":{}}}}", "setupManualPairing", parsedData) ==
                      PairingEventStatus::awaitingConsent,
              "structured consent event recognized");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"awaitingUserConsent\":\"yes\"}}}", "setupManualPairing", parsedData) ==
                      PairingEventStatus::invalidStructure,
              "unexpected consent event type rejected");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"pairingRejectedWithError\":{}}}}", "setupManualPairing", parsedData) ==
                      PairingEventStatus::rejected,
              "structured pairing rejection recognized");
        check(parse_pairing_event(
                  "{\"event\":{\"_0\":{\"message\":\"pairingRejected\"}}}", "setupManualPairing", parsedData) ==
                      PairingEventStatus::invalidStructure,
              "rejection text in unrelated field is not protocol status");
        const std::string validHandshake = validHandshakeAck();
        check(parse_pairing_handshake_ack(validHandshake),
              "protocol handshake response path accepted with opaque leaf value");
        check(parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{\"_0\":{}}}}}}}}"),
              "empty handshake leaf object is permitted by the pinned client contract");
        check(parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{\"_0\":\"opaque\"}}}}}}}"),
              "pinned client imposes no additional type on the present handshake leaf");
        check(!parse_pairing_handshake_ack("{}"), "missing handshake message rejected");
        check(!parse_pairing_handshake_ack("{\"message\":{}}"), "missing plain container rejected");
        check(!parse_pairing_handshake_ack("{\"message\":{\"plain\":{}}}"), "missing plain payload rejected");
        check(!parse_pairing_handshake_ack("{\"message\":{\"plain\":{\"_0\":{}}}}"),
              "empty outer acknowledgement payload rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{}}}}}"),
              "missing response variant rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{}}}}}}"),
              "missing response handshake rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{}}}}}}}"),
              "missing handshake acknowledgement leaf rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":[],\"plain\":{\"_0\":{}}}"), "array message rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":[]}}"), "array plain container rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":[]}}}"), "array outer payload rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":[]}}}}"),
              "array response container rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":[]}}}}}"),
              "array response variant rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":[]}}}}}}"),
              "array handshake container rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{\"_0\":{}}}}}}},\"event\":{}}"),
              "event envelope cannot be confused with a plain handshake acknowledgement");
        check(!parse_pairing_handshake_ack("{\"unrelated\":{\"message\":{\"plain\":{\"_0\":{}}}}}"),
              "nested handshake field cannot satisfy expected envelope");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{\"_0\":{}}},\"_1\":{}}}}}}"),
              "duplicate required handshake key rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{\"_0\":{}}}}}}"),
              "truncated handshake acknowledgement rejected");
        check(!parse_pairing_handshake_ack(
                  "{\"message\":{\"plain\":{\"_0\":{\"response\":{\"_1\":{\"handshake\":{\"_0\":{}}}}}}}x"),
              "malformed trailing handshake data rejected");
        PairingJsonValue oversized_value;
        check(!PairingJsonParser(std::string(65536, ' ')).parse(oversized_value),
              "oversized JSON rejected before parse");
        PairingJsonValue duplicate_identity;
        check(!PairingJsonParser("{\"accountID\":\"a\",\"accountID\":\"b\"}").parse(duplicate_identity),
              "duplicate identity key rejected");

        std::array<uint8_t, 32> hostPrivate = {}, hostPublic = {};
        std::array<uint8_t, 32> peerEphemeralPrivate = {}, peerEphemeralPublic = {};
        std::array<uint8_t, 32> shared = {};
        std::array<uint8_t, 32> peerPrivate = {}, peerPublic = {};
        check(Crypto::x25519_keypair(hostPrivate.data(), hostPublic.data()), "host ephemeral keypair");
        check(Crypto::x25519_keypair(peerEphemeralPrivate.data(), peerEphemeralPublic.data()), "peer ephemeral keypair");
        check(Crypto::x25519_dh(hostPrivate.data(), peerEphemeralPublic.data(), shared.data()), "shared secret");
        check(Crypto::ed25519_keypair(peerPrivate.data(), peerPublic.data()), "peer Ed25519 keypair");

        const std::string peerIdentifier = "peer-identifier-42";
        const std::vector<uint8_t> validState2 = state2Payload(
            shared.data(), hostPublic.data(), peerEphemeralPublic.data(), peerPrivate.data(), peerIdentifier
        );
        check(verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), validState2.data(), validState2.size()), "valid State 2 proof");
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              "different-peer", peerPublic.data(), validState2.data(), validState2.size()), "wrong peer identifier rejected");
        std::array<uint8_t, 32> wrongPrivate = {}, wrongPublic = {};
        check(Crypto::ed25519_keypair(wrongPrivate.data(), wrongPublic.data()), "wrong peer keypair");
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, wrongPublic.data(), validState2.data(), validState2.size()), "wrong pinned peer key rejected");
        std::array<uint8_t, 32> changedHost = hostPublic;
        changedHost[0] ^= 1;
        check(!verify_pair_verify_state2(shared.data(), changedHost.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), validState2.data(), validState2.size()), "wrong transcript rejected");

        std::vector<TlvEntry> parsedState2;
        check(Tlv8::deserialize(validState2.data(), validState2.size(), parsedState2), "parse positive State 2");
        for (TlvEntry& entry : parsedState2) {
            if (entry.type == RPPAIRING_TLV_ENCRYPTED_DATA) entry.data.back() ^= 1;
        }
        const std::vector<uint8_t> badTagState2 = encode(parsedState2);
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), badTagState2.data(), badTagState2.size()), "bad State 2 AEAD tag rejected");
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), nullptr, 0), "empty State 2 rejected");
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), validState2.data(), validState2.size() - 1), "truncated State 2 rejected");
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), encode({{RPPAIRING_TLV_STATE, {0x03}}}).data(), 3), "wrong State 2 rejected");
        const std::vector<uint8_t> duplicateState2 = encode({
            {RPPAIRING_TLV_STATE, {0x02}}, {RPPAIRING_TLV_STATE, {0x02}},
            {RPPAIRING_TLV_PUBLIC_KEY, std::vector<uint8_t>(peerEphemeralPublic.begin(), peerEphemeralPublic.end())},
            {RPPAIRING_TLV_ENCRYPTED_DATA, {0}}
        });
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), duplicateState2.data(), duplicateState2.size()), "duplicate State rejected");
        const std::vector<uint8_t> extraFieldState2 = encode({
            {RPPAIRING_TLV_STATE, {0x02}},
            {RPPAIRING_TLV_PUBLIC_KEY, std::vector<uint8_t>(peerEphemeralPublic.begin(), peerEphemeralPublic.end())},
            {RPPAIRING_TLV_ENCRYPTED_DATA, {0}}, {RPPAIRING_TLV_INFO, {1}}
        });
        check(!verify_pair_verify_state2(shared.data(), hostPublic.data(), peerEphemeralPublic.data(),
              peerIdentifier, peerPublic.data(), extraFieldState2.data(), extraFieldState2.size()), "unknown State 2 field rejected");

        const std::vector<uint8_t> state4 = encode({{RPPAIRING_TLV_STATE, {0x04}}});
        check(verify_pair_verify_state4(state4.data(), state4.size()), "exact State 4 accepted");
        check(!verify_pair_verify_state4(nullptr, 0), "empty State 4 rejected");
        const std::vector<uint8_t> wrongState4 = encode({{RPPAIRING_TLV_STATE, {0x03}}});
        check(!verify_pair_verify_state4(wrongState4.data(), wrongState4.size()), "wrong State 4 rejected");
        const std::vector<uint8_t> duplicateState4 = encode({{RPPAIRING_TLV_STATE, {0x04}}, {RPPAIRING_TLV_STATE, {0x04}}});
        check(!verify_pair_verify_state4(duplicateState4.data(), duplicateState4.size()), "duplicate State 4 rejected");
        const std::vector<uint8_t> errorState4 = encode({{RPPAIRING_TLV_STATE, {0x04}}, {RPPAIRING_TLV_ERROR_RESPONSE, {1}}});
        check(!verify_pair_verify_state4(errorState4.data(), errorState4.size()), "State 4 error response rejected");

        std::array<uint8_t, 64> sessionKey = {};
        for (size_t i = 0; i < sessionKey.size(); ++i) sessionKey[i] = static_cast<uint8_t>(i + 1);
        std::string setupIdentifier;
        std::array<uint8_t, 32> setupPeerKey = {};
        const std::vector<uint8_t> validState6 = state6Payload(
            sessionKey.data(), peerPrivate.data(), peerPublic.data(), "setup-peer-77", 400
        );
        check(verify_pair_setup_state6(sessionKey.data(), sessionKey.size(), validState6.data(), validState6.size(),
              setupIdentifier, setupPeerKey), "valid chunked State 6 proof");
        check(setupIdentifier == "setup-peer-77", "State 6 identity returned");
        check(std::equal(setupPeerKey.begin(), setupPeerKey.end(), peerPublic.begin()), "State 6 public key returned");
        std::vector<TlvEntry> parsedState6;
        check(Tlv8::deserialize(validState6.data(), validState6.size(), parsedState6), "parse positive State 6");
        for (TlvEntry& entry : parsedState6) {
            if (entry.type == RPPAIRING_TLV_ENCRYPTED_DATA) entry.data.back() ^= 1;
        }
        const std::vector<uint8_t> badTagState6 = encode(parsedState6);
        check(!verify_pair_setup_state6(sessionKey.data(), sessionKey.size(), badTagState6.data(), badTagState6.size(),
              setupIdentifier, setupPeerKey), "bad State 6 AEAD tag rejected");
        const std::vector<uint8_t> badSignatureState6 = state6Payload(
            sessionKey.data(), peerPrivate.data(), peerPublic.data(), "setup-peer-77", 16, true
        );
        check(!verify_pair_setup_state6(sessionKey.data(), sessionKey.size(), badSignatureState6.data(), badSignatureState6.size(),
              setupIdentifier, setupPeerKey), "bad State 6 signature rejected");
        const std::vector<uint8_t> wrongState6 = encode({{RPPAIRING_TLV_STATE, {0x05}}, {RPPAIRING_TLV_ENCRYPTED_DATA, {0}}});
        check(!verify_pair_setup_state6(sessionKey.data(), sessionKey.size(), wrongState6.data(), wrongState6.size(),
              setupIdentifier, setupPeerKey), "wrong State 6 rejected");
        check(!verify_pair_setup_state6(sessionKey.data(), sessionKey.size(), nullptr, 0,
              setupIdentifier, setupPeerKey), "empty State 6 rejected");
        const std::vector<uint8_t> emptySessionState6 = validState6;
        check(!verify_pair_setup_state6(nullptr, sessionKey.size(), emptySessionState6.data(), emptySessionState6.size(),
              setupIdentifier, setupPeerKey), "missing SRP key rejected");
        const std::vector<uint8_t> missingState6Info = state6Payload(
            sessionKey.data(), peerPrivate.data(), peerPublic.data(), "setup-peer-77", 16, false, false
        );
        check(!verify_pair_setup_state6(sessionKey.data(), sessionKey.size(), missingState6Info.data(),
              missingState6Info.size(), setupIdentifier, setupPeerKey), "missing State 6 info rejected");

        std::vector<uint8_t> setupState4Proof(64, 0x4a);
        std::vector<uint8_t> parsedProof;
        const std::vector<uint8_t> setupState4 = encode({
            {RPPAIRING_TLV_STATE, {0x04}}, {RPPAIRING_TLV_PROOF, setupState4Proof}
        });
        check(parse_pair_setup_state4(setupState4.data(), setupState4.size(), parsedProof), "valid setup State 4 proof structure");
        check(parsedProof == setupState4Proof, "setup State 4 proof exact bytes");
        const std::vector<uint8_t> missingProof = encode({{RPPAIRING_TLV_STATE, {0x04}}});
        check(!parse_pair_setup_state4(missingProof.data(), missingProof.size(), parsedProof), "missing SRP proof rejected");
        const std::vector<uint8_t> duplicateProof = encode({
            {RPPAIRING_TLV_STATE, {0x04}}, {RPPAIRING_TLV_PROOF, setupState4Proof}, {RPPAIRING_TLV_PROOF, setupState4Proof}
        });
        check(!parse_pair_setup_state4(duplicateProof.data(), duplicateProof.size(), parsedProof), "duplicate SRP proof rejected");

        PairingSetupTestDeviceInfo setupFixture = {};
        for (size_t index = 0; index < setupFixture.alt_irk.size(); ++index) {
            setupFixture.alt_irk[index] = static_cast<uint8_t>(0x80 + index);
        }
        setupFixture.mac = {0x02, 0x34, 0x56, 0x78, 0x9a, 0xbc};
        setupFixture.bluetooth_address = "02:34:56:78:9A:BC";
        setupFixture.serial_number = "BSTEST000001";
        setupFixture.model = "SyntheticHost1,1";
        setupFixture.name = "Synthetic Pairing Host";
        check(valid_setup_test_device_info(&setupFixture), "synthetic Pair-Setup metadata accepted by test-only path");
        PairingSetupTestDeviceInfo placeholderFixture = setupFixture;
        placeholderFixture.alt_irk = {
            0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
            0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00
        };
        placeholderFixture.mac = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66};
        placeholderFixture.bluetooth_address = "11:22:33:44:55:66";
        placeholderFixture.serial_number = "AAAAAAAAAAAA";
        check(!valid_setup_test_device_info(&placeholderFixture), "all inherited Pair-Setup placeholders rejected");

        rppairing_identity_t identity = {};
        check(rppairing_identity_generate("host-test", &identity) == RPPAIRING_E_SUCCESS, "host identity generated");
        check(rppairing_identity_validate(&identity) == RPPAIRING_E_SUCCESS, "valid host key pair accepted");
        const std::string validPlist = plistFor(identity);
        rppairing_identity_t parsedIdentity = {};
        check(rppairing_identity_from_plist(validPlist.data(), validPlist.size(), &parsedIdentity) == RPPAIRING_E_SUCCESS,
              "valid pairing record parsed");
        check(std::memcmp(&identity, &parsedIdentity, sizeof(identity)) == 0, "pairing record round trip");
        std::array<uint8_t, 32> secondPrivate = {}, secondPublic = {};
        check(Crypto::ed25519_keypair(secondPrivate.data(), secondPublic.data()), "second host keypair");
        const std::string privateKeyBase64 = Crypto::base64_encode(secondPrivate.data(), secondPrivate.size());
        std::string mismatchedPlist = validPlist;
        const std::string privateMarker = "<key>private_key</key>";
        const size_t privateStart = mismatchedPlist.find("<data>", mismatchedPlist.find(privateMarker));
        const size_t privateEnd = mismatchedPlist.find("</data>", privateStart);
        check(privateStart != std::string::npos && privateEnd != std::string::npos, "private key field located");
        mismatchedPlist.replace(privateStart + 6, privateEnd - (privateStart + 6), privateKeyBase64);
        parsedIdentity = identity;
        check(rppairing_identity_from_plist(mismatchedPlist.data(), mismatchedPlist.size(), &parsedIdentity) == RPPAIRING_E_INVALID_ARG,
              "mismatched pairing record key pair rejected");
        check(std::memcmp(&identity, &parsedIdentity, sizeof(identity)) == 0, "failed record parse preserves prior identity");
        std::string missingIdentifier = validPlist;
        const size_t identifierStart = missingIdentifier.find("\t<key>identifier</key>");
        const size_t identifierEnd = missingIdentifier.find("</string>", identifierStart);
        check(identifierStart != std::string::npos && identifierEnd != std::string::npos, "identifier field located");
        missingIdentifier.erase(identifierStart, identifierEnd + 9 - identifierStart);
        check(rppairing_identity_from_plist(missingIdentifier.data(), missingIdentifier.size(), &parsedIdentity) == RPPAIRING_E_INVALID_ARG,
              "missing pairing identifier rejected");
        std::string duplicatePublic = validPlist;
        const size_t dictEnd = duplicatePublic.find("</dict>");
        const size_t publicStart = duplicatePublic.find("\t<key>public_key</key>");
        const size_t publicEnd = duplicatePublic.find("</data>", publicStart) + 7;
        duplicatePublic.insert(dictEnd, duplicatePublic.substr(publicStart, publicEnd - publicStart));
        check(rppairing_identity_from_plist(duplicatePublic.data(), duplicatePublic.size(), &parsedIdentity) == RPPAIRING_E_INVALID_ARG,
              "duplicate pairing key rejected");
        check(rppairing_identity_from_plist(std::string(65537, 'x').data(), 65537, &parsedIdentity) == RPPAIRING_E_INVALID_ARG,
              "oversized pairing record rejected");
        rppairing_identity_t mismatchedIdentity = identity;
        mismatchedIdentity.public_key[0] ^= 1;
        check(rppairing_identity_validate(&mismatchedIdentity) == RPPAIRING_E_INVALID_ARG, "in-memory key mismatch rejected");

        runPairVerifyCase(identity, false, false, false, 0x04, false, RPPAIRING_E_SUCCESS, true);
        runPairVerifyCase(identity, false, true, false, 0x04, false, RPPAIRING_E_VERIFY_FAILED, false);
        runPairVerifyCase(identity, false, false, false, 0x04, false, RPPAIRING_E_VERIFY_FAILED, false,
                          10000, 0, false, true);
        runPairVerifyCase(identity, true, false, false, 0x04, false, RPPAIRING_E_VERIFY_FAILED, false);
        runPairVerifyCase(identity, false, false, false, 0x06, false, RPPAIRING_E_VERIFY_FAILED, true);
        runPairVerifyCase(identity, false, false, false, 0x04, true, RPPAIRING_E_VERIFY_FAILED, true);
        runPairVerifyCase(identity, false, false, true, 0x04, false, RPPAIRING_E_VERIFY_FAILED, true);
        runPairVerifyCase(identity, false, false, false, 0x04, false, RPPAIRING_E_TIMEOUT, false, 50, 150, true);
        runPairVerifyCase(identity, false, false, false, 0x04, false, RPPAIRING_E_CONN_FAILED, false, 10000, 0, true);
        runPairVerifyCase(identity, false, false, false, 0x04, false, RPPAIRING_E_MALFORMED_MESSAGE, false,
                          10000, 0, false, false,
                          "{\"message\":{\"plain\":{\"_0\":{}}}}", false);

        MockSetupPeer setupPeer;
        rppairing_client_t setupClient = nullptr;
        check(rppairing_client_new("127.0.0.1", setupPeer.port, "synthetic-setup-host", &setupClient) == RPPAIRING_E_SUCCESS,
              "synthetic Pair-Setup client connected");
        rppairing_pairing_context_t setupContext = validContext(RPPAIRING_INTENT_ENROLL_NEW_PEER);
        timespec setupStart = {};
        check(clock_gettime(CLOCK_MONOTONIC, &setupStart) == 0, "synthetic setup deadline clock");
        setupContext.deadline_monotonic_ns = static_cast<uint64_t>(setupStart.tv_sec) * 1000000000ULL +
            static_cast<uint64_t>(setupStart.tv_nsec) + 60000000000ULL;
        check(rppairing_client_set_pairing_context(setupClient, &setupContext) == RPPAIRING_E_SUCCESS,
              "synthetic Pair-Setup consent and context frozen");
        rppairing_identity_t enrolledIdentity = {};
        pinCallbackCalls = 0;
        const rppairing_error_t setupStatus = rppairing_pair_setup_with_test_metadata(
            setupClient, &enrolledIdentity, pinCallback, nullptr, &setupFixture
        );
        const int setupPinCalls = pinCallbackCalls;
        const bool setupPeerValidated = setupPeer.receivedState3 && setupPeer.verifiedClientProof &&
            setupPeer.receivedState5 && setupPeer.verifiedHostMetadata;
        const bool setupIdentityValid = rppairing_identity_validate(&enrolledIdentity) == RPPAIRING_E_SUCCESS;
        rppairing_pairing_result_t setupResult = {};
        const rppairing_error_t setupResultStatus = rppairing_client_get_pairing_result(setupClient, &setupResult);
        const bool setupBindingUnqualified = setupResult.peer_key_authenticated && !setupResult.device_binding_qualified &&
            std::string(setupResult.peer_identifier) == "setup-peer-77";
        const bool setupContextPreserved = std::memcmp(&setupResult.context, &setupContext, sizeof(setupContext)) == 0;
        rppairing_client_free(setupClient);
        setupPeer.finish();
        if (setupStatus != RPPAIRING_E_SUCCESS) {
            std::cerr << "Synthetic setup returned status " << setupStatus << ", result " << setupResultStatus <<
                ", pin callbacks " << setupPinCalls << " after peer stage " << setupPeer.stage.load() << "\n";
        }
        check(setupStatus == RPPAIRING_E_SUCCESS, "complete synthetic Pair-Setup reaches authenticated State 6");
        check(setupPinCalls == 1, "Pair-Setup obtains its explicit PIN exactly once");
        check(setupPeerValidated, "synthetic SRP peer verifies State 3 and receives only supplied host metadata in State 5");
        check(setupIdentityValid, "candidate identity is committed only after valid synthetic State 6");
        check(setupResultStatus == RPPAIRING_E_SUCCESS && setupBindingUnqualified,
              "setup result authenticates peer key but keeps physical-device binding unqualified");
        check(setupContextPreserved, "setup result retains its exact frozen consent and operation context");
        pinCallbackCalls = 0;

        QuietServer server;
        rppairing_client_t client = nullptr;
        check(rppairing_client_new("127.0.0.1", server.port, "host-test", &client) == RPPAIRING_E_SUCCESS,
              "local native test client created");
        check(rppairing_connect(client, &identity, pinCallback, nullptr) == RPPAIRING_E_INVALID_ARG,
              "connect requires an explicit pairing context");
        check(pinCallbackCalls == 0, "verification failure never invokes setup PIN callback");
        rppairing_pairing_context_t invalid = validContext(RPPAIRING_INTENT_ENROLL_NEW_PEER);
        invalid.device_generation = 0;
        check(rppairing_client_set_pairing_context(client, &invalid) == RPPAIRING_E_INVALID_ARG,
              "zero generation rejected");
        rppairing_pairing_context_t enrollment = validContext(RPPAIRING_INTENT_ENROLL_NEW_PEER);
        check(rppairing_client_set_pairing_context(client, &enrollment) == RPPAIRING_E_SUCCESS,
              "frozen enrollment context accepted");
        rppairing_identity_t newIdentity = {};
        check(rppairing_pair_setup(client, &newIdentity, nullptr, nullptr) == RPPAIRING_E_UNAVAILABLE,
              "pair setup is blocked until real local identity metadata is qualified");
        check(pinCallbackCalls == 0, "missing PIN callback never defaults or prompts implicitly");
        newIdentity = identity;
        const rppairing_identity_t previousIdentity = newIdentity;
        check(rppairing_pair_setup(client, &newIdentity, pinCallback, nullptr) == RPPAIRING_E_INVALID_ARG,
              "new enrollment cannot overwrite an existing pairing identity");
        check(std::memcmp(&newIdentity, &previousIdentity, sizeof(newIdentity)) == 0,
              "rejected replacement preserves the prior identity");
        check(pinCallbackCalls == 0, "rejected replacement does not request a PIN");
        rppairing_pairing_result_t result = {};
        check(rppairing_client_get_pairing_result(client, &result) == RPPAIRING_E_NOT_FOUND,
              "unauthenticated result is not published");
        check(std::memcmp(&newIdentity, &previousIdentity, sizeof(newIdentity)) == 0,
              "failed enrollment preserves caller identity");
        rppairing_client_free(client);
        server.finish();
        check(server.received.empty(), "invalid setup path sends no pairing data");

        std::cout << "PASS " << checks.load() << " native assertions\n";
        return 0;
    }
    """#
}

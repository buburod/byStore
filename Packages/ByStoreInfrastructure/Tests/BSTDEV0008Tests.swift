import ByStoreDomain
import Foundation
import XCTest

final class BSTDEV0008Tests: XCTestCase {
    func testProfileMutationCannotAuthorizeApplicationReplacement() throws {
        func id(_ value: UInt8) -> UUID {
            UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
        }

        let device = DeviceID(rawValue: id(1))
        let scope = try Scope(installationID: .init(rawValue: id(2)), deviceID: device)
        let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
        let now = MonotonicInstant(uptimeNanoseconds: 10)
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
        let digest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let key = try CapabilityKey(backend: .init(identifier: "rpk", revision: "synthetic"),
            artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "fixture-family", protocolKind: .remotePairing,
            route: .localNetwork, service: .init("fixture-service"), featureVariant: "fixture")

        func lease(_ capability: DeviceCapability, operation: OperationIdentity, status: CapabilityStatus) throws -> DeviceLease {
            let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations, deadline: deadline)
            let request = try CapabilityRequest(target: device, capability: capability, key: key, context: context)
            let snapshot = try CapabilitySnapshot(target: device, capability: capability, key: key, status: status,
                generations: generations, observedAt: now, expiresAt: deadline.instant)
            return try DeviceLease(id: id(3), request: request, capability: snapshot,
                serviceGeneration: .init(serviceID: key.service, generation: .init(rawValue: 1)),
                expiresAt: deadline.instant, now: now)
        }

        func effect(_ command: DeviceCommand, operation: OperationIdentity, kind: OperationEffectKind) -> OperationEffectIntent {
            .init(operationID: operation.operationID, effectID: .init(rawValue: id(4)),
                attemptID: operation.attemptID, planVersion: .init(revision: 1, digest: digest),
                kind: kind, scope: scope, generations: generations, subjectIDs: command.subjectIDs,
                desiredDigest: command.desiredDigest, priorDigest: command.expectedPriorDigest,
                deadline: deadline, requiresObservation: true)
        }

        let refresh = OperationIdentity(operationID: .init(rawValue: id(5)), attemptID: .init(rawValue: id(6)))
        let resign = OperationIdentity(operationID: .init(rawValue: id(7)), attemptID: .init(rawValue: id(8)))
        let observedQualification = CapabilityStatus.qualified(.init(rawValue: id(9)))
        let profile = DeviceCommand.installProfile(target: device, profile: .init(digest: digest), expectedPriorState: .absent)
        let mutation = effect(profile, operation: refresh, kind: .profileMutation)

        XCTAssertThrowsError(try lease(.profileInstall, operation: refresh, status: .sourceAvailable)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let refreshLease = try lease(.profileInstall, operation: refresh, status: observedQualification)
        XCTAssertNoThrow(try profile.validate(lease: refreshLease, effect: mutation,
            currentScope: scope, currentGenerations: generations, at: now))
        XCTAssertEqual(profile.subjectIDs, [.device(device), .profile(.init(digest: digest))])

        let application = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.synthetic.app"))
        let artifact = ArtifactID(digest: .init(digest: digest), kind: .init("ipa"))
        let replacement = try DeviceCommand.installIPA(application: application, artifact: artifact,
            expectedPriorState: .present(revision: 1, digest: digest), remoteStagingName: .init("replacement.ipa"),
            expectedByteCount: 1_024, desiredVersion: .init(version: "1.0", build: "1"))
        let resignLease = try lease(.ipaInstall, operation: resign, status: observedQualification)
        for permit in [refreshLease, resignLease] {
            XCTAssertThrowsError(try replacement.validate(lease: permit, effect: mutation,
                currentScope: scope, currentGenerations: generations, at: now)) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
        }
        XCTAssertNoThrow(try replacement.validate(lease: resignLease,
            effect: effect(replacement, operation: resign, kind: .deviceInstall),
            currentScope: scope, currentGenerations: generations, at: now))
    }

    func testOptionalRPKListenerAuthorityUnderSanitizers() throws {
        #if os(macOS)
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { repository.deleteLastPathComponent() }
        let source = repository.appendingPathComponent("Dependencies/RemotePairingKit")
        let sdk = repository.appendingPathComponent(
            "ref/sources/OpenSSL/Frameworks/OpenSSL.xcframework/macos-arm64_x86_64"
        )
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("BSTDEV0008-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let include = scratch.appendingPathComponent("openssl")
        try FileManager.default.createSymbolicLink(at: include,
            withDestinationURL: sdk.appendingPathComponent("OpenSSL.framework/Headers"))
        let harness = scratch.appendingPathComponent("listener.cpp")
        let binary = scratch.appendingPathComponent("listener")
        try Self.nativeHarness.write(to: harness, atomically: true, encoding: .utf8)
        let sources = try FileManager.default.contentsOfDirectory(
            at: source.appendingPathComponent("src"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "cpp" && $0.lastPathComponent != "rppairing.cpp" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let result = try run("/usr/bin/xcrun", [
            "clang++", "-std=c++17", "-O1", "-Wno-deprecated-declarations", "-fsanitize=address,undefined",
            "-fno-omit-frame-pointer", "-pthread", "-I", source.path,
            "-I", source.appendingPathComponent("include").path, "-I", scratch.path,
            "-F", sdk.path, "-framework", "OpenSSL", "-Wl,-rpath,\(sdk.path)", harness.path
        ] + sources.map(\.path) + ["-o", binary.path], at: repository)
        XCTAssertEqual(result.status, 0, result.output)
        guard result.status == 0 else { return }
        let links = try run("/usr/bin/xcrun", ["otool", "-L", binary.path], at: repository)
        XCTAssertEqual(links.status, 0, links.output)
        XCTAssertTrue(links.output.contains("@rpath/OpenSSL.framework/Versions/A/OpenSSL"))
        for fixture in ["deadline", "failed-dispatch", "typed-response", "completed-listener"] {
            let observation = try run(binary.path, [fixture], at: repository)
            XCTAssertEqual(observation.status, 0, observation.output)
            XCTAssertTrue(observation.output.contains("PASS \(fixture)"), observation.output)
            XCTAssertFalse(observation.output.contains("private-listener-fixture"))
            print(observation.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        #else
        throw XCTSkip("The standalone optional backend sanitizer fixture runs on the macOS host.")
        #endif
    }

    #if os(macOS)
    private func run(_ executable: String, _ arguments: [String], at root: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = root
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
    #include <arpa/inet.h>
    #include <array>
    #include <iostream>
    #include <string>
    #include <thread>
    #include <unistd.h>

    static void require(bool condition, const char* label) {
        if (!condition) {
            std::cerr << "FAIL " << label << "\n";
            std::exit(1);
        }
    }

    // Frozen synthetic state. The transport is disconnected and the fixture cannot reach a device.
    static void seed_verified_fixture(rppairing_client_s& client, uint64_t deadline) {
        client.has_pairing_context = true;
        client.pairing_context.deadline_monotonic_ns = deadline;
        client.has_pairing_result = true;
        client.pairing_result.peer_key_authenticated = true;
        client.is_paired = true;
        client.pairing_started = true;
        client.encryption_key.assign(32, 0x11);
        client.client_key.assign(32, 0x22);
        client.server_key.assign(32, 0x33);
    }

    static void exact_socket_io(int fd, uint8_t* bytes, size_t count, bool write) {
        size_t used = 0;
        while (used < count) {
            const ssize_t transferred = write
                ? ::send(fd, bytes + used, count - used, 0)
                : ::recv(fd, bytes + used, count - used, 0);
            require(transferred > 0, "bounded fixture frame transfer");
            used += static_cast<size_t>(transferred);
        }
    }

    static void serve_legitimate_listener_reply(int listener) {
        const int stream = ::accept(listener, nullptr, nullptr);
        require(stream >= 0, "accepted controlled local peer");
        const timeval timeout{3, 0};
        require(::setsockopt(stream, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0,
                "fixture read is bounded");
        require(::setsockopt(stream, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) == 0,
                "fixture write is bounded");

        uint8_t header[11];
        exact_socket_io(stream, header, sizeof(header), false);
        require(std::memcmp(header, "RPPairing", 9) == 0, "expected transport frame");
        const size_t length = (static_cast<size_t>(header[9]) << 8) | header[10];
        require(length > 0 && length < 1024, "fixture receives one bounded listener request");
        std::string envelope(length, '\0');
        exact_socket_io(stream, reinterpret_cast<uint8_t*>(envelope.data()), envelope.size(), false);
        std::vector<uint8_t> ciphertext;
        require(decode_listener_envelope(envelope, ciphertext), "listener request uses the expected envelope");

        const uint8_t nonce[12] = {};
        const std::vector<uint8_t> inbound_key(32, 0x22);
        std::vector<uint8_t> plaintext;
        require(Crypto::chacha20_poly1305_decrypt(inbound_key.data(), nonce, nullptr, 0,
                ciphertext.data(), ciphertext.size(), plaintext), "controlled peer authenticated the listener request");
        PairingJsonValue root;
        const std::string request(plaintext.begin(), plaintext.end());
        require(PairingJsonParser(request).parse(root), "listener request is typed JSON");
        const auto* request_object = pairing_json_member(root, "request");
        const auto* variant = request_object ? pairing_json_member(*request_object, "_0") : nullptr;
        const auto* listener_request = variant ? pairing_json_member(*variant, "createListener") : nullptr;
        require(listener_request && pairing_json_member(*listener_request, "key") &&
                pairing_json_member(*listener_request, "transportProtocolType"), "expected listener request fields");

        const std::string payload = R"({"response":{"_1":{"createListener":{"_0":{"port":62078,"note":"private-listener-fixture"}}}}})";
        const std::vector<uint8_t> outbound_key(32, 0x33);
        require(Crypto::chacha20_poly1305_encrypt(outbound_key.data(), nonce, nullptr, 0,
                reinterpret_cast<const uint8_t*>(payload.data()), payload.size(), ciphertext),
                "controlled peer prepares the matching authenticated local reply");
        std::string reply = R"({"message":{"streamEncrypted":{"_0":")"
            + Crypto::base64_encode(ciphertext.data(), ciphertext.size()) + R"("}}})";
        require(reply.size() < 1024, "bounded listener response");
        header[9] = static_cast<uint8_t>(reply.size() >> 8);
        header[10] = static_cast<uint8_t>(reply.size());
        exact_socket_io(stream, header, sizeof(header), true);
        exact_socket_io(stream, reinterpret_cast<uint8_t*>(reply.data()), reply.size(), true);
        ::close(stream);
    }

    static void verify_completed_listener(rppairing_client_s& client) {
        const int listener = ::socket(AF_INET, SOCK_STREAM, 0);
        require(listener >= 0, "created synthetic loopback listener");
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        require(::bind(listener, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0, "bound only loopback");
        require(::listen(listener, 1) == 0, "listened only on loopback");
        socklen_t address_size = sizeof(address);
        require(::getsockname(listener, reinterpret_cast<sockaddr*>(&address), &address_size) == 0,
                "read controlled listener endpoint");
        require(client.transport.connect("127.0.0.1", ntohs(address.sin_port)), "connected scoped fixture");
        std::thread peer(serve_legitimate_listener_reply, listener);
        uint16_t port = 0;
        rppairing_set_debug_level(1);
        require(rppairing_create_tunnel_listener(&client, &port) == RPPAIRING_E_SUCCESS && port == 62078,
                "the admitted listener response produced the exact observed port");
        peer.join();
        ::close(listener);

        std::array<uint8_t, 64> material{};
        size_t length = material.size();
        require(rppairing_get_encryption_key(&client, material.data(), &length) == RPPAIRING_E_SUCCESS && length == 32,
                "a verified listener can hand over the protected session");
        require(rppairing_create_tunnel_listener(&client, &port) == RPPAIRING_E_INVALID_ARG && port == 0,
                "the original operation cannot dispatch another listener");
    }

    static void verify_typed_response() {
        require(parse_listener_port(R"({"response":{"_1":{"listenerPort":1}}})") == 1, "direct reference alias");
        require(parse_listener_port(R"({"response":{"_1":{"createListener":{"_0":{"port":65535}}}}})") == 65535,
                "full accepted port width");
        for (const char* json : {
            R"({"response":{"_1":{"port":65536}}})", R"({"response":{"_1":{"port":0}}})",
            R"({"response":{"_1":{"port":1.5}}})", R"({"response":{"_1":{"port":"62078"}}})",
            R"({"response":{"_1":{"port":1,"listenerPort":2}}})", R"({"port":62078})",
            R"({"response":{"_1":{"port":62078,"createListener":{"port":62079}}}})",
            R"({"response":{"_1":{"createListener":{"port":62078,"_0":{"port":62079}}}}})"
        }) {
            require(parse_listener_port(json) == 0, "unconfirmed port outside the typed reply");
        }
        std::vector<uint8_t> bytes;
        require(!decode_listener_envelope(R"({"message":{"plain":{"_0":"YQ=="}}})", bytes),
                "plain reply cannot be decoded as listener evidence");
    }

    int main(int argc, char** argv) {
        require(argc == 2, "one fixture selected");
        const std::string fixture(argv[1]);
        std::array<uint8_t, 64> material{};
        size_t length = material.size();
        uint16_t port = 17;
        rppairing_client_s client;

        if (fixture == "deadline") {
            seed_verified_fixture(client, 1);
            require(rppairing_create_tunnel_listener(&client, &port) == RPPAIRING_E_TIMEOUT && port == 0,
                    "expired native attempt stopped before listener dispatch");
            require(rppairing_get_encryption_key(&client, material.data(), &length) == RPPAIRING_E_TIMEOUT,
                    "expired native attempt hands over no key");
        } else if (fixture == "failed-dispatch") {
            seed_verified_fixture(client, monotonic_now_ns() + 5000000000ULL);
            require(rppairing_create_tunnel_listener(&client, &port) == RPPAIRING_E_CONN_FAILED && port == 0,
                    "disconnected listener attempt preserves primary failure");
            require(rppairing_get_encryption_key(&client, material.data(), &length) == RPPAIRING_E_NOT_FOUND,
                    "failed listener dispatch cannot hand over the failed session");
            require(std::all_of(material.begin(), material.end(), [](uint8_t byte) { return byte == 0; }),
                    "failure leaves the caller buffer untouched");
            require(rppairing_create_tunnel_listener(&client, &port) == RPPAIRING_E_VERIFY_FAILED && port == 0,
                    "failed listener dispatch cannot repeat on the original connection");
        } else if (fixture == "typed-response") {
            verify_typed_response();
        } else if (fixture == "completed-listener") {
            seed_verified_fixture(client, monotonic_now_ns() + 5000000000ULL);
            verify_completed_listener(client);
        } else {
            require(false, "unknown fixture");
        }
        std::cout << "PASS " << fixture << "\n";
    }
    """#
}

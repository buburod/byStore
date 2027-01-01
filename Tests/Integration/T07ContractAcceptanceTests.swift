import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreInfrastructure
#if T07_SELECTED_IDEVICE
import RepairedIDevice
#endif

/// The host fixtures exercise the Swift lifetime boundary. The selected Simulator test
/// target links the verified Minimuxer archive for the ABI assertions below.
final class T07ContractAcceptanceTests: XCTestCase {
    func testNativeCopyAdmitsOnlyValidPointerLengthAndRetainsNoBorrow() throws {
        for length in [-1, 1, 17] {
            guard case .failure(let issue) = NativeBufferCopy.copy(baseAddress: nil, length: length, maximumLength: 16) else {
                return XCTFail("Expected bounded native buffer rejection")
            }
            XCTAssertEqual(issue.code, .invalidInput)
        }
        XCTAssertEqual(try NativeBufferCopy.copy(baseAddress: nil, length: 0, maximumLength: 16).get(), Data())
        var bytes = [UInt8](repeating: 0x9a, count: 16)
        let retained = try bytes.withUnsafeBytes {
            try NativeBufferCopy.copy(baseAddress: $0.baseAddress, length: $0.count, maximumLength: 16).get()
        }
        bytes[0] = 0x12
        XCTAssertEqual(retained.count, 16)
        XCTAssertEqual(retained.first, 0x9a)
    }

    func testExpiredQueuedWorkCannotEnterTheNativeLane() async throws {
        let executor = try NativeBlockingExecutor(deviceID: .init(rawValue: UUID()))
        let clock = T07Clock()
        let (entered, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let first = Task {
            defer { signal.finish() }
            return await executor.execute(deadline: .init(instant: .init(uptimeNanoseconds: 80)), clock: clock,
                                   semantics: .readOnly) {
                signal.yield(())
                return .success(release.wait(timeout: .now() + 5) == .success)
            }
        }
        var events = entered.makeAsyncIterator()
        guard await events.next() != nil else { return XCTFail("Native lane closed before the first invocation") }
        let calls = T07Events()
        let second = Task {
            await executor.execute(deadline: .init(instant: .init(uptimeNanoseconds: 30)), clock: clock,
                                   semantics: .readOnly) {
                calls.append("queued")
                return .success(1)
            }
        }
        let expiration = DispatchTime.now() + .seconds(2)
        while await executor.outstandingJobCount != 2 && DispatchTime.now() < expiration {
            await Task.yield()
        }
        let outstanding = await executor.outstandingJobCount
        XCTAssertEqual(outstanding, 2)
        clock.set(30)
        release.signal()
        let completed = await first.value
        XCTAssertTrue(try completed.rawResult.get())
        let denied = await second.value
        XCTAssertFalse(denied.wasInvoked)
        guard case .notInvoked(let issue) = denied.effectiveOutcome else { return XCTFail("Expected expiry before invocation") }
        XCTAssertEqual(issue.code, .deadlineExceeded)
        XCTAssertEqual(calls.values, [])
    }

    #if T07_SELECTED_IDEVICE
    func testSelectedSliceReturnsOnlyOpaqueErrorsWithItsMatchingFree() throws {
        XCTAssertEqual(MemoryLayout<IdeviceFfiError>.size, 16)
        XCTAssertEqual(MemoryLayout<UnsafeRawPointer>.size, 8)
        var sample: UInt8 = 0x9a
        for _ in 0..<32 {
            var result: OpaquePointer?
            let invalid = withUnsafePointer(to: &sample) {
                idevice_query_installed_apps(nil, $0, 1, 1, &result)
            }
            let error = try XCTUnwrap(invalid)
            defer { idevice_error_free(error) }
            XCTAssertNotEqual(idevice_readback_error_code(error), 0)
            XCTAssertNil(result)
            XCTAssertEqual(idevice_readback_count(result), 0)
            var bytes: UnsafePointer<UInt8>?
            var length = 1
            XCTAssertFalse(idevice_readback_item(result, 0, &bytes, &length))
            XCTAssertNil(bytes)
            XCTAssertEqual(length, 0)
            idevice_readback_free(result)
        }
    }

    func testExactSelectedNativeErrorPropagatesThroughSwiftOwner() async throws {
        let fixture = try SelectedQueryFixture()
        let ledger = T07Events()
        let executor = try NativeBlockingExecutor(deviceID: fixture.selection.lease.target)
        let allocation = await NativeHandleOwner.acquire(
            context: fixture.native, executor: executor, deadline: fixture.selection.request.deadline, clock: fixture.clock,
            allocator: NativeHandleAllocator(allocate: {
                ledger.append("fixture-allocate")
                // This token belongs to Swift. The selected test bridge passes a nil native
                // provider to the exact ABI, so the token never enters native code.
                return .success(IDeviceQueryHandle(pointer: OpaquePointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))))
            }, release: {
                UnsafeMutableRawPointer($0.pointer).deallocate()
                ledger.append("fixture-release")
                return nil
            })
        )
        guard case .acquired(let owner) = allocation else { return XCTFail("Expected the Swift fixture owner") }
        let abi = IDeviceQueryABI(apps: { _, filter, size, timeout, result in
            idevice_query_installed_apps(nil, filter, size, timeout, result).map(OpaquePointer.init)
        }, profiles: { _, timeout, result in
            idevice_query_profiles(nil, timeout, result).map(OpaquePointer.init)
        }, count: idevice_readback_count, item: idevice_readback_item, errorCode: {
            idevice_readback_error_code($0.map { UnsafePointer<IdeviceFfiError>($0) })
        }, releaseResult: idevice_readback_free, releaseError: {
            idevice_error_free($0.map { UnsafeMutablePointer<IdeviceFfiError>($0) })
        })
        let queries = IDeviceQueries(applications: owner, abi: abi, clock: fixture.clock, current: { _ in fixture.selection })
        do {
            _ = try await queries.observe(fixture.query, selection: fixture.selection)
            XCTFail("Expected native rejection")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertEqual(failure.operationID, fixture.selection.lease.operation.operationID)
            XCTAssertEqual(failure.scope, fixture.selection.lease.scope)
            XCTAssertFalse(String(reflecting: failure).contains("private-t07-fixture"))
        }
        _ = await owner.close()
        XCTAssertEqual(ledger.values, ["fixture-allocate", "fixture-release"])
    }
    #endif
}

final class T07Clock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { tick = value } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
}

final class T07Events: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var values: [String] { lock.withLock { entries } }
    func append(_ value: String) { lock.withLock { entries.append(value) } }
}

#if T07_SELECTED_IDEVICE
private struct SelectedQueryFixture: Sendable {
    let clock = T07Clock()
    let selection: IDeviceQuerySelection
    let query: DeviceQuery
    let native: NativeOwnerContext

    init() throws {
        let device = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: device)
        let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
        let context = DeviceRequestContext(
            operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
            scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 100_000_000))
        )
        let manifest = try XCTUnwrap(Bundle(for: T07ContractAcceptanceTests.self)
            .url(forResource: "QualifiedArtifactManifest", withExtension: "json"))
        let content = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest))
        let targets = try XCTUnwrap((content as? [String: Any])?["targets"] as? [String: [String: Any]])
        #if targetEnvironment(simulator)
        let slice = "ios-simulator-arm64"
        #else
        let slice = "ios-device"
        #endif
        let digest = try SHA256Digest(hex: XCTUnwrap(targets[slice]?["archiveSHA256"] as? String))
        let service = DeviceServiceID(rawValue: "com.apple.mobile.installation_proxy")
        let reference = ServiceGenerationReference(serviceID: service, generation: .init(rawValue: 1))
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "t07-exact-slice"),
            artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "fixture-family", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "fixture-query")
        let request = try CapabilityRequest(target: device, capability: .installedAppQuery, key: key, context: context)
        let qualification = try CapabilitySnapshot(target: device, capability: .installedAppQuery, key: key,
            status: .qualified(.init(rawValue: UUID())), generations: generations, observedAt: .init(uptimeNanoseconds: 1),
            expiresAt: .init(uptimeNanoseconds: 90_000_000))
        let lease = try DeviceLease(id: UUID(), request: request, capability: qualification, serviceGeneration: reference,
            expiresAt: .init(uptimeNanoseconds: 80_000_000), now: clock.now())
        let session = NativeSessionBinding(scope: scope, id: UUID(),
            configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)), route: .usb, endpoint: nil,
            routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: digest)
        selection = IDeviceQuerySelection(request: context, lease: lease, session: session)
        native = try NativeOwnerContext(deviceID: device, generations: generations, serviceGeneration: reference, session: session)
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init(rawValue: "example.private-t07-fixture"))
        query = .installedApplications(try InstalledApplicationsQuery(keys: [app]))
    }
}
#endif

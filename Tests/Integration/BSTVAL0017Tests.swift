import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreInfrastructure

final class BSTVAL0017Tests: XCTestCase {
    func testStopDrainsBorrowThenFreesServiceStreamAndSessionInOrder() async throws {
        let device = DeviceID(rawValue: UUID())
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try NativeOwnerContext(deviceID: device, generations: .init(device: .init(rawValue: 1)))
        let clock = T07Clock()
        let ledger = T07Events()
        let resources = try NativeResourceScope(executor: executor, maximumResources: 3)
        let session = try await handle("session", context: context, executor: executor, clock: clock, ledger: ledger)
        let stream = try await handle("stream", context: context, executor: executor, clock: clock, ledger: ledger)
        let service = try await handle("service", context: context, executor: executor, clock: clock, ledger: ledger)
        for owner in [session, stream, service] {
            guard case .adopted = await resources.adopt(owner) else { return XCTFail("Expected scoped adoption") }
        }
        let (entered, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let allowReturn = DispatchSemaphore(value: 0)
        defer { allowReturn.signal() }
        let borrowing = Task {
            defer { signal.finish() }
            return await service.withHandle(expectedContext: context, deadline: .init(instant: .init(uptimeNanoseconds: 80)),
                                     clock: clock, semantics: .readOnly) { value in
                ledger.append("borrow")
                signal.yield(())
                if allowReturn.wait(timeout: .now() + 5) == .success {
                    ledger.append("return")
                    return .success(value)
                }
                return .failure(fixtureFailure(.deadlineExceeded))
            }
        }
        var events = entered.makeAsyncIterator()
        guard await events.next() != nil else { return XCTFail("Native lane closed before the first invocation") }
        let shutdown = Task { await resources.close() }
        let expiry = DispatchTime.now() + .seconds(2)
        while await service.lifecycleSnapshot() == .open && DispatchTime.now() < expiry { await Task.yield() }
        let state = await service.lifecycleSnapshot()
        XCTAssertEqual(state, .closing)
        XCTAssertEqual(ledger.values, ["borrow"])
        allowReturn.signal()
        let observations = await borrowing.value
        guard case .requiresReconciliation(_, let issue) = observations.effectiveOutcome else {
            return XCTFail("Expected the close fence to invalidate the late read")
        }
        XCTAssertEqual(issue.code, .staleGeneration)
        let result = await shutdown.value
        XCTAssertTrue(result.failures.isEmpty)
        _ = await resources.close()
        XCTAssertEqual(ledger.values, ["borrow", "return", "service", "stream", "session"])
    }

    func testCrossLaneResourceRejectionFreesOnlyTheRejectedOwner() async throws {
        let device = DeviceID(rawValue: UUID())
        let first = try NativeBlockingExecutor(deviceID: device)
        let second = try NativeBlockingExecutor(deviceID: device)
        let context = try NativeOwnerContext(deviceID: device, generations: .init(device: .init(rawValue: 1)))
        let clock = T07Clock()
        let ledger = T07Events()
        let resource = try NativeResourceScope(executor: first)
        let retained = try await handle("retained", context: context, executor: first, clock: clock, ledger: ledger)
        let rejected = try await handle("rejected", context: context, executor: second, clock: clock, ledger: ledger)
        guard case .adopted = await resource.adopt(retained),
              case .rejected(.differentSerialLane, let cleanup) = await resource.adopt(rejected) else {
            return XCTFail("Expected a typed serial-lane rejection")
        }
        XCTAssertEqual(cleanup?.failures, [])
        XCTAssertEqual(ledger.values, ["rejected"])
        _ = await resource.close()
        XCTAssertEqual(ledger.values, ["rejected", "retained"])
    }

    func testShortMutationResultPreservesPartialFailureAndSeparateCleanup() async throws {
        let device = DeviceID(rawValue: UUID())
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try NativeOwnerContext(deviceID: device, generations: .init(device: .init(rawValue: 1)))
        let clock = T07Clock()
        let staged = T07Events()
        let partial = fixtureFailure(.partialEffect, certainty: .partial)
        let cleanup = fixtureFailure(.backendFailure, phase: .cleaning)
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 80))
        let acquisition = await NativeHandleOwner.acquire(context: context, executor: executor, deadline: deadline, clock: clock,
            allocator: NativeHandleAllocator(allocate: { .success("session-token") }, release: { _ in
                staged.append("release")
                return cleanup
            }))
        guard case .acquired(let owner) = acquisition else { return XCTFail("Expected controlled fixture owner") }
        let attempted: NativeExecutionReceipt<Int> = await owner.withHandle(expectedContext: context,
                                                                            deadline: deadline, clock: clock) { _ in
            staged.append("short-write")
            return .failure(partial)
        }
        guard case .requiresReconciliation(let raw, let reason) = attempted.effectiveOutcome else {
            return XCTFail("Expected reconciliation of the partial result")
        }
        XCTAssertEqual(reason, partial)
        XCTAssertThrowsError(try raw.get()) { XCTAssertEqual($0 as? Failure, partial) }
        let close = await owner.close()
        XCTAssertEqual(close.failures, [cleanup])
        XCTAssertEqual(staged.values, ["short-write", "release"])
    }

    func testWrongGenerationCannotEnterBorrow() async throws {
        let device = DeviceID(rawValue: UUID())
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try NativeOwnerContext(deviceID: device, generations: .init(device: .init(rawValue: 1)),
            serviceGeneration: .init(serviceID: .init(rawValue: "fixture.service"), generation: .init(rawValue: 2)))
        let replacement = try NativeOwnerContext(deviceID: device, generations: context.generations,
            serviceGeneration: .init(serviceID: .init(rawValue: "fixture.service"), generation: .init(rawValue: 3)))
        let clock = T07Clock()
        let ledger = T07Events()
        let owner = try await handle("release", context: context, executor: executor, clock: clock, ledger: ledger)
        let denied = await owner.withHandle(expectedContext: replacement, deadline: .init(instant: .init(uptimeNanoseconds: 80)),
                                             clock: clock, semantics: .readOnly) { token in
            ledger.append("borrow")
            return .success(token)
        }
        guard case .notInvoked(let issue) = denied.effectiveOutcome else { return XCTFail("Expected generation fence") }
        XCTAssertEqual(issue.code, .staleGeneration)
        XCTAssertEqual(ledger.values, [])
        _ = await owner.close()
        XCTAssertEqual(ledger.values, ["release"])
    }

    private func handle(
        _ tag: String, context: NativeOwnerContext, executor: NativeBlockingExecutor, clock: T07Clock, ledger: T07Events
    ) async throws -> NativeHandleOwner<String> {
        let acquired = await NativeHandleOwner.acquire(context: context, executor: executor,
            deadline: .init(instant: .init(uptimeNanoseconds: 80)), clock: clock,
            allocator: NativeHandleAllocator(allocate: { .success(tag) }, release: {
                ledger.append($0)
                return nil
            }))
        switch acquired {
        case .acquired(let owner): return owner
        case .failed(let issue, _): throw issue
        }
    }
}

private func fixtureFailure(
    _ code: FailureCode, phase: FailurePhase = .transferring, certainty: EffectCertainty = .unavailable
) -> Failure {
    Failure(classification: .init(domain: .device, code: code, phase: phase, retry: .never,
                                 effectCertainty: certainty, recoveryAction: .none))
}

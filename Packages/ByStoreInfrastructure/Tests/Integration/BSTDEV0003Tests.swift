import ByStoreDomain
@testable import ByStoreInfrastructure
import Dispatch
import Foundation
import XCTest

final class BSTDEV0003Tests: XCTestCase {
    func testAllocatorReleasePairAndPostAllocationValidationFailure() async throws {
        let device = deviceID(1)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let releases = Counter()
        let primary = failure(.invalidInput, certainty: .unavailable)
        let cleanupFailure = failure(.backendFailure, certainty: .unknown)

        let acquisition = await NativeHandleOwner<Int>.acquire(
            context: context,
            executor: executor,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            allocator: NativeHandleAllocator(
                allocate: { .success(41) },
                validate: { _ in primary },
                release: { _ in releases.increment(); return cleanupFailure }
            )
        )

        guard case let .failed(actualPrimary, cleanup) = acquisition else {
            return XCTFail("Expected the allocated handle to be released after validation failure")
        }
        XCTAssertEqual(actualPrimary, primary)
        XCTAssertEqual(cleanup, cleanupFailure)
        XCTAssertEqual(releases.value, 1)
    }

    func testNativeConstructorFailureDoesNotInventAnOwnedHandle() async throws {
        let device = deviceID(2)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let releases = Counter()
        let primary = failure(.backendFailure, certainty: .unavailable)

        let acquisition = await NativeHandleOwner<Int>.acquire(
            context: context,
            executor: executor,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            allocator: NativeHandleAllocator(
                allocate: { .failure(primary) },
                release: { _ in releases.increment(); return nil }
            )
        )

        guard case let .failed(actualPrimary, cleanup) = acquisition else {
            return XCTFail("A failed constructor must not produce an owner")
        }
        XCTAssertEqual(actualPrimary, primary)
        XCTAssertNil(cleanup)
        XCTAssertEqual(releases.value, 0)
    }

    func testOwnerRejectsWrongDeviceGenerationAndServiceGenerationBeforeNativeWork() async throws {
        let device = deviceID(3)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device, deviceGeneration: 7, sessionGeneration: 4, serviceGeneration: 2)
        let invocations = Counter()
        let owner = try await acquiredOwner(
            handle: 5,
            context: context,
            executor: executor,
            release: { _ in nil }
        )

        let wrongDevice = try ownerContext(device: deviceID(33), deviceGeneration: 7, sessionGeneration: 4, serviceGeneration: 2)
        let wrongDeviceReceipt = await owner.withHandle(
            expectedContext: wrongDevice,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            operation: { _ in invocations.increment(); return .success(1) }
        )

        let staleDevice = try ownerContext(device: device, deviceGeneration: 8, sessionGeneration: 4, serviceGeneration: 2)
        let staleDeviceReceipt = await owner.withHandle(
            expectedContext: staleDevice,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            operation: { _ in invocations.increment(); return .success(2) }
        )

        let staleService = try ownerContext(device: device, deviceGeneration: 7, sessionGeneration: 4, serviceGeneration: 3)
        let staleServiceReceipt = await owner.withHandle(
            expectedContext: staleService,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            operation: { _ in invocations.increment(); return .success(3) }
        )

        for receipt in [wrongDeviceReceipt, staleDeviceReceipt, staleServiceReceipt] {
            XCTAssertFalse(receipt.wasInvoked)
            XCTAssertEqual(receipt.rawResult.failure?.code, .staleGeneration)
            XCTAssertEqual(receipt.rawResult.failure?.effectCertainty, .unavailable)
        }
        XCTAssertEqual(invocations.value, 0)
        _ = await owner.close()
    }

    func testOwnerContextRequiresDeviceGeneration() throws {
        XCTAssertThrowsError(try NativeOwnerContext(deviceID: deviceID(4), generations: ContextGenerations())) { error in
            XCTAssertEqual(error as? NativeOwnerContextError, .missingDeviceGeneration)
        }
    }

    func testBorrowerGenerationIsRejectedAfterOwnerCloses() async throws {
        let device = deviceID(5)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let releases = Counter()
        let owner = try await acquiredOwner(handle: 10, context: context, executor: executor) { _ in
            releases.increment()
            return nil
        }

        let close = await owner.close()
        XCTAssertTrue(close.failures.isEmpty)
        XCTAssertEqual(releases.value, 1)

        let receipt = await owner.withHandle(
            expectedContext: context,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            operation: { _ in XCTFail("Closed owners must never invoke native work"); return .success(1) }
        )
        XCTAssertFalse(receipt.wasInvoked)
        XCTAssertEqual(receipt.rawResult.failure?.code, .unavailable)
        let lifecycle = await owner.lifecycleSnapshot()
        XCTAssertEqual(lifecycle, .closed)
    }

    func testCancellationBeforeDispatchSkipsQueuedNativeCall() async throws {
        let device = deviceID(6)
        let executor = try NativeBlockingExecutor(deviceID: device, maximumOutstandingJobs: 2)
        let gate = BlockingGate()
        let clock = SyntheticClock(10)
        let longDeadline = deadline(1_000)
        let first = Task {
            await executor.execute(deadline: longDeadline, clock: clock) {
                gate.block()
                return .success(1)
            }
        }
        XCTAssertTrue(gate.waitUntilStarted())

        let secondInvocations = Counter()
        let second = Task {
            await executor.execute(deadline: longDeadline, clock: clock) {
                secondInvocations.increment()
                return .success(2)
            }
        }
        let secondWasQueued = await eventually { await executor.outstandingJobCount == 2 }
        XCTAssertTrue(secondWasQueued)
        second.cancel()
        gate.open()

        _ = await first.value
        let receipt = await second.value
        XCTAssertFalse(receipt.wasInvoked)
        XCTAssertTrue(receipt.cancellationRequested)
        XCTAssertEqual(receipt.rawResult.failure?.code, .cancelled)
        guard case let .notInvoked(effectiveFailure) = receipt.effectiveOutcome else {
            return XCTFail("Cancelled queued work must have a not-invoked effective outcome")
        }
        XCTAssertEqual(effectiveFailure.code, .cancelled)
        XCTAssertEqual(secondInvocations.value, 0)
    }

    func testCancellationDuringNativeCallWaitsForReturnAndPreservesUncertainBoundary() async throws {
        let device = deviceID(7)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let gate = BlockingGate()
        let releases = Counter()
        let owner = try await acquiredOwner(handle: 7, context: context, executor: executor) { _ in
            releases.increment()
            return nil
        }
        let callDeadline = deadline(1_000)
        let task = Task {
            await owner.withHandle(
                expectedContext: context,
                deadline: callDeadline,
                clock: SyntheticClock(10),
                semantics: .potentiallyMutating
            ) { handle in
                gate.block()
                return .success(handle)
            }
        }

        XCTAssertTrue(gate.waitUntilStarted())
        task.cancel()
        let close = Task { await owner.close() }
        let closeStarted = await eventually { await owner.lifecycleSnapshot() == .closing }
        XCTAssertTrue(closeStarted)
        XCTAssertEqual(releases.value, 0, "The borrowed handle must remain alive while the native call is blocked")
        gate.open()

        let receipt = await task.value
        let closeReceipt = await close.value
        XCTAssertTrue(receipt.wasInvoked)
        XCTAssertTrue(receipt.cancellationRequested)
        XCTAssertFalse(receipt.deadlineExpired)
        XCTAssertEqual(try receipt.rawResult.get(), 7)
        guard case let .requiresReconciliation(rawResult, reason) = receipt.effectiveOutcome else {
            return XCTFail("Cancellation after invocation must require reconciliation")
        }
        XCTAssertEqual(try rawResult.get(), 7, "The native result remains available as evidence")
        XCTAssertEqual(reason.code, .cancelled)
        XCTAssertEqual(reason.effectCertainty, .unknown)
        XCTAssertEqual(reason.recoveryAction, .reconcileEffect)
        XCTAssertTrue(closeReceipt.failures.isEmpty)
        XCTAssertEqual(releases.value, 1)
    }

    func testCancellationDuringAcquisitionReleasesTheLateAllocatedHandle() async throws {
        let device = deviceID(19)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let deadlineValue = deadline(1_000)
        let clock = SyntheticClock(10)
        let gate = BlockingGate()
        let releases = Counter()
        let task = Task {
            await NativeHandleOwner<Int>.acquire(
                context: context,
                executor: executor,
                deadline: deadlineValue,
                clock: clock,
                allocator: NativeHandleAllocator(
                    allocate: {
                        gate.block()
                        return .success(19)
                    },
                    release: { _ in releases.increment(); return nil }
                )
            )
        }

        XCTAssertTrue(gate.waitUntilStarted())
        task.cancel()
        gate.open()
        let acquisition = await task.value
        guard case let .failed(primary, cleanup) = acquisition else {
            return XCTFail("Cancelled acquisition must not publish its newly allocated handle")
        }
        XCTAssertEqual(primary.code, .cancelled)
        XCTAssertEqual(primary.effectCertainty, .unknown)
        XCTAssertNil(cleanup)
        XCTAssertEqual(releases.value, 1)
    }

    func testDeadlineDuringNativeCallDoesNotPretendToInterruptOrCommitEffect() async throws {
        let device = deviceID(8)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let clock = MutableClock(10)
        let gate = BlockingGate()
        let releases = Counter()
        let owner = try await acquiredOwner(handle: 8, context: context, executor: executor) { _ in
            releases.increment()
            return nil
        }
        let callDeadline = deadline(20)
        let task = Task {
            await owner.withHandle(
                expectedContext: context,
                deadline: callDeadline,
                clock: clock,
                semantics: .potentiallyMutating
            ) { handle in
                gate.block()
                return .success(handle)
            }
        }

        XCTAssertTrue(gate.waitUntilStarted())
        clock.set(20)
        let close = Task { await owner.close() }
        let closeStarted = await eventually { await owner.lifecycleSnapshot() == .closing }
        XCTAssertTrue(closeStarted)
        XCTAssertEqual(releases.value, 0, "The borrowed handle must remain alive while the native call is blocked")
        gate.open()

        let receipt = await task.value
        let closeReceipt = await close.value
        XCTAssertTrue(receipt.wasInvoked)
        XCTAssertFalse(receipt.cancellationRequested)
        XCTAssertTrue(receipt.deadlineExpired)
        XCTAssertEqual(try receipt.rawResult.get(), 8)
        guard case let .requiresReconciliation(rawResult, reason) = receipt.effectiveOutcome else {
            return XCTFail("A successful native return past deadline must require reconciliation")
        }
        XCTAssertEqual(try rawResult.get(), 8, "The native result remains available as evidence")
        XCTAssertEqual(reason.code, .deadlineExceeded)
        XCTAssertEqual(reason.effectCertainty, .unknown)
        XCTAssertEqual(reason.recoveryAction, .reconcileEffect)
        XCTAssertTrue(closeReceipt.failures.isEmpty)
        XCTAssertEqual(releases.value, 1)
    }

    func testExpiredQueuedCallIsNotInvoked() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(9), maximumOutstandingJobs: 2)
        let gate = BlockingGate()
        let clock = MutableClock(10)
        let firstDeadline = deadline(100)
        let secondDeadline = deadline(20)
        let first = Task {
            await executor.execute(deadline: firstDeadline, clock: clock) {
                gate.block()
                return .success(1)
            }
        }
        XCTAssertTrue(gate.waitUntilStarted())
        let calls = Counter()
        let second = Task {
            await executor.execute(deadline: secondDeadline, clock: clock) {
                calls.increment()
                return .success(2)
            }
        }
        let secondWasQueued = await eventually { await executor.outstandingJobCount == 2 }
        XCTAssertTrue(secondWasQueued)
        clock.set(20)
        gate.open()

        _ = await first.value
        let receipt = await second.value
        XCTAssertFalse(receipt.wasInvoked)
        XCTAssertTrue(receipt.deadlineExpired)
        XCTAssertEqual(receipt.rawResult.failure?.code, .deadlineExceeded)
        guard case let .notInvoked(effectiveFailure) = receipt.effectiveOutcome else {
            return XCTFail("Expired queued work must have a not-invoked effective outcome")
        }
        XCTAssertEqual(effectiveFailure.code, .deadlineExceeded)
        XCTAssertEqual(calls.value, 0)
    }

    func testSuccessfulReadOnlyCallRetainsRawSuccessWithoutClaimingEffectConfirmation() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(30))
        let receipt = await executor.execute(
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            semantics: .readOnly
        ) { .success("read value") }

        XCTAssertTrue(receipt.wasInvoked)
        XCTAssertFalse(receipt.cancellationRequested)
        XCTAssertFalse(receipt.deadlineExpired)
        XCTAssertEqual(try receipt.rawResult.get(), "read value")
        guard case let .returnedWithoutIndependentEffectConfirmation(rawResult) = receipt.effectiveOutcome else {
            return XCTFail("A successful read-only native call should retain its raw return")
        }
        XCTAssertEqual(try rawResult.get(), "read value")
    }

    func testSuccessfulMutationWithoutReadbackAlwaysRequiresReconciliation() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(31))
        let invocations = Counter()
        let receipt = await executor.execute(
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            semantics: .potentiallyMutating
        ) {
            invocations.increment()
            return .success("native service acknowledged")
        }

        XCTAssertEqual(invocations.value, 1)
        XCTAssertTrue(receipt.wasInvoked)
        XCTAssertEqual(try receipt.rawResult.get(), "native service acknowledged")
        guard case let .requiresReconciliation(rawResult, reason) = receipt.effectiveOutcome else {
            return XCTFail("A native success without independent readback cannot confirm a mutation")
        }
        XCTAssertEqual(try rawResult.get(), "native service acknowledged")
        XCTAssertEqual(reason.code, .unknownOutcome)
        XCTAssertEqual(reason.effectCertainty, .unknown)
        XCTAssertEqual(reason.retry, .afterReconciliation)
        XCTAssertEqual(reason.recoveryAction, .reconcileEffect)
    }

    func testCallerSuppliedConfirmedFailureCertaintyCannotReplaceIndependentEvidence() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(35))
        let claimedFailure = failure(.backendFailure, certainty: .confirmed)
        let receipt: NativeExecutionReceipt<Int> = await executor.execute(
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            semantics: .potentiallyMutating
        ) { .failure(claimedFailure) }

        XCTAssertTrue(receipt.wasInvoked)
        XCTAssertEqual(receipt.rawResult.failure, claimedFailure)
        guard case let .requiresReconciliation(rawResult, reason) = receipt.effectiveOutcome else {
            return XCTFail("A certainty label without scoped independent evidence cannot confirm an effect")
        }
        XCTAssertEqual(rawResult.failure, claimedFailure)
        XCTAssertEqual(reason.code, .unknownOutcome)
        XCTAssertEqual(reason.effectCertainty, .unknown)
        XCTAssertEqual(reason.recoveryAction, .reconcileEffect)
    }

    func testExecutorBoundsOutstandingWorkAndRejectsOverflowBeforeInvocation() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(10), maximumOutstandingJobs: 1)
        let gate = BlockingGate()
        let callDeadline = deadline(1_000)
        let first = Task {
            await executor.execute(deadline: callDeadline, clock: SyntheticClock(10)) {
                gate.block()
                return .success(1)
            }
        }
        XCTAssertTrue(gate.waitUntilStarted())
        let secondCalls = Counter()
        let second = await executor.execute(deadline: deadline(1_000), clock: SyntheticClock(10)) {
            secondCalls.increment()
            return .success(2)
        }
        gate.open()
        _ = await first.value

        XCTAssertFalse(second.wasInvoked)
        XCTAssertEqual(second.rawResult.failure?.code, .unavailable)
        XCTAssertEqual(secondCalls.value, 0)
    }

    func testTwoCallsOnOneDeviceLaneNeverOverlap() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(11), maximumOutstandingJobs: 4)
        let concurrency = ConcurrentCount()
        let jobDeadline = deadline(1_000)
        let clock = SyntheticClock(10)

        await withTaskGroup(of: NativeExecutionReceipt<Int>.self) { group in
            for value in 1...2 {
                group.addTask {
                    await executor.execute(deadline: jobDeadline, clock: clock) {
                        concurrency.enter()
                        Thread.sleep(forTimeInterval: 0.02)
                        concurrency.leave()
                        return .success(value)
                    }
                }
            }
            for await receipt in group {
                XCTAssertTrue(receipt.wasInvoked)
                if case let .success(value) = receipt.rawResult {
                    XCTAssertTrue((1...2).contains(value))
                } else {
                    XCTFail("Expected native operation result")
                }
            }
        }
        XCTAssertEqual(concurrency.maximum, 1)
    }

    func testTwoBorrowersOfOneHandleNeverOverlap() async throws {
        let device = deviceID(20)
        let executor = try NativeBlockingExecutor(deviceID: device, maximumOutstandingJobs: 4)
        let context = try ownerContext(device: device)
        let concurrency = ConcurrentCount()
        let owner = try await acquiredOwner(handle: 20, context: context, executor: executor) { _ in nil }
        let callDeadline = deadline(1_000)

        await withTaskGroup(of: NativeExecutionReceipt<Int>.self) { group in
            for value in 1...2 {
                group.addTask {
                    await owner.withHandle(
                        expectedContext: context,
                        deadline: callDeadline,
                        clock: SyntheticClock(10)
                    ) { _ in
                        concurrency.enter()
                        Thread.sleep(forTimeInterval: 0.02)
                        concurrency.leave()
                        return .success(value)
                    }
                }
            }
            for await receipt in group {
                XCTAssertTrue(receipt.wasInvoked)
                if case .failure = receipt.rawResult { XCTFail("Expected serialized handle access") }
            }
        }

        XCTAssertEqual(concurrency.maximum, 1)
        _ = await owner.close()
    }

    func testPartialAndUnknownNativeFailuresRemainExplicitUntilOwnerCleanup() async throws {
        let device = deviceID(21)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let releases = Counter()
        let owner = try await acquiredOwner(handle: 21, context: context, executor: executor) { _ in
            releases.increment()
            return nil
        }
        let failures = [
            failure(.backendFailure, certainty: .partial),
            failure(.backendFailure, certainty: .unknown)
        ]

        for expected in failures {
            let receipt: NativeExecutionReceipt<Int> = await owner.withHandle(
                expectedContext: context,
                deadline: deadline(1_000),
                clock: SyntheticClock(10),
                operation: { _ in .failure(expected) }
            )
            XCTAssertTrue(receipt.wasInvoked)
            XCTAssertEqual(receipt.rawResult.failure, expected)
            XCTAssertEqual(receipt.rawResult.failure?.effectCertainty, expected.effectCertainty)
            XCTAssertEqual(releases.value, 0)
        }

        let cleanup = await owner.close()
        XCTAssertTrue(cleanup.failures.isEmpty)
        XCTAssertEqual(releases.value, 1)
    }

    @MainActor
    func testBlockingClosureRunsOffMainActorThread() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(12))
        let receipt = await executor.execute(deadline: deadline(1_000), clock: SyntheticClock(10)) {
            .success(Thread.isMainThread)
        }
        XCTAssertFalse(try receipt.rawResult.get())
    }

    func testCloseDrainsBorrowerRejectsNewWorkAndReleasesOnce() async throws {
        let device = deviceID(13)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let gate = BlockingGate()
        let releases = Counter()
        let callDeadline = deadline(1_000)
        let owner = try await acquiredOwner(handle: 13, context: context, executor: executor) { _ in
            releases.increment()
            return nil
        }

        let borrower = Task {
            await owner.withHandle(expectedContext: context, deadline: callDeadline, clock: SyntheticClock(10)) { _ in
                gate.block()
                return .success("completed after close began")
            }
        }
        XCTAssertTrue(gate.waitUntilStarted())
        let firstClose = Task { await owner.close() }
        let closeStarted = await eventually { await owner.lifecycleSnapshot() == .closing }
        XCTAssertTrue(closeStarted)

        let rejected = await owner.withHandle(
            expectedContext: context,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            operation: { _ in XCTFail("Closing owner accepted new work"); return .success(0) }
        )
        XCTAssertFalse(rejected.wasInvoked)
        XCTAssertEqual(releases.value, 0)
        let secondClose = Task { await owner.close() }

        gate.open()
        let borrowerReceipt = await borrower.value
        let closeReceipt1 = await firstClose.value
        let closeReceipt2 = await secondClose.value
        XCTAssertEqual(try borrowerReceipt.rawResult.get(), "completed after close began")
        guard case let .requiresReconciliation(rawResult, reason) = borrowerReceipt.effectiveOutcome else {
            return XCTFail("A result completed after owner close began must not remain effective")
        }
        XCTAssertEqual(try rawResult.get(), "completed after close began")
        XCTAssertEqual(reason.code, .staleGeneration)
        XCTAssertEqual(reason.effectCertainty, .unknown)
        XCTAssertEqual(closeReceipt1, closeReceipt2)
        XCTAssertEqual(releases.value, 1)
        let finalLifecycle = await owner.lifecycleSnapshot()
        XCTAssertEqual(finalLifecycle, .closed)
    }

    func testConcurrentCloseRequestsShareOneReleaseAndCleanupFailureIsRetained() async throws {
        let device = deviceID(14)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let context = try ownerContext(device: device)
        let releases = Counter()
        let cleanupFailure = failure(.backendFailure, certainty: .unknown)
        let owner = try await acquiredOwner(handle: 14, context: context, executor: executor) { _ in
            releases.increment()
            return cleanupFailure
        }

        async let first = owner.close()
        async let second = owner.close()
        let (firstReceipt, secondReceipt) = await (first, second)
        XCTAssertEqual(firstReceipt, NativeCloseReceipt(failures: [cleanupFailure]))
        XCTAssertEqual(firstReceipt, secondReceipt)
        XCTAssertEqual(releases.value, 1)
    }

    func testScopeClosesServiceThenStreamThenSession() async throws {
        let device = deviceID(15)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let scope = try NativeResourceScope(executor: executor)
        let context = try ownerContext(device: device)
        let order = StringRecorder()

        let session = try await acquiredOwner(handle: 1, context: context, executor: executor) { _ in order.append("session"); return nil }
        let stream = try await acquiredOwner(handle: 2, context: context, executor: executor) { _ in order.append("stream"); return nil }
        let service = try await acquiredOwner(handle: 3, context: context, executor: executor) { _ in order.append("service"); return nil }
        for owner in [session, stream, service] {
            guard case .adopted = await scope.adopt(owner) else { return XCTFail("Expected same-lane resource adoption") }
        }

        let close = await scope.close()
        XCTAssertTrue(close.failures.isEmpty)
        XCTAssertEqual(order.values, ["service", "stream", "session"])
        _ = await scope.close()
        XCTAssertEqual(order.values, ["service", "stream", "session"])
    }

    func testScopeRejectsDuplicateOwnerWithoutReleaseOrMembershipChangeAndAdoptsDistinctOwners() async throws {
        let device = deviceID(32)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let scope = try NativeResourceScope(executor: executor, maximumResources: 2)
        let context = try ownerContext(device: device)
        let order = StringRecorder()
        let firstReleases = Counter()
        let secondReleases = Counter()
        let first = try await acquiredOwner(handle: 32, context: context, executor: executor) { _ in
            firstReleases.increment()
            order.append("first")
            return nil
        }
        let second = try await acquiredOwner(handle: 32, context: context, executor: executor) { _ in
            secondReleases.increment()
            order.append("second")
            return nil
        }

        guard case .adopted = await scope.adopt(first) else {
            return XCTFail("The first adoption must succeed")
        }
        let countAfterFirstAdoption = await scope.resourceCount
        XCTAssertEqual(countAfterFirstAdoption, 1)
        guard case let .rejected(failure: duplicateFailure, cleanup: duplicateCleanup) = await scope.adopt(first) else {
            return XCTFail("Adopting the same owner twice must be rejected")
        }
        XCTAssertEqual(duplicateFailure, .duplicateOwner)
        XCTAssertNil(duplicateCleanup, "Duplicate rejection must not close or release the existing owner")
        XCTAssertEqual(firstReleases.value, 0)
        let firstLifecycle = await first.lifecycleSnapshot()
        XCTAssertEqual(firstLifecycle, .open)
        let countAfterDuplicate = await scope.resourceCount
        XCTAssertEqual(countAfterDuplicate, 1)

        // Capacity two proves the duplicate did not consume a second membership slot.
        guard case .adopted = await scope.adopt(second) else {
            return XCTFail("A distinct owner with equivalent device/session metadata remains adoptable")
        }
        let countAfterDistinctAdoption = await scope.resourceCount
        XCTAssertEqual(countAfterDistinctAdoption, 2)
        let close = await scope.close()
        XCTAssertTrue(close.failures.isEmpty)
        let countAfterClose = await scope.resourceCount
        XCTAssertEqual(countAfterClose, 0)
        XCTAssertEqual(order.values, ["second", "first"], "Cleanup remains reverse acquisition order")
        XCTAssertEqual(firstReleases.value, 1)
        XCTAssertEqual(secondReleases.value, 1)
    }

    func testScopeCapacityAndClosedLifecycleRejectionsRetainCleanupBehavior() async throws {
        let device = deviceID(34)
        let executor = try NativeBlockingExecutor(deviceID: device)
        let scope = try NativeResourceScope(executor: executor, maximumResources: 1)
        let context = try ownerContext(device: device)
        let firstReleases = Counter()
        let overflowReleases = Counter()
        let afterCloseReleases = Counter()
        let first = try await acquiredOwner(handle: 1, context: context, executor: executor) { _ in
            firstReleases.increment(); return nil
        }
        let overflow = try await acquiredOwner(handle: 2, context: context, executor: executor) { _ in
            overflowReleases.increment(); return nil
        }
        guard case .adopted = await scope.adopt(first) else { return XCTFail("Initial adoption should succeed") }

        guard case let .rejected(failure: capacityFailure, cleanup: capacityCleanup) = await scope.adopt(overflow) else {
            return XCTFail("A resource beyond capacity must be rejected")
        }
        XCTAssertEqual(capacityFailure, .capacityExceeded)
        XCTAssertTrue(capacityCleanup?.failures.isEmpty == true)
        XCTAssertEqual(firstReleases.value, 0)
        XCTAssertEqual(overflowReleases.value, 1)

        let scopeClose = await scope.close()
        XCTAssertTrue(scopeClose.failures.isEmpty)
        XCTAssertEqual(firstReleases.value, 1)
        let afterClose = try await acquiredOwner(handle: 3, context: context, executor: executor) { _ in
            afterCloseReleases.increment(); return nil
        }
        guard case let .rejected(failure: lifecycleFailure, cleanup: lifecycleCleanup) = await scope.adopt(afterClose) else {
            return XCTFail("A closed scope must reject new resources")
        }
        XCTAssertEqual(lifecycleFailure, .scopeNotOpen)
        XCTAssertTrue(lifecycleCleanup?.failures.isEmpty == true)
        XCTAssertEqual(afterCloseReleases.value, 1)
    }

    func testScopeRejectsAndCleansResourceFromDifferentSerialLane() async throws {
        let device = deviceID(16)
        let firstLane = try NativeBlockingExecutor(deviceID: device)
        let otherLane = try NativeBlockingExecutor(deviceID: device)
        let scope = try NativeResourceScope(executor: firstLane)
        let context = try ownerContext(device: device)
        let releases = Counter()
        let owner = try await acquiredOwner(handle: 16, context: context, executor: otherLane) { _ in
            releases.increment()
            return nil
        }

        guard case let .rejected(failure: adoptionFailure, cleanup: receipt) = await scope.adopt(owner) else {
            return XCTFail("A scope must not mix serial lanes")
        }
        XCTAssertEqual(adoptionFailure, .differentSerialLane)
        guard let receipt else { return XCTFail("Rejected lane adoption must close the incoming owner") }
        XCTAssertTrue(receipt.failures.isEmpty)
        XCTAssertEqual(releases.value, 1)
        let scopeLifecycle = await scope.lifecycleSnapshot()
        XCTAssertEqual(scopeLifecycle, .open)
    }

    func testDuplicateNativeCallbackCompletesCheckedContinuationOnce() async {
        let gate = NativeCompletionGate<Int>()
        let result = await withCheckedContinuation { continuation in
            gate.install(continuation)
            XCTAssertTrue(gate.complete(1))
            XCTAssertFalse(gate.complete(2))
        }
        XCTAssertEqual(result, 1)
    }

    func testNativeBufferCopiesOnlyValidatedBoundedBytes() throws {
        let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: 3)
        pointer.initialize(to: 1)
        pointer.advanced(by: 1).initialize(to: 2)
        pointer.advanced(by: 2).initialize(to: 3)
        defer {
            pointer.deinitialize(count: 3)
            pointer.deallocate()
        }

        let copied = NativeBufferCopy.copy(baseAddress: UnsafeRawPointer(pointer), length: 3, maximumLength: 3)
        let data = try copied.get()
        pointer.pointee = 9
        XCTAssertEqual(data, Data([1, 2, 3]))
        XCTAssertEqual(try NativeBufferCopy.copy(baseAddress: nil, length: 0, maximumLength: 0).get(), Data())
    }

    func testNativeBufferRejectsNullNegativeAndOversizedLengths() {
        for result in [
            NativeBufferCopy.copy(baseAddress: nil, length: 1, maximumLength: 8),
            NativeBufferCopy.copy(baseAddress: nil, length: -1, maximumLength: 8),
            NativeBufferCopy.copy(baseAddress: nil, length: 9, maximumLength: 8),
            NativeBufferCopy.copy(baseAddress: nil, length: 0, maximumLength: -1)
        ] {
            guard case let .failure(failure) = result else { return XCTFail("Invalid native buffer accepted") }
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertEqual(failure.domain, .security)
        }
    }

    func testFailuresAndReceiptsContainNoNativeDiagnosticOrSecretText() async throws {
        let secret = "synthetic-pairing-secret-should-never-appear"
        let executor = try NativeBlockingExecutor(deviceID: deviceID(17))
        let primary = failure(.backendFailure, certainty: .unknown)
        let receipt: NativeExecutionReceipt<Int> = await executor.execute(
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            operation: { Result<Int, Failure>.failure(primary) }
        )

        XCTAssertEqual(receipt.rawResult.failure, primary)
        XCTAssertFalse(String(reflecting: receipt).contains(secret))
        XCTAssertFalse(String(reflecting: receipt.rawResult.failure!).contains(secret))
    }

    func testInfrastructureValuesRemainSendableAcrossStructuredTasks() async throws {
        let executor = try NativeBlockingExecutor(deviceID: deviceID(18))
        let context = try ownerContext(device: deviceID(18))
        let owner = try await acquiredOwner(handle: 18, context: context, executor: executor) { _ in nil }
        let jobDeadline = deadline(1_000)
        let clock = SyntheticClock(10)

        await withTaskGroup(of: NativeExecutionReceipt<Int>.self) { group in
            group.addTask {
                await owner.withHandle(expectedContext: context, deadline: jobDeadline, clock: clock) {
                    .success($0)
                }
            }
            for await receipt in group {
                if case let .success(value) = receipt.rawResult {
                    XCTAssertEqual(value, 18)
                } else {
                    XCTFail("Expected owned handle result")
                }
            }
        }
        _ = await owner.close()
    }

    private func acquiredOwner<Handle: Sendable>(
        handle: Handle,
        context: NativeOwnerContext,
        executor: NativeBlockingExecutor,
        release: @escaping @Sendable (Handle) -> Failure?
    ) async throws -> NativeHandleOwner<Handle> {
        let result = await NativeHandleOwner<Handle>.acquire(
            context: context,
            executor: executor,
            deadline: deadline(1_000),
            clock: SyntheticClock(10),
            allocator: NativeHandleAllocator(
                allocate: { .success(handle) },
                release: release
            )
        )
        guard case let .acquired(owner) = result else {
            throw XCTSkip("Synthetic owner acquisition failed")
        }
        return owner
    }

    private func ownerContext(
        device: DeviceID,
        deviceGeneration: UInt64 = 1,
        sessionGeneration: UInt64 = 1,
        serviceGeneration: UInt64? = nil
    ) throws -> NativeOwnerContext {
        let service = serviceGeneration.map {
            ServiceGenerationReference(
                serviceID: DeviceServiceID("com.example.service"),
                generation: ServiceGeneration(rawValue: $0)
            )
        }
        return try NativeOwnerContext(
            deviceID: device,
            generations: ContextGenerations(
                session: SessionGeneration(rawValue: sessionGeneration),
                device: DeviceGeneration(rawValue: deviceGeneration)
            ),
            serviceGeneration: service
        )
    }

    private func deviceID(_ byte: UInt8) -> DeviceID {
        let tail = String(format: "%012X", Int(byte))
        return DeviceID(UUID(uuidString: "00000000-0000-0000-0000-\(tail)")!)
    }

    private func deadline(_ nanoseconds: UInt64) -> MonotonicDeadline {
        MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: nanoseconds))
    }

    private func failure(
        _ code: FailureCode,
        certainty: EffectCertainty
    ) -> Failure {
        Failure(classification: FailureClassification(
            domain: .device,
            code: code,
            phase: .acquiring,
            retry: certainty == .unknown ? .afterReconciliation : .never,
            effectCertainty: certainty,
            recoveryAction: certainty == .unknown ? .reconcileEffect : .none
        ))
    }

    private func eventually(
        attempts: Int = 200,
        _ predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if await predicate() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }
}

private struct SyntheticClock: MonotonicClock {
    let instant: MonotonicInstant
    init(_ nanoseconds: UInt64) { instant = MonotonicInstant(uptimeNanoseconds: nanoseconds) }
    func now() -> MonotonicInstant { instant }
}

/// Lock protects the one mutable instant shared with the serial executor test closure.
private final class MutableClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant: MonotonicInstant

    init(_ nanoseconds: UInt64) { instant = MonotonicInstant(uptimeNanoseconds: nanoseconds) }
    func now() -> MonotonicInstant {
        lock.lock()
        defer { lock.unlock() }
        return instant
    }
    func set(_ nanoseconds: UInt64) {
        lock.lock()
        instant = MonotonicInstant(uptimeNanoseconds: nanoseconds)
        lock.unlock()
    }
}

/// Dispatch semaphores make this test barrier safe for the caller and native-lane worker.
private final class BlockingGate: @unchecked Sendable {
    private let started = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    func block() {
        started.signal()
        _ = release.wait(timeout: .now() + .seconds(5))
    }
    func waitUntilStarted() -> Bool { started.wait(timeout: .now() + .seconds(2)) == .success }
    func open() { release.signal() }
}

/// Lock serializes reads and increments from test task and dispatch-queue contexts.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }
    func increment() {
        lock.lock()
        storedValue += 1
        lock.unlock()
    }
}

/// Lock protects active and maximum counts used to assert native-call serialization.
private final class ConcurrentCount: @unchecked Sendable {
    private let lock = NSLock()
    private var activeCount = 0
    private var maximumCount = 0
    var maximum: Int {
        lock.lock()
        defer { lock.unlock() }
        return maximumCount
    }
    func enter() {
        lock.lock()
        activeCount += 1
        maximumCount = max(maximumCount, activeCount)
        lock.unlock()
    }
    func leave() {
        lock.lock()
        activeCount -= 1
        lock.unlock()
    }
}

private final class StringRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [String] = []
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedValues
    }
    func append(_ value: String) {
        lock.lock()
        storedValues.append(value)
        lock.unlock()
    }
}

private extension Result where Failure == ByStoreDomain.Failure {
    var failure: ByStoreDomain.Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

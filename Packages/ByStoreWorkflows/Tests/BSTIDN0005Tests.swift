import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreWorkflows

final class BSTIDN0005Tests: XCTestCase {
    func testCompletePagedDiscoveryKeepsPublicOnlyCertificatesAndExactOwnerAssociationsSeparate() async throws {
        let fixture = try DiscoveryFixture()
        let matchingIdentity = try fixture.identityReport(
            id: IdentityID(rawValue: fixture.id(20)),
            revision: 3,
            digest: try fixture.digest(0x31),
            fingerprint: try fixture.digest(0x41),
            remoteSerial: "REMOTE-SERIAL-ONE",
            lifecycle: .retainedLocalOnly
        )
        let owner = try DiscoveryIdentityFake(reports: [matchingIdentity], inventoryRevision: 7)
        let first = try fixture.portalCertificate(
            resourceID: "REMOTE-SERIAL-ONE",
            digest: try fixture.digest(0x31),
            fingerprint: try fixture.digest(0x41)
        )
        let publicOnly = try fixture.portalCertificate(
            resourceID: "PUBLIC-ONLY-CERTIFICATE",
            digest: nil,
            fingerprint: nil
        )
        let firstPage = try fixture.portalPage(
            [first], offset: 0, nextOffset: 1, revision: 11
        )
        let secondPage = try fixture.portalPage(
            [publicOnly], offset: 1, nextOffset: nil, revision: 11
        )
        let portal = DiscoveryPortalFake(snapshots: [0: firstPage, 1: secondPage])
        let service = fixture.service(portal: portal, identities: owner)

        let result = try await service.discover(fixture.request(pageSize: 1, runningSerial: "REMOTE-SERIAL-ONE"))

        XCTAssertEqual(result.portalPageCount, 2)
        XCTAssertEqual(result.portalSnapshotRevision.rawValue, 11)
        XCTAssertEqual(result.identityInventoryAttestation.scannedCount, 1)
        XCTAssertEqual(result.certificates.count, 2)
        XCTAssertEqual(result.identities.count, 1)
        let matchedCertificate = try XCTUnwrap(result.certificates.first {
            $0.portalCertificate.key.resourceID.rawValue == "REMOTE-SERIAL-ONE"
        })
        let publicOnlyCertificate = try XCTUnwrap(result.certificates.first {
            $0.portalCertificate.key.resourceID.rawValue == "PUBLIC-ONLY-CERTIFICATE"
        })
        XCTAssertEqual(matchedCertificate.exactIdentityIDs, [matchingIdentity.identityID])
        XCTAssertEqual(matchedCertificate.remoteSerialIdentityIDs, [matchingIdentity.identityID])
        XCTAssertTrue(matchedCertificate.matchesRunningApplicationSerialHint)
        XCTAssertEqual(result.identities[0].lifecycleStatus, .retainedLocalOnly)
        XCTAssertEqual(result.identities[0].exactPortalCertificateKeys, [first.key])
        XCTAssertTrue(result.identities[0].matchesRunningApplicationSerialHint)
        XCTAssertTrue(publicOnlyCertificate.exactIdentityIDs.isEmpty)
        XCTAssertTrue(publicOnlyCertificate.remoteSerialIdentityIDs.isEmpty)
        XCTAssertFalse(publicOnlyCertificate.matchesRunningApplicationSerialHint)
        let portalCalls = await portal.readCount()
        let identityInspections = await owner.inspectCount()
        XCTAssertEqual(portalCalls, 2)
        XCTAssertEqual(identityInspections, 1)
    }

    func testEmptyPortalAndIdentityInventoriesProduceCompleteEmptySnapshot() async throws {
        let fixture = try DiscoveryFixture()
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)

        let result = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request())

        XCTAssertTrue(result.certificates.isEmpty)
        XCTAssertTrue(result.identities.isEmpty)
        XCTAssertEqual(result.identityInventoryAttestation.scannedCount, 0)
    }

    func testIdenticalDuplicatePortalObservationAcrossPagesIsDeterministicallyDeduplicated() async throws {
        let fixture = try DiscoveryFixture()
        let certificate = try fixture.portalCertificate(
            resourceID: "DUPLICATE-REMOTE-ID",
            digest: try fixture.digest(0x51),
            fingerprint: try fixture.digest(0x61)
        )
        let first = try fixture.portalPage([certificate], offset: 0, nextOffset: 1, revision: 4)
        let second = try fixture.portalPage([certificate], offset: 1, nextOffset: nil, revision: 4)
        let portal = DiscoveryPortalFake(snapshots: [0: first, 1: second])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)

        let result = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request(pageSize: 1))

        XCTAssertEqual(result.portalPageCount, 2)
        XCTAssertEqual(result.certificates.map(\.portalCertificate.key), [certificate.key])
    }

    func testConflictingDuplicatePortalObservationRejectsWholeSnapshot() async throws {
        let fixture = try DiscoveryFixture()
        let key = try fixture.portalKey("DUPLICATE-CONFLICT")
        let firstCertificate = try fixture.portalCertificate(
            key: key, digest: try fixture.digest(0x71), fingerprint: try fixture.digest(0x72), status: .active
        )
        let conflictingCertificate = try fixture.portalCertificate(
            key: key, digest: try fixture.digest(0x71), fingerprint: try fixture.digest(0x72), status: .revoked
        )
        let first = try fixture.portalPage([firstCertificate], offset: 0, nextOffset: 1, revision: 8)
        let second = try fixture.portalPage([conflictingCertificate], offset: 1, nextOffset: nil, revision: 8)
        let portal = DiscoveryPortalFake(snapshots: [0: first, 1: second])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request(pageSize: 1))
            XCTFail("Conflicting observations for one Portal resource must fail closed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
    }

    func testPortalRevisionChangeBetweenPagesIsRejectedAsStale() async throws {
        let fixture = try DiscoveryFixture()
        let firstCertificate = try fixture.portalCertificate(resourceID: "PAGE-ONE", digest: nil, fingerprint: nil)
        let secondCertificate = try fixture.portalCertificate(resourceID: "PAGE-TWO", digest: nil, fingerprint: nil)
        let first = try fixture.portalPage([firstCertificate], offset: 0, nextOffset: 1, revision: 8)
        let second = try fixture.portalPage([secondCertificate], offset: 1, nextOffset: nil, revision: 9)
        let portal = DiscoveryPortalFake(snapshots: [0: first, 1: second])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request(pageSize: 1))
            XCTFail("Pages from different Portal snapshot revisions must not be combined.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testIncompleteIdentityInventoryDoesNotReturnPartialPortalResults() async throws {
        let fixture = try DiscoveryFixture()
        let certificate = try fixture.portalCertificate(resourceID: "PARTIAL", digest: nil, fingerprint: nil)
        let portalPage = try fixture.portalPage([certificate], offset: 0, nextOffset: nil, revision: 3)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1, incompleteIssue: .partial)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("An incomplete M06 inventory must not be published as a complete discovery result.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
    }

    func testStaleExactIdentityInspectionPreservesFailureAndReturnsNoSnapshot() async throws {
        let fixture = try DiscoveryFixture()
        let report = try fixture.identityReport(
            id: IdentityID(rawValue: fixture.id(23)), revision: 2,
            digest: try fixture.digest(0x23), fingerprint: try fixture.digest(0x24)
        )
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(reports: [report], inventoryRevision: 2, staleOnInspect: true)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("M06 exact-reference revalidation must reject a stale identity revision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testInventoryInsertionDuringInspectionIsRejectedBeforePublishing() async throws {
        let fixture = try DiscoveryFixture()
        let original = try fixture.identityReport(
            id: IdentityID(rawValue: discoveryID(230)), revision: 1,
            digest: try fixture.digest(0x23), fingerprint: try fixture.digest(0x24)
        )
        let inserted = try fixture.identityReport(
            id: IdentityID(rawValue: discoveryID(231)), revision: 1,
            digest: try fixture.digest(0x25), fingerprint: try fixture.digest(0x26)
        )
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: [original], inventoryRevision: 2, insertAfterInspect: inserted
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("A membership change after exact inspection must invalidate the complete inventory observation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let inspections = await owner.inspectCount()
        let enumerations = await owner.enumerateCount()
        XCTAssertEqual(inspections, 1)
        XCTAssertEqual(enumerations, 2)
    }

    func testInventoryRemovalDuringInspectionIsRejectedBeforePublishing() async throws {
        let fixture = try DiscoveryFixture()
        let original = try fixture.identityReport(
            id: IdentityID(rawValue: discoveryID(232)), revision: 1,
            digest: try fixture.digest(0x27), fingerprint: try fixture.digest(0x28)
        )
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: [original], inventoryRevision: 2, removeAfterInspect: original.identityID
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("Removing an inventoried identity during inspection must invalidate the observation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let inspections = await owner.inspectCount()
        let enumerations = await owner.enumerateCount()
        XCTAssertEqual(inspections, 1)
        XCTAssertEqual(enumerations, 2)
    }

    func testPortalPageLimitAcceptsTheExactBoundary() async throws {
        let fixture = try DiscoveryFixture()
        let limit = CertificateDiscovery.maximumPageReads
        var pages: [UInt32: PortalSnapshot] = [:]
        for offset in 0..<limit {
            let certificate = try fixture.portalCertificate(
                resourceID: "PORTAL-LIMIT-\(offset)", digest: nil, fingerprint: nil
            )
            pages[UInt32(offset)] = try fixture.portalPage(
                [certificate], offset: UInt32(offset),
                nextOffset: offset + 1 < limit ? UInt32(offset + 1) : nil,
                revision: 12
            )
        }
        let portal = DiscoveryPortalFake(snapshots: pages)
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)

        let result = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request())

        XCTAssertEqual(result.portalPageCount, UInt32(limit))
        XCTAssertEqual(result.certificates.count, limit)
        let portalCalls = await portal.readCount()
        XCTAssertEqual(portalCalls, limit)
    }

    func testPortalPaginationOverLimitFailsWithoutPublishingPartialResults() async throws {
        let fixture = try DiscoveryFixture()
        let limit = CertificateDiscovery.maximumPageReads
        var pages: [UInt32: PortalSnapshot] = [:]
        for offset in 0...limit {
            let certificate = try fixture.portalCertificate(
                resourceID: "PORTAL-OVER-LIMIT-\(offset)", digest: nil, fingerprint: nil
            )
            pages[UInt32(offset)] = try fixture.portalPage(
                [certificate], offset: UInt32(offset), nextOffset: UInt32(offset + 1), revision: 13
            )
        }
        let portal = DiscoveryPortalFake(snapshots: pages)
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("A page beyond the execution budget cannot be reported as a complete snapshot.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let portalCalls = await portal.readCount()
        let inventoryCalls = await owner.enumerateCount()
        XCTAssertEqual(portalCalls, limit)
        XCTAssertEqual(inventoryCalls, 0)
    }

    func testM06InventoryPageLimitAcceptsTheExactBoundary() async throws {
        let fixture = try DiscoveryFixture()
        let identityCount = CertificateDiscovery.maximumPageReads
        let reports = try fixture.identityReports(count: identityCount)
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 14)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: reports, inventoryRevision: 3, pageSize: 1
        )

        let result = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request())

        XCTAssertEqual(result.identities.count, identityCount)
        XCTAssertEqual(result.identityInventoryAttestation.scannedCount, UInt64(identityCount))
        let enumerations = await owner.enumerateCount()
        XCTAssertEqual(enumerations, identityCount + 1)
    }

    func testM06InventoryPaginationOverLimitFailsBeforeInspectingOrPublishing() async throws {
        let fixture = try DiscoveryFixture()
        let limit = CertificateDiscovery.maximumPageReads
        let reports = try fixture.identityReports(count: limit + 1)
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 15)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: reports, inventoryRevision: 3, pageSize: 1
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("An M06 continuation beyond the execution budget must remain incomplete.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let enumerations = await owner.enumerateCount()
        let inspections = await owner.inspectCount()
        XCTAssertEqual(enumerations, limit)
        XCTAssertEqual(inspections, 0)
    }

    func testM06RevisionDivergenceBetweenInventoryPagesIsRejected() async throws {
        let fixture = try DiscoveryFixture()
        let reports = try fixture.identityReports(count: 2)
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 16)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: reports, inventoryRevision: 4, pageSize: 1, changeRevisionAfterPage: 1
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("Pages from different M06 inventory revisions must not be combined.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let enumerations = await owner.enumerateCount()
        let inspections = await owner.inspectCount()
        XCTAssertEqual(enumerations, 2)
        XCTAssertEqual(inspections, 0)
    }

    func testCancellationAfterFinalInventoryRevalidationDoesNotPublishResult() async throws {
        let fixture = try DiscoveryFixture()
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 16)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: [], inventoryRevision: 4, cancelAfterEnumeration: 2
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("Cancellation after the authoritative final inventory read must block publication.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let enumerations = await owner.enumerateCount()
        XCTAssertEqual(enumerations, 2)
    }

    func testDeadlineAfterFinalInventoryRevalidationDoesNotPublishResult() async throws {
        let clock = DiscoveryClock()
        let fixture = try DiscoveryFixture(clock: clock)
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 16)
        ])
        let owner = try DiscoveryIdentityFake(
            reports: [], inventoryRevision: 4,
            clock: clock,
            expireAfterEnumeration: 2
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("An expired deadline after the final inventory read must block publication.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let enumerations = await owner.enumerateCount()
        XCTAssertEqual(enumerations, 2)
    }

    func testCancellationDuringCorrelationProcessingStopsAtCheckpoint() async throws {
        let clock = DiscoveryClock(cancelAtCall: 12)
        let fixture = try DiscoveryFixture(clock: clock)
        let report = try fixture.identityReport(
            id: IdentityID(rawValue: discoveryID(233)), revision: 1,
            digest: try fixture.digest(0x29), fingerprint: try fixture.digest(0x2A)
        )
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 16)
        ])
        let owner = try DiscoveryIdentityFake(reports: [report], inventoryRevision: 4)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("Cancellation at the correlation checkpoint must stop discovery before publication.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let enumerations = await owner.enumerateCount()
        let inspections = await owner.inspectCount()
        XCTAssertEqual(clock.callCount(), 12)
        XCTAssertEqual(enumerations, 1)
        XCTAssertEqual(inspections, 1)
    }

    func testDeadlineExpiringAtFinalPublicationCheckDoesNotReturnSnapshot() async throws {
        let clock = DiscoveryClock(expireAtCall: 17)
        let fixture = try DiscoveryFixture(clock: clock)
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 16)
        ])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 4)

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("The final pre-publication deadline check must reject an expired result.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        XCTAssertEqual(clock.callCount(), 17)
        let enumerations = await owner.enumerateCount()
        XCTAssertEqual(enumerations, 2)
    }

    func testAmbiguousExactCertificateCorrelationPreservesEveryIdentity() async throws {
        let fixture = try DiscoveryFixture()
        let digest = try fixture.digest(0x37)
        let fingerprint = try fixture.digest(0x38)
        let first = try fixture.identityReport(
            id: IdentityID(rawValue: discoveryID(240)), revision: 1,
            digest: digest, fingerprint: fingerprint
        )
        let second = try fixture.identityReport(
            id: IdentityID(rawValue: discoveryID(241)), revision: 2,
            digest: digest, fingerprint: fingerprint
        )
        let certificate = try fixture.portalCertificate(
            resourceID: "AMBIGUOUS-EXACT-MATCH", digest: digest, fingerprint: fingerprint
        )
        let portal = DiscoveryPortalFake(snapshots: [
            0: try fixture.portalPage([certificate], offset: 0, nextOffset: nil, revision: 17)
        ])
        let owner = try DiscoveryIdentityFake(reports: [first, second], inventoryRevision: 5)

        let result = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request())

        XCTAssertEqual(result.certificates[0].exactIdentityIDs, [first.identityID, second.identityID].sorted {
            $0.rawValue.uuidString < $1.rawValue.uuidString
        })
        XCTAssertEqual(result.identities.count, 2)
        XCTAssertTrue(result.identities.allSatisfy { $0.exactPortalCertificateKeys == [certificate.key] })
    }

    func testLargeCollectionsPreserveDeterministicExactCorrelation() async throws {
        let fixture = try DiscoveryFixture()
        let count = 1_000
        let reports = try fixture.identityReports(count: count)
        var certificates: [PortalCertificateDescriptor] = []
        certificates.reserveCapacity(count)
        for index in 0..<count {
            certificates.append(try fixture.portalCertificate(
                resourceID: String(format: "LARGE-CERT-%04d", index),
                digest: try fixture.digestForIndex(index),
                fingerprint: try fixture.digestForIndex(index &* 7)
            ))
        }
        let pages = try fixture.portalPages(certificates, pageSize: 100, revision: 18)
        let portal = DiscoveryPortalFake(snapshots: pages)
        let owner = try DiscoveryIdentityFake(reports: reports, inventoryRevision: 6, pageSize: 128)

        let first = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request(pageSize: 100))
        let second = try await fixture.service(portal: portal, identities: owner)
            .discover(fixture.request(pageSize: 100))

        XCTAssertEqual(first.certificates, second.certificates)
        XCTAssertEqual(first.identities, second.identities)
        XCTAssertEqual(first.certificates.count, count)
        XCTAssertTrue(first.certificates.allSatisfy { $0.exactIdentityIDs.count == 1 })
    }

    func testCancellationBeforeReadDoesNotCallOwners() async throws {
        let fixture = try DiscoveryFixture()
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)
        let service = fixture.service(portal: portal, identities: owner)
        let request = try fixture.request()

        let result = await Task<FailureCode?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await service.discover(request)
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil
            }
        }.value

        XCTAssertEqual(result, .cancelled)
        let portalCalls = await portal.readCount()
        let enumerationCalls = await owner.enumerateCount()
        XCTAssertEqual(portalCalls, 0)
        XCTAssertEqual(enumerationCalls, 0)
    }

    func testCancellationAfterPortalReadDoesNotContinueOrPublishSnapshot() async throws {
        let fixture = try DiscoveryFixture()
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage], cancelAfterRead: true)
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)
        let service = fixture.service(portal: portal, identities: owner)

        do {
            _ = try await service.discover(fixture.request())
            XCTFail("Cancellation after the awaited Portal read must stop owner inventory work.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let enumerationCalls = await owner.enumerateCount()
        XCTAssertEqual(enumerationCalls, 0)
    }

    func testCancellationAfterExactIdentityReadDoesNotPublishProjection() async throws {
        let fixture = try DiscoveryFixture()
        let report = try fixture.identityReport(
            id: IdentityID(rawValue: fixture.id(29)),
            revision: 1,
            digest: try fixture.digest(0x29),
            fingerprint: try fixture.digest(0x2A)
        )
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(
            reports: [report], inventoryRevision: 1, cancelAfterInspect: true
        )

        do {
            _ = try await fixture.service(portal: portal, identities: owner)
                .discover(fixture.request())
            XCTFail("Cancellation after the exact M06 read must stop projection construction.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let inspections = await owner.inspectCount()
        XCTAssertEqual(inspections, 1)
    }

    func testExpiredDeadlineFailsBeforeAnyOwnerRead() async throws {
        let fixture = try DiscoveryFixture()
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)
        let request = try fixture.request(deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)))

        do {
            _ = try await fixture.service(portal: portal, identities: owner).discover(request)
            XCTFail("The deadline is inclusive and expired at the current clock instant.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let portalCalls = await portal.readCount()
        XCTAssertEqual(portalCalls, 0)
    }

    func testConcurrentReadsReturnImmutableResultsWithoutOwnerMutation() async throws {
        let fixture = try DiscoveryFixture()
        let certificate = try fixture.portalCertificate(resourceID: "CONCURRENT", digest: nil, fingerprint: nil)
        let portalPage = try fixture.portalPage([certificate], offset: 0, nextOffset: nil, revision: 5)
        let portal = DiscoveryPortalFake(snapshots: [0: portalPage])
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 2)
        let service = fixture.service(portal: portal, identities: owner)
        let request = try fixture.request()

        async let first = service.discover(request)
        async let second = service.discover(request)
        let (firstResult, secondResult) = try await (first, second)

        XCTAssertEqual(firstResult, secondResult)
        XCTAssertEqual(firstResult.certificates.count, 1)
        let portalCalls = await portal.readCount()
        let identityCalls = await owner.enumerateCount()
        XCTAssertEqual(portalCalls, 2)
        XCTAssertEqual(identityCalls, 4)
    }

    func testReadFailuresAreTypedAndDiagnosticRepresentationsRemainRedacted() async throws {
        let fixture = try DiscoveryFixture()
        let serial = "PRIVATE-CERTIFICATE-SERIAL-SENTINEL"
        let portalPage = try fixture.portalPage([], offset: 0, nextOffset: nil, revision: 2)
        let portal = DiscoveryPortalFake(
            snapshots: [0: portalPage],
            failure: fixture.failure(.unknownOutcome, scope: fixture.teamScope.scope)
        )
        let owner = try DiscoveryIdentityFake(reports: [], inventoryRevision: 1)
        let request = try fixture.request(runningSerial: serial)
        do {
            _ = try await fixture.service(portal: portal, identities: owner).discover(request)
            XCTFail("The owner failure classification must be preserved.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertFalse(String(describing: failure).contains(serial))
            XCTAssertFalse(String(reflecting: failure).contains(serial))
        }
        for representation in [
            String(describing: request),
            String(reflecting: request),
            String(describing: portalPage),
            String(reflecting: portalPage)
        ] {
            XCTAssertFalse(representation.contains(serial))
            XCTAssertFalse(representation.contains(fixture.teamID.rawValue))
        }
    }

    func testInvalidPageSizeIsRejectedWithoutOwnerAccess() throws {
        let fixture = try DiscoveryFixture()
        XCTAssertThrowsError(try fixture.request(pageSize: UInt16(PortalPageRequest.maximumPageSize + 1))) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }
}

private struct DiscoveryFixture {
    let installationID = InstallationID(rawValue: discoveryID(1))
    let accountID = AccountID(rawValue: discoveryID(2))
    let teamID = AppleTeamID("TEAM-PRIVATE-SENTINEL")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let sessionGeneration = SessionGeneration(rawValue: 4)
    let teamGeneration = TeamGeneration(rawValue: 5)
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let clock: DiscoveryClock
    let teamScope: AccountTeamScope
    let durableGenerations: ContextGenerations
    let teamKey: AccountTeamKey
    let session: SessionLease

    init(clock: DiscoveryClock = DiscoveryClock()) throws {
        self.clock = clock
        let scope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID
        )
        teamScope = try AccountTeamScope(
            scope: scope,
            generations: ContextGenerations(
                account: accountGeneration,
                session: sessionGeneration,
                team: teamGeneration
            )
        )
        durableGenerations = ContextGenerations(account: accountGeneration, team: teamGeneration)
        teamKey = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let providerPolicy = try ProviderPolicyReference(
            providerID: ProviderID("provider-private-sentinel"),
            revision: ProviderConfigurationRevision(rawValue: 1)
        )
        let sessionReference = SessionReference(
            sessionID: SessionID(rawValue: discoveryID(3)),
            accountID: accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            providerPolicy: providerPolicy
        )
        let accountVaultScope = try Scope(installationID: installationID, accountID: accountID)
        let credential = SecretRef(
            id: discoveryID(4),
            owner: .accounts,
            purpose: .accountCredential,
            scope: accountVaultScope,
            generations: ContextGenerations(account: accountGeneration, session: sessionGeneration),
            protectionClass: .accountCredential
        )
        session = try SessionLease(
            leaseID: discoveryID(5),
            reference: sessionReference,
            scope: teamScope,
            purpose: .portalRead,
            credentialReference: credential,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)),
            issuedAt: now
        )
    }

    func request(
        pageSize: UInt16 = 1,
        runningSerial: String? = nil,
        deadline: MonotonicDeadline? = nil
    ) throws -> CertificateDiscoveryRequest {
        try CertificateDiscoveryRequest(
            session: session,
            deadline: deadline ?? MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 900)),
            pageSize: pageSize,
            runningApplicationCertificateSerial: runningSerial.map { AppleResourceID($0) }
        )
    }

    func service(portal: any PortalPort, identities: any IdentitiesPort) -> CertificateDiscovery {
        CertificateDiscovery(portal: portal, identities: identities, clock: clock)
    }

    func portalKey(_ resourceID: String) throws -> PortalResourceKey {
        try PortalResourceKey(accountTeam: teamKey, kind: .certificate, resourceID: resourceID)
    }

    func portalCertificate(
        resourceID: String,
        digest: SHA256Digest?,
        fingerprint: SHA256Digest?,
        status: PortalCertificateStatus = .active
    ) throws -> PortalCertificateDescriptor {
        try portalCertificate(
            key: portalKey(resourceID),
            digest: digest,
            fingerprint: fingerprint,
            status: status
        )
    }

    func portalCertificate(
        key: PortalResourceKey,
        digest: SHA256Digest?,
        fingerprint: SHA256Digest?,
        status: PortalCertificateStatus = .active
    ) throws -> PortalCertificateDescriptor {
        try PortalCertificateDescriptor(
            key: key,
            certificateID: digest.map(CertificateID.init(digest:)),
            publicKeyFingerprint: fingerprint.map(PublicKeyFingerprint.init(digest:)),
            status: status,
            revision: PortalResourceRevision(rawValue: "portal-resource-rev-1"),
            expiresAt: nil
        )
    }

    func portalPage(
        _ certificates: [PortalCertificateDescriptor],
        offset: UInt32,
        nextOffset: UInt32?,
        revision: UInt64,
        pageSize: UInt16 = 1
    ) throws -> PortalSnapshot {
        let page = try PortalPageRequest(offset: offset, limit: pageSize)
        let next = try nextOffset.map { try PortalPageRequest(offset: $0, limit: pageSize) }
        return try PortalSnapshot(
            scope: teamScope,
            kind: .certificate,
            revision: PortalSnapshotRevision(rawValue: revision),
            page: page,
            resources: certificates.map(PortalResource.certificate),
            nextPage: next,
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    func portalPages(
        _ certificates: [PortalCertificateDescriptor],
        pageSize: UInt16,
        revision: UInt64
    ) throws -> [UInt32: PortalSnapshot] {
        let size = Int(pageSize)
        var pages: [UInt32: PortalSnapshot] = [:]
        var start = 0
        while start < certificates.count || (certificates.isEmpty && pages.isEmpty) {
            let end = min(start + size, certificates.count)
            let pageValues = Array(certificates[start..<end])
            let nextOffset = end < certificates.count ? UInt32(end) : nil
            pages[UInt32(start)] = try portalPage(
                pageValues,
                offset: UInt32(start),
                nextOffset: nextOffset,
                revision: revision,
                pageSize: pageSize
            )
            if end == certificates.count { break }
            start = end
        }
        return pages
    }

    func identityReports(count: Int) throws -> [IdentityReport] {
        try (0..<count).map { index in
            try identityReport(
                id: IdentityID(rawValue: discoveryID(UInt64(10_000 + index))),
                revision: 1,
                digest: try digestForIndex(index),
                fingerprint: try digestForIndex(index &* 7)
            )
        }
    }

    func identityReport(
        id: IdentityID,
        revision: UInt64,
        digest: SHA256Digest,
        fingerprint: SHA256Digest,
        remoteSerial: String? = nil,
        lifecycle: IdentityLifecycleStatus = .active
    ) throws -> IdentityReport {
        let certificateID = CertificateID(digest: digest)
        let publicKeyFingerprint = PublicKeyFingerprint(digest: fingerprint)
        let key = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: discoveryID(6)),
            publicKeyFingerprint: publicKeyFingerprint,
            accountTeam: teamKey
        )
        let certificate = try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: publicKeyFingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=Certificate discovery fixture"),
            issuer: nil,
            teamClaim: teamKey,
            remoteCertificateID: remoteSerial.map { AppleResourceID($0) },
            validity: CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            issuerTrust: .unknown,
            revocation: try CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        return try IdentityReport(
            identityID: id,
            signingKey: key,
            keyOwner: .team(teamKey),
            scope: teamScope.scope,
            generations: durableGenerations,
            revision: IdentityRevision(rawValue: revision),
            lifecycleStatus: lifecycle,
            keyAvailability: .unknown,
            keyCorrespondence: .unknown,
            certificate: certificate,
            profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
    }

    func digest(_ byte: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: byte, count: 32))
    }

    func digestForIndex(_ index: Int) throws -> SHA256Digest {
        let value = UInt64(index)
        let prefix = (0..<8).map { shift in UInt8(truncatingIfNeeded: value >> (56 - shift * 8)) }
        return try SHA256Digest(bytes: Data(prefix + Array(repeating: UInt8(0), count: 24)))
    }

    func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: FailureClassification(
            domain: .system,
            code: code,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ), scope: scope)
    }

    func id(_ value: UInt8) -> UUID { discoveryID(UInt64(value)) }
}

private func discoveryID(_ value: UInt64) -> UUID {
    UUID(uuid: (
        UInt8(truncatingIfNeeded: value >> 56),
        UInt8(truncatingIfNeeded: value >> 48),
        UInt8(truncatingIfNeeded: value >> 40),
        UInt8(truncatingIfNeeded: value >> 32),
        UInt8(truncatingIfNeeded: value >> 24),
        UInt8(truncatingIfNeeded: value >> 16),
        UInt8(truncatingIfNeeded: value >> 8),
        UInt8(truncatingIfNeeded: value),
        0, 0, 0, 0, 0, 0, 0, 1
    ))
}

private final class DiscoveryClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var expirationRequested = false
    private let expireAtCall: Int?
    private let cancelAtCall: Int?

    init(expireAtCall: Int? = nil, cancelAtCall: Int? = nil) {
        self.expireAtCall = expireAtCall
        self.cancelAtCall = cancelAtCall
    }

    func now() -> MonotonicInstant {
        lock.lock()
        calls += 1
        let currentCall = calls
        let expired = expirationRequested || (expireAtCall.map { currentCall >= $0 } ?? false)
        lock.unlock()
        if currentCall == cancelAtCall {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return MonotonicInstant(uptimeNanoseconds: expired ? 1_000 : 100)
    }

    func expire() {
        lock.lock()
        expirationRequested = true
        lock.unlock()
    }

    func callCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

private actor DiscoveryPortalFake: PortalPort {
    private let snapshots: [UInt32: PortalSnapshot]
    private let failure: Failure?
    private let cancelAfterRead: Bool
    private var reads = 0

    init(
        snapshots: [UInt32: PortalSnapshot],
        failure: Failure? = nil,
        cancelAfterRead: Bool = false
    ) {
        self.snapshots = snapshots
        self.failure = failure
        self.cancelAfterRead = cancelAfterRead
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        reads += 1
        if let failure { throw failure }
        guard let snapshot = snapshots[query.page.offset] else {
            throw Failure(classification: FailureClassification(
                domain: .application,
                code: .unavailable,
                phase: .observing,
                retry: .safeRead,
                effectCertainty: .unavailable,
                recoveryAction: .retrySafeRead
            ), scope: query.scope.scope)
        }
        if cancelAfterRead {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return snapshot
    }

    func readCount() -> Int { reads }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        throw Failure(classification: Self.unavailableClassification, scope: session.scope.scope)
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        throw Failure(classification: Self.unavailableClassification, scope: session.scope.scope)
    }

    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw Failure(classification: Self.unavailableClassification, scope: session.scope.scope)
    }

    private static var unavailableClassification: FailureClassification {
        FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        )
    }
}

private actor DiscoveryIdentityFake: IdentitiesPort {
    private var reports: [IdentityID: IdentityReport]
    private var inventoryRevision: IdentityInventoryRevision
    private let incompleteIssue: IdentityInventoryIssue?
    private let staleOnInspect: Bool
    private let cancelAfterInspect: Bool
    private let pageSize: Int?
    private let changeRevisionAfterPage: Int?
    private let insertAfterInspect: IdentityReport?
    private let removeAfterInspect: IdentityID?
    private let cancelAfterEnumeration: Int?
    private let clock: DiscoveryClock?
    private let expireAfterEnumeration: Int?
    private var insertedAfterInspect = false
    private var enumerations = 0
    private var inspections = 0

    init(
        reports: [IdentityReport],
        inventoryRevision: UInt64,
        incompleteIssue: IdentityInventoryIssue? = nil,
        staleOnInspect: Bool = false,
        cancelAfterInspect: Bool = false,
        pageSize: Int? = nil,
        changeRevisionAfterPage: Int? = nil,
        insertAfterInspect: IdentityReport? = nil,
        removeAfterInspect: IdentityID? = nil,
        cancelAfterEnumeration: Int? = nil,
        clock: DiscoveryClock? = nil,
        expireAfterEnumeration: Int? = nil
    ) throws {
        self.reports = Dictionary(uniqueKeysWithValues: reports.map { ($0.identityID, $0) })
        self.inventoryRevision = try IdentityInventoryRevision(rawValue: inventoryRevision)
        self.incompleteIssue = incompleteIssue
        self.staleOnInspect = staleOnInspect
        self.cancelAfterInspect = cancelAfterInspect
        self.pageSize = pageSize
        self.changeRevisionAfterPage = changeRevisionAfterPage
        self.insertAfterInspect = insertAfterInspect
        self.removeAfterInspect = removeAfterInspect
        self.cancelAfterEnumeration = cancelAfterEnumeration
        self.clock = clock
        self.expireAfterEnumeration = expireAfterEnumeration
    }

    func enumerate(_ request: IdentityInventoryRequest) async throws -> IdentityInventoryPage {
        enumerations += 1
        if cancelAfterEnumeration == enumerations {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        if expireAfterEnumeration == enumerations {
            clock?.expire()
        }
        guard request.after?.inventoryRevision == nil || request.after?.inventoryRevision == inventoryRevision else {
            throw Failure(classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .observing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ), scope: request.scope)
        }
        let values = reports.values.sorted { $0.identityID.rawValue.uuidString < $1.identityID.rawValue.uuidString }
        let references = try values.map {
            try IdentityReference(
                identityID: $0.identityID,
                scope: request.scope,
                generations: request.generations,
                inventoryRevision: inventoryRevision,
                identityRevision: $0.revision
            )
        }
        let startIndex = Int(request.after?.scannedCount ?? 0)
        guard startIndex <= references.count else {
            throw Failure(classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .observing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ), scope: request.scope)
        }
        let capacity = min(max(pageSize ?? max(references.count, 1), 1), IdentityInventoryPage.capacity)
        let endIndex = min(startIndex + capacity, references.count)
        let pageEntries = Array(references[startIndex..<endIndex])
        let end: IdentityInventoryPageEnd
        if let incompleteIssue {
            end = .incomplete(incompleteIssue)
        } else if endIndex < references.count, let last = pageEntries.last {
            end = .next(try IdentityInventoryCursor(
                id: discoveryID(500_000 + UInt64(endIndex)),
                scope: request.scope,
                generations: request.generations,
                inventoryRevision: inventoryRevision,
                scannedCount: UInt64(endIndex),
                lastIdentityID: last.identityID
            ))
        } else {
            end = .complete(IdentityInventoryAttestation(
                id: discoveryID(800_000 + inventoryRevision.rawValue),
                scope: request.scope,
                generations: request.generations,
                inventoryRevision: inventoryRevision,
                scannedCount: UInt64(endIndex)
            ))
        }
        let page = try IdentityInventoryPage(
            request: request,
            inventoryRevision: inventoryRevision,
            entries: pageEntries,
            end: end
        )
        if changeRevisionAfterPage == enumerations {
            let (next, overflow) = inventoryRevision.rawValue.addingReportingOverflow(1)
            guard !overflow else { throw Failure(classification: FailureClassification(
                domain: .system,
                code: .unavailable,
                phase: .observing,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ), scope: request.scope) }
            inventoryRevision = try IdentityInventoryRevision(rawValue: next)
        }
        return page
    }

    func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        inspections += 1
        if staleOnInspect {
            throw Failure(classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .observing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ), scope: reference.scope)
        }
        guard let report = reports[reference.identityID],
              report.revision == reference.identityRevision else {
            throw Failure(classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .observing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ), scope: reference.scope)
        }
        if !insertedAfterInspect, (insertAfterInspect != nil || removeAfterInspect != nil) {
            if let insertAfterInspect {
                reports[insertAfterInspect.identityID] = insertAfterInspect
            }
            if let removeAfterInspect {
                reports.removeValue(forKey: removeAfterInspect)
            }
            let (next, overflow) = inventoryRevision.rawValue.addingReportingOverflow(1)
            guard !overflow else { throw Failure(classification: FailureClassification(
                domain: .system,
                code: .unavailable,
                phase: .observing,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ), scope: reference.scope) }
            inventoryRevision = try IdentityInventoryRevision(rawValue: next)
            insertedAfterInspect = true
        }
        if cancelAfterInspect {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return report
    }

    func enumerateCount() -> Int { enumerations }
    func inspectCount() -> Int { inspections }

    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID { throw unavailable(request.scope.scope) }
    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease { throw unavailable(nil) }
    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport { throw unavailable(nil) }
    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt { throw unavailable(session.scope.scope) }
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate { throw unavailable(input.scope) }
    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch { throw unavailable(candidate.scope) }
    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID { throw unavailable(candidate.scope) }
    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission { throw unavailable(request.identity.scope) }
    func transferProtectedIdentity(_ request: IdentityProtectedTransferRequest) async throws -> IdentityProtectedHandoffReceipt { throw unavailable(request.identity.scope) }

    private func unavailable(_ scope: Scope?) -> Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ), scope: scope)
    }
}

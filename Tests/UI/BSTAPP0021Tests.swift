import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0021Tests: XCTestCase {
    func testMarkdownKeepsFormattingAndNeverInstallsActiveRendererLinks() throws {
        let input = try CatalogText("""
            **Release notes**
            [Read more](https://media.invalid/changelog?token=PRIVATE_QUERY_SENTINEL)
            [Script](javascript:alert%281%29) [file](file:///private/key)
            ![Remote image](https://media.invalid/track.png) <img src="https://media.invalid/track">
            """)
        let markup = try AppMediaMarkdown(input)
        let text = String(markup.text.characters)
        XCTAssertTrue(text.contains("Release notes"))
        XCTAssertTrue(text.contains("Script"))
        XCTAssertTrue(markup.text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(markup.text.runs.allSatisfy { $0.link == nil })
        XCTAssertEqual(markup.links.count, 1)
        XCTAssertEqual(markup.links.first?.origin, "https://media.invalid")
        XCTAssertFalse(String(reflecting: markup).contains("PRIVATE_QUERY_SENTINEL"))
    }

    func testMarkupLengthAndDistinctLinkLimitsAndMalformedFallback() throws {
        XCTAssertThrowsError(try CatalogText(String(repeating: "a", count: CatalogText.maximumUTF8Count + 1)))
        let many = (0...AppMediaMarkdown.maximumLinks).map { "[item](https://media.invalid/\($0))" }.joined(separator: " ")
        XCTAssertThrowsError(try AppMediaMarkdown(CatalogText(many))) { error in
            XCTAssertEqual(error as? CatalogScreenIssue, .invalid)
        }
        let malformed = try AppMediaMarkdown(CatalogText("A [broken link]( and **unclosed text"))
        XCTAssertTrue(String(malformed.text.characters).contains("broken link"))
        XCTAssertTrue(malformed.links.isEmpty)
    }

    func testExternalWebValidationAndOriginRedaction() throws {
        let valid = try AppMediaWebLink(XCTUnwrap(URL(string: "https://media.invalid:8443/path-secret?token=secret#fragment")))
        XCTAssertEqual(valid.origin, "https://media.invalid:8443")
        XCTAssertFalse(String(reflecting: valid).contains("secret"))
        for raw in ["file:///tmp/file", "javascript:alert(1)", "byStore://install",
                    "http://media.invalid/path", "https://user:password@media.invalid",
                    "https://media.invalid:70000", "https://bad%0Ahost.invalid/path", "relative/path"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try AppMediaWebLink(url)) { XCTAssertEqual($0 as? CatalogScreenIssue, .invalid) }
        }
        let base = try XCTUnwrap(URL(string: "https://media.invalid"))
        let relative = try XCTUnwrap(URL(string: "/article", relativeTo: base))
        XCTAssertThrowsError(try AppMediaWebLink(relative))
    }

    func testImageDecodingEnforcesInputDimensionsTypeAndIntegrity() throws {
        let normal = try Self.png(width: 96, height: 160)
        let jpeg = try Self.encodedImage(width: 48, height: 72, type: .jpeg)
        XCTAssertEqual(try AppMediaImage(data: jpeg, freshness: .current).height, 72)
        let image = try AppMediaImage(data: normal, freshness: .current)
        XCTAssertEqual(image.width, 96)
        XCTAssertEqual(image.height, 160)
        XCTAssertEqual(image.pixels.width, 96)
        let scaled = try AppMediaImage(data: Self.png(width: 2_500, height: 20), freshness: .retained)
        XCTAssertEqual(scaled.width, 2_500)
        XCTAssertEqual(scaled.pixels.width, AppMediaImage.maximumPreviewSide)
        let invalid = [
            ("empty", Data()),
            ("unsupported SVG", Data("<svg>unsafe</svg>".utf8)),
            ("truncated PNG", Data(normal.prefix(normal.count / 2))),
            ("JPEG without end marker", Data(jpeg.dropLast(2))),
            ("byte limit", Data(repeating: 0, count: AppMediaImage.maximumBytes + 1)),
            ("dimension limit", try Self.png(width: AppMediaImage.maximumSourceSide + 1, height: 1)),
            ("pixel limit", Self.replacingPNGDimensions(normal, width: 5_000, height: 5_000)),
        ]
        for (cause, data) in invalid {
            XCTAssertThrowsError(try AppMediaImage(data: data, freshness: .current), cause) {
                XCTAssertEqual($0 as? CatalogScreenIssue, .invalid)
            }
        }
    }

    func testImmutableNotesAndNewsPreviewUsesExactReleaseAndMissingLinkedAppIsInert() async throws {
        let f = try MediaFixture()
        let box = MediaSelection(f.presentation)
        let model = f.model(box)
        await model.synchronize()?.value
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.note(for: f.release.id)?.release, f.release)
        XCTAssertNil(model.note(for: f.otherRelease.id))
        model.selectDocument(.release(f.release.id))
        XCTAssertTrue(String(try XCTUnwrap(model.markdown).text.characters).contains("Release changes"))
        XCTAssertEqual(model.documentLinks().map(\.origin), ["https://media.invalid"])
        model.selectDocument(.news(f.news.identifier))
        XCTAssertTrue(String(try XCTUnwrap(model.markdown).text.characters).contains("Announcement copy"))
        XCTAssertEqual(model.documentLinks().first?.url, f.news.link)
        let missing = try XCTUnwrap(model.news(for: f.news.identifier))
        XCTAssertNil(missing.linkedApplication)
        XCTAssertFalse(model.canUseLinkedAction(missing))
        XCTAssertNil(model.followNews(missing))
    }

    func testCatalogDetailSuppliesExactMediaScopeAndInvalidatesItOnClose() async throws {
        let f = try MediaFixture()
        let observation = try CatalogObservation(sourceID: f.app.key.sourceID,
            lastGoodRevision: f.app.revision, freshness: .current, lastFailure: nil)
        let source = CatalogBrowseSource(name: try CatalogText("Fixture Source"), trust: .metadataAndReleaseSelection,
            observation: observation, responseCachingDisabled: false)
        let browse = CatalogBrowseAccess(catalog: MediaCatalog(f.release), read: { request in
            try CatalogBrowseSnapshot(request: request, sources: [source], categories: [], applications: [f.app])
        }, downloadIdentity: { _, _ in throw CatalogScreenIssue.unavailable }, clock: MediaClock(), deadline: { f.deadline })
        let model = CatalogPresentationModel(access: browse, scene: { f.presentation.scene }, decide: nil)
        await model.appear(f.presentation.context)?.value
        await model.loadApplication(f.app.key)?.value
        let detail = try XCTUnwrap(model.applicationPresentation)
        let media = try XCTUnwrap(model.mediaPresentation(for: detail))
        XCTAssertEqual(media.id, detail.id)
        XCTAssertEqual(media.application, f.app)
        XCTAssertEqual(media.releases, [f.release])
        XCTAssertEqual(media.context, f.presentation.context)
        XCTAssertTrue(media.isCurrent)
        model.closeApplication(detail)
        XCTAssertNil(model.mediaPresentation(for: detail))
    }

    func testForeignAndDuplicateNotesDoNotReplaceLastGoodContent() async throws {
        let f = try MediaFixture()
        let reads = MediaSequence()
        let model = f.model(MediaSelection(f.presentation), read: { request in
            switch await reads.next() {
            case 1: return f.content(request)
            case 2: return AppMediaReadResult(request: request,
                notes: [AppMediaReleaseNote(release: f.otherRelease, text: f.note)], news: [], freshness: .current)
            default: return AppMediaReadResult(request: request, notes: [f.releaseNote, f.releaseNote], news: [], freshness: .current)
            }
        })
        await model.synchronize()?.value
        for _ in 0..<2 {
            await model.reload()?.value
            XCTAssertEqual(model.status, .failed(.invalid))
            XCTAssertEqual(model.content?.notes.map(\.release), [f.release])
        }
    }

    func testForeignReadIdentityIsRejectedAndNoPartialProjectionAppears() async throws {
        let f = try MediaFixture()
        let model = f.model(MediaSelection(f.presentation), read: { request in
            let foreign = AppMediaReadRequest(presentation: f.replacing(authoritative: false), context: request.context)
            return f.content(foreign)
        })
        await model.synchronize()?.value
        XCTAssertEqual(model.status, .failed(.stale))
        XCTAssertNil(model.content)
    }

    func testOfflineAndOwnerStorageFailuresRetainOnlyExactLastGoodMedia() async throws {
        let f = try MediaFixture()
        let reads = MediaSequence()
        let model = f.model(MediaSelection(f.presentation), decide: { request, _, _, _ in f.answer(request) }, read: { request in
            switch await reads.next() {
            case 1: return f.content(request)
            case 2: throw f.failure(.transportFailure)
            case 3: return AppMediaReadResult(request: request, notes: [], news: [], freshness: .retained)
            default: throw f.failure(.persistenceFailure, phase: .cleaning)
            }
        }, open: { _ in true })
        await model.synchronize()?.value
        model.selectDocument(.release(f.release.id))
        let link = try XCTUnwrap(model.documentLinks().first)
        XCTAssertTrue(model.canReviewWebsite(link, document: .release(f.release.id)))
        for expected in [CatalogScreenIssue.offline, .offline, .storage] {
            await model.reload()?.value
            XCTAssertEqual(model.status, .failed(expected))
            XCTAssertEqual(model.content?.notes.first?.text, f.note)
            XCTAssertNotNil(model.markdown)
            XCTAssertFalse(model.canReviewWebsite(link, document: .release(f.release.id)))
            XCTAssertNil(model.reviewWebsite(link, document: .release(f.release.id)))
        }
    }

    func testCancelledOrOldMediaReadCannotRepublishAcrossAChangedSelection() async throws {
        let f = try MediaFixture()
        let box = MediaSelection(f.presentation)
        let barrier = MediaLatch()
        let reads = MediaSequence()
        let model = f.model(box, read: { request in
            if await reads.next() == 1 { await barrier.pause() }
            return f.content(request)
        })
        let first = try XCTUnwrap(model.synchronize())
        await barrier.entered()
        box.value = f.replacing(identifier: UUID())
        await model.synchronize()?.value
        await barrier.release()
        await first.value
        XCTAssertEqual(model.content?.request.presentation.id, box.value?.id)
        model.disappear()
        XCTAssertNil(model.content)
        XCTAssertNil(model.presentation)
    }

    func testOwnerCachedImageAndDecodeFailureKeepExactPreviewWithAccessibleLabel() async throws {
        let f = try MediaFixture()
        let valid = try Self.png(width: 96, height: 160)
        let images = MediaSequence()
        let model = f.model(MediaSelection(f.replacing(authoritative: false)), image: { request in
            if await images.next() == 1 {
                return AppMediaImageResult(request: request, data: valid, freshness: .retained)
            }
            return AppMediaImageResult(request: request, data: Data("bad image".utf8), freshness: .retained)
        })
        await model.synchronize()?.value
        await model.showImage(f.screenshot)?.value
        XCTAssertEqual(model.image?.freshness, .retained)
        XCTAssertEqual(model.image?.width, 96)
        XCTAssertEqual(model.imageSubject?.accessibilityTitle, "Fixture preview, editor")
        await model.showImage(f.screenshot)?.value
        XCTAssertEqual(model.imageStatus, .failed(.invalid))
        XCTAssertEqual(model.image?.height, 160)
        let invalid = AppMediaImageSubject.screenshot(index: 1, artwork: f.artwork)
        XCTAssertNil(model.showImage(invalid))
        let count = await images.value
        XCTAssertEqual(count, 2)
    }

    func testLateImageCannotReplaceNewerImageAndDeadlineIsCheckedAfterRead() async throws {
        let f = try MediaFixture()
        let box = MediaSelection(f.presentation)
        let clock = MediaClock()
        let barrier = MediaLatch()
        let bytes = try Self.png(width: 22, height: 30)
        let model = f.model(box, clock: clock, image: { request in
            await barrier.pause()
            return AppMediaImageResult(request: request, data: bytes, freshness: .current)
        })
        await model.synchronize()?.value
        let image = try XCTUnwrap(model.showImage(f.screenshot))
        await barrier.entered()
        clock.set(5_001)
        await barrier.release()
        await image.value
        XCTAssertEqual(model.imageStatus, .failed(.expired))
        XCTAssertNil(model.image)
        box.value = nil
        _ = model.synchronize()
        XCTAssertNil(model.imageSubject)
    }

    func testNewsArtworkUsesExactOwnerApprovedItemAndIsRetiredOnClose() async throws {
        let f = try MediaFixture()
        let bytes = try Self.png(width: 30, height: 20)
        let model = f.model(MediaSelection(f.presentation), image: { request in
            AppMediaImageResult(request: request, data: bytes, freshness: .current)
        })
        await model.synchronize()?.value
        let newsImage = AppMediaImageSubject.news(item: f.news, artwork: f.artwork)
        XCTAssertNil(model.showImage(newsImage))
        model.selectDocument(.news(f.news.identifier))
        await model.showImage(newsImage)?.value
        XCTAssertEqual(model.image?.width, 30)
        model.selectDocument(nil)
        XCTAssertNil(model.image)
        XCTAssertNil(model.imageSubject)
    }

    func testExternalConfirmationUsesSharedSceneAndOnlyOpensExactApprovedURL() async throws {
        let f = try MediaFixture()
        let broker = SceneDecisionBroker(clock: MediaClock(), waitForDeadline: { _ in try await Task.sleep(nanoseconds: 30_000_000_000) })
        let scene = f.presentation.scene
        let registration = await broker.registerScene(scene.sceneID, identity: scene.registration)
        let stream = try XCTUnwrap(registration)
        var updates = stream.makeAsyncIterator()
        await broker.setScene(scene.sceneID, identity: scene.registration, transitionSequence: 1, active: true)
        let opener = MediaOpenProbe()
        let model = f.model(MediaSelection(f.presentation),
            decide: { request, disclosure, origin, validity in
                try await broker.requestCatalog(request, disclosure: disclosure, scene: origin, validity: validity)
            }, open: { opener.open($0) })
        await model.synchronize()?.value
        let task = try XCTUnwrap(model.reviewWebsite(f.website))
        guard case .assignment(let value)? = await updates.next(), let assignment = value else {
            task.cancel()
            return XCTFail("Expected an assignment from the originating scene")
        }
        XCTAssertEqual(assignment.catalogDisclosure, .visitExternal(origin: "https://media.invalid"))
        XCTAssertTrue(opener.urls.isEmpty)
        try await broker.submitAnswer(assignment, answer: f.answer(assignment.request))
        await task.value
        XCTAssertEqual(model.actionStatus, .opened)
        XCTAssertTrue(opener.urls == [f.website.url])
        do {
            try await broker.submitAnswer(assignment, answer: f.answer(assignment.request))
            XCTFail("A settled assignment must not open another destination")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        XCTAssertEqual(opener.urls.count, 1)
    }

    func testDeclinedExpiredAndMismatchedAnswersNeverDispatch() async throws {
        let f = try MediaFixture()
        for expected in [CatalogScreenIssue.refused, .expired, .stale] {
            let clock = MediaClock()
            let opener = MediaOpenProbe()
            let model = f.model(MediaSelection(f.presentation), clock: clock, decide: { request, _, _, _ in
                if expected == .expired { clock.set(5_001) }
                return f.answer(request, choice: expected == .refused ? .reject : .approve, mismatched: expected == .stale)
            }, open: { opener.open($0) })
            await model.synchronize()?.value
            await model.reviewWebsite(f.website)?.value
            XCTAssertEqual(model.actionStatus, .failed(expected))
            XCTAssertTrue(opener.urls.isEmpty)
        }
    }

    func testDismissedDocumentAndRetiredSceneCannotReusePendingLinkConsent() async throws {
        let f = try MediaFixture()
        for retireScene in [false, true] {
            let box = MediaSelection(f.presentation)
            let opener = MediaOpenProbe()
            let barrier = MediaLatch()
            let model = f.model(box, decide: { request, _, _, _ in
                await barrier.pause()
                return f.answer(request)
            }, open: { opener.open($0) })
            await model.synchronize()?.value
            model.selectDocument(.news(f.news.identifier))
            let link = try XCTUnwrap(model.documentLinks().first)
            let task = try XCTUnwrap(model.reviewWebsite(link, document: .news(f.news.identifier)))
            await barrier.entered()
            if retireScene {
                box.value = nil
                _ = model.synchronize()
            } else { model.selectDocument(.release(f.release.id)) }
            await barrier.release()
            await task.value
            XCTAssertTrue(opener.urls.isEmpty)
            XCTAssertEqual(model.actionStatus, .idle)
        }
    }

    func testLinkedNewsInstallTransfersExactFrozenAcquisitionAndTracksSubmissionOnly() async throws {
        let f = try MediaFixture()
        let probe = MediaHandoffProbe()
        let catalog = MediaCatalog(f.release)
        let model = f.model(MediaSelection(f.presentation), catalog: catalog, action: .install(f.release),
            handoff: { try await probe.submit($0, $1) })
        await model.synchronize()?.value
        model.selectDocument(.news(f.news.identifier))
        let item = try XCTUnwrap(model.news(for: f.news.identifier))
        XCTAssertTrue(model.canUseLinkedAction(item))
        await model.followNews(item)?.value
        let observed = await probe.last
        let (request, handoff) = try XCTUnwrap(observed)
        guard case .install(let acquisition, let selection) = handoff,
              case .submitted(let handle) = model.actionStatus else {
            return XCTFail("Expected an owner receipt for submission")
        }
        XCTAssertEqual(request.item, f.news)
        XCTAssertEqual(request.target, f.app.key)
        XCTAssertEqual(acquisition.releaseID, f.release.id)
        XCTAssertEqual(acquisition.source, .remote(f.release.artifactURL))
        XCTAssertEqual(acquisition.expectedDigest, f.release.contentDigest)
        XCTAssertEqual(selection.selectedApplications, [.catalog(key: f.app.key, releaseID: f.release.id)])
        XCTAssertEqual(selection.generations, f.presentation.context.generations)
        XCTAssertEqual(handle.operationID, request.read.context.operation.operationID)
        XCTAssertNil(model.followNews(item))
    }

    func testLinkedOpenBindsActualInstalledSlotAndChecksSourceAndDeviceGeneration() async throws {
        let f = try MediaFixture()
        let probe = MediaHandoffProbe()
        let installed = try f.installed()
        let model = f.model(MediaSelection(f.presentation), action: .open(installed),
            handoff: { try await probe.submit($0, $1) })
        await model.synchronize()?.value
        model.selectDocument(.news(f.news.identifier))
        await model.followNews(try XCTUnwrap(model.news(for: f.news.identifier)))?.value
        let observed = await probe.last
        let (_, handoff) = try XCTUnwrap(observed)
        guard case .open(let binding, let selection) = handoff else { return XCTFail("Expected exact installed slot") }
        XCTAssertEqual(binding.installedApplicationID, installed.currentRecord?.installedApplicationID)
        XCTAssertEqual(binding.revision, installed.currentRecord?.revision)
        XCTAssertEqual(selection.scope, installed.currentRecord?.scope)
        XCTAssertEqual(model.actionStatus, .opened)
        for mismatch in [try f.installed(foreignSource: true), try f.installed(staleDevice: true)] {
            let invalid = f.model(MediaSelection(f.presentation), action: .open(mismatch))
            await invalid.synchronize()?.value
            XCTAssertEqual(invalid.status, .failed(.invalid))
            XCTAssertNil(invalid.content)
        }
    }

    func testSameBundleFromAnotherSourceCannotInheritNewsInstallAuthority() async throws {
        let f = try MediaFixture()
        let probe = MediaHandoffProbe()
        let model = f.model(MediaSelection(f.presentation), action: .install(f.otherRelease),
            handoff: { try await probe.submit($0, $1) })
        await model.synchronize()?.value
        XCTAssertEqual(model.status, .failed(.invalid))
        XCTAssertNil(model.content)
        let last = await probe.last
        XCTAssertNil(last)
    }

    func testChangingNewsDuringReleaseSelectionPreventsOwnerHandoff() async throws {
        let f = try MediaFixture()
        let barrier = MediaLatch()
        let probe = MediaHandoffProbe()
        let model = f.model(MediaSelection(f.presentation),
            catalog: MediaCatalog(f.release, gate: barrier), action: .install(f.release),
            handoff: { try await probe.submit($0, $1) })
        await model.synchronize()?.value
        model.selectDocument(.news(f.news.identifier))
        let item = try XCTUnwrap(model.news(for: f.news.identifier))
        let task = try XCTUnwrap(model.followNews(item))
        await barrier.entered()
        model.selectDocument(.release(f.release.id))
        model.selectDocument(.news(f.news.identifier))
        await barrier.release()
        await task.value
        let last = await probe.last
        XCTAssertNil(last)
        XCTAssertEqual(model.actionStatus, .failed(.stale))
    }

    func testLateOwnerReceiptCannotAppearInAReplacementPresentation() async throws {
        let f = try MediaFixture()
        let box = MediaSelection(f.presentation)
        let barrier = MediaLatch()
        let probe = MediaHandoffProbe()
        let model = f.model(box, action: .install(f.release), handoff: { request, handoff in
            await barrier.pause()
            return try await probe.submit(request, handoff)
        })
        await model.synchronize()?.value
        model.selectDocument(.news(f.news.identifier))
        let item = try XCTUnwrap(model.news(for: f.news.identifier))
        let task = try XCTUnwrap(model.followNews(item))
        await barrier.entered()
        box.value = f.replacing(identifier: UUID())
        await model.synchronize()?.value
        XCTAssertEqual(model.actionStatus, .idle)
        await barrier.release()
        await task.value
        XCTAssertEqual(model.actionStatus, .idle)
        let completed = await probe.last
        XCTAssertNotNil(completed)
    }

    func testUnknownAndInvalidOwnerReceiptsPreserveContentAndPreventRepeat() async throws {
        let f = try MediaFixture()
        for mismatch in [false, true] {
            let count = MediaSequence()
            let model = f.model(MediaSelection(f.presentation), action: .install(f.release), handoff: { request, _ in
                _ = await count.next()
                if mismatch {
                    return .submitted(request, OperationHandle(operationID: OperationID(rawValue: UUID()),
                        cursor: EventSequence(rawValue: 1)))
                }
                throw f.failure(.unknownOutcome, certainty: .unknown)
            })
            await model.synchronize()?.value
            model.selectDocument(.news(f.news.identifier))
            let item = try XCTUnwrap(model.news(for: f.news.identifier))
            await model.followNews(item)?.value
            XCTAssertEqual(model.actionStatus, .reconcile(.unverified))
            XCTAssertNotNil(model.markdown)
            XCTAssertNil(model.followNews(item))
            let requests = await count.value
            XCTAssertEqual(requests, 1)
        }
    }

    #if os(iOS)
    func testNativeMediaRendersAccessibleScreenshotAndReleaseNotesAtLargeText() async throws {
        let f = try MediaFixture()
        let bytes = try Self.png(width: 80, height: 48)
        let model = f.model(MediaSelection(f.presentation), image: { request in
            AppMediaImageResult(request: request, data: bytes, freshness: .retained)
        })
        await model.synchronize()?.value
        await model.showImage(f.screenshot)?.value
        model.selectDocument(.release(f.release.id))
        XCTAssertEqual(model.imageSubject?.accessibilityTitle, "Fixture preview, editor")
        XCTAssertEqual(model.image?.height, 48)
        XCTAssertNotNil(model.markdown)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let host = UIHostingController(rootView: NavigationView {
            List { AppMediaView(media: model) }
                .navigationTitle("App Details")
                .environment(\.sizeCategory, .accessibilityMedium)
        })
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()
        host.view.layoutIfNeeded()
        XCTAssertTrue(host.view.window === window)
        XCTAssertFalse(host.view.subviews.isEmpty)
        let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = "Catalog media fixture at large text"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif

    private static func png(width: Int, height: Int) throws -> Data {
        try encodedImage(width: width, height: height, type: .png)
    }

    private static func encodedImage(width: Int, height: Int, type: UTType) throws -> Data {
        let color = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.14, green: 0.34, blue: 0.60, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.32, green: 0.87, blue: 0.79, alpha: 1)
        context.fill(CGRect(x: width / 8, y: height / 3, width: width * 3 / 4, height: max(height / 3, 1)))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private static func replacingPNGDimensions(_ png: Data, width: UInt32, height: UInt32) -> Data {
        var changed = png
        func bigEndian(_ number: UInt32) -> [UInt8] {
            withUnsafeBytes(of: number.bigEndian) { Array($0) }
        }
        changed.replaceSubrange(16..<24, with: bigEndian(width) + bigEndian(height))
        // PNG's ordinary CRC on the IHDR type and data keeps the header syntactically valid.
        var crc: UInt32 = .max
        for byte in changed[12..<29] {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb8_8320 : 0) }
        }
        changed.replaceSubrange(29..<33, with: bigEndian(~crc))
        return changed
    }
}

@MainActor
private final class MediaSelection {
    var value: AppMediaPresentation?
    init(_ value: AppMediaPresentation?) { self.value = value }
}

@MainActor
private final class MediaOpenProbe {
    private(set) var urls: [URL] = []
    func open(_ url: URL) -> Bool { urls.append(url); return true }
}

private final class MediaClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 1_000

    func set(_ value: UInt64) { lock.withLock { tick = value } }
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: tick) } }
}

private actor MediaSequence {
    private(set) var value = 0
    func next() -> Int { value += 1; return value }
}

private actor MediaLatch {
    private var waiting: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            paused = continuation
            waiting?.resume()
            waiting = nil
        }
    }

    func entered() async {
        if paused != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        paused?.resume()
        paused = nil
    }
}

private actor MediaHandoffProbe {
    private(set) var last: (AppMediaLinkedRequest, AppMediaHandoff)?

    func submit(_ request: AppMediaLinkedRequest, _ handoff: AppMediaHandoff) throws -> AppMediaLinkedReceipt {
        last = (request, handoff)
        switch handoff {
        case .install:
            return .submitted(request, OperationHandle(operationID: request.read.context.operation.operationID,
                cursor: EventSequence(rawValue: 1)))
        case .open: return .opened(request)
        }
    }
}

private struct MediaCatalog: CatalogPort {
    let release: ReleaseDescriptor
    let gate: MediaLatch?

    init(_ release: ReleaseDescriptor, gate: MediaLatch? = nil) {
        self.release = release
        self.gate = gate
    }

    func normalize(_ input: URL) throws -> SourceURLIdentity { try SourceURLIdentity(normalizing: input) }
    func preview(_ input: SourceInput) async throws -> SourceCandidate { throw CatalogScreenIssue.unavailable }
    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID { throw CatalogScreenIssue.unavailable }
    func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision { throw CatalogScreenIssue.unavailable }
    func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt { throw CatalogScreenIssue.unavailable }
    func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] { [release] }

    func select(_ id: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec {
        if let gate { await gate.pause() }
        guard id == release.id else { throw CatalogScreenIssue.stale }
        return try release.select(for: target, at: MonotonicInstant(uptimeNanoseconds: 1_000))
    }
}

private struct MediaFixture: Sendable {
    let app: SourceApplication
    let release: ReleaseDescriptor
    let otherRelease: ReleaseDescriptor
    let presentation: AppMediaPresentation
    let artwork: CatalogArtwork
    let news: CatalogNewsItem
    let note: CatalogText
    let website: AppMediaWebLink
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 5_000))

    init() throws {
        let installation = InstallationID(rawValue: UUID())
        let device = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: installation, deviceID: device)
        let context = try CatalogBrowseContext(scope: scope, generations: ContextGenerations(device: DeviceGeneration(rawValue: 3)),
            configuration: ConfigSnapshotID(scope: Scope(installationID: installation), schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 3)), registryGeneration: SourceGeneration(rawValue: 1),
            operatingSystem: CatalogOSVersion("17.2"), platform: ReleasePlatformID(rawValue: "ios"))
        let source = SourceID(rawValue: UUID())
        let revision = try CatalogRevision(sourceID: source, revision: 1, sourceGeneration: SourceGeneration(rawValue: 1),
            corpusDigest: Self.digest(1))
        let bundle = OriginalBundleID(rawValue: "org.example.media-fixture")
        let key = SourceApplicationKey(sourceID: source, originalBundleID: bundle)
        artwork = try CatalogArtwork(url: XCTUnwrap(URL(string: "https://media.invalid/preview.png")),
            accessibilityLabel: CatalogText("Fixture preview, editor"))
        news = try CatalogNewsItem(identifier: CatalogText("news-one"), title: CatalogText("Fixture announcement"),
            body: CatalogText("Announcement copy."), publishedAt: Date(timeIntervalSince1970: 1_723_234_892),
            link: XCTUnwrap(URL(string: "https://media.invalid/news")))
        website = try AppMediaWebLink(XCTUnwrap(URL(string: "https://media.invalid/home?token=PRIVATE_LINK_SENTINEL")))
        app = try SourceApplication(id: SourceAppID(rawValue: UUID()), key: key, revision: revision,
            name: CatalogText("Fixture Editor"), websiteURL: website.url, screenshots: [artwork], news: [news])
        release = try Self.release(app)
        let otherSource = SourceID(rawValue: UUID())
        let other = try SourceApplication(id: SourceAppID(rawValue: UUID()),
            key: SourceApplicationKey(sourceID: otherSource, originalBundleID: bundle),
            revision: CatalogRevision(sourceID: otherSource, revision: 1, sourceGeneration: SourceGeneration(rawValue: 1),
                corpusDigest: Self.digest(2)), name: CatalogText("Other source"))
        otherRelease = try Self.release(other)
        note = try CatalogText("**Release changes**\n\n[Details](https://media.invalid/releases/1).")
        presentation = AppMediaPresentation(id: UUID(),
            scene: IdentityDecisionScene(sceneID: ScenePresentationID(),
                registration: SceneRegistrationIdentity(generation: 1), activitySequence: 1),
            context: context, application: app, releases: [release], trust: .metadataAndReleaseSelection, isCurrent: true)
    }

    var screenshot: AppMediaImageSubject { .screenshot(index: 0, artwork: artwork) }
    var releaseNote: AppMediaReleaseNote { AppMediaReleaseNote(release: release, text: note) }

    func replacing(identifier: UUID? = nil, authoritative: Bool = true) -> AppMediaPresentation {
        AppMediaPresentation(id: identifier ?? presentation.id, scene: presentation.scene, context: presentation.context,
            application: app, releases: [release], trust: .metadataAndReleaseSelection, isCurrent: authoritative)
    }

    func content(_ request: AppMediaReadRequest, action: AppMediaLinkedAction? = nil) -> AppMediaReadResult {
        AppMediaReadResult(request: request, notes: [releaseNote],
            news: [AppMediaNewsSupplement(item: news, image: artwork,
                linkedApplication: action.map { _ in AppMediaLinkedApplication(app) }, action: action)],
            freshness: request.presentation.isCurrent ? .current : .retained)
    }

    @MainActor
    func model(_ selected: MediaSelection, clock: MediaClock = MediaClock(), catalog: MediaCatalog? = nil,
               action: AppMediaLinkedAction? = nil, decide: CatalogDecisionRequest? = nil,
               read: (@Sendable (AppMediaReadRequest) async throws -> AppMediaReadResult)? = nil,
               image: @escaping @Sendable (AppMediaImageRequest) async throws -> AppMediaImageResult = { _ in throw CatalogScreenIssue.offline },
               handoff: (@Sendable (AppMediaLinkedRequest, AppMediaHandoff) async throws -> AppMediaLinkedReceipt)? = nil,
               open: (@MainActor @Sendable (URL) async throws -> Bool)? = nil) -> AppMediaModel {
        let browse = CatalogBrowseAccess(catalog: catalog ?? MediaCatalog(release), read: { _ in throw CatalogScreenIssue.unavailable },
            downloadIdentity: { _, request in
                try DownloadIdentity(downloadID: DownloadID(rawValue: request.operation.attemptID.rawValue),
                    requestFingerprint: DownloadRequestFingerprint(digest: Self.digest(3)))
            }, clock: clock, deadline: { deadline })
        let media = AppMediaAccess(read: read ?? { request in content(request, action: action) },
            readImage: image, handoff: handoff, openWebsite: open)
        return AppMediaModel(catalog: browse, access: media, decide: decide, current: { selected.value })
    }

    func failure(_ code: FailureCode, phase: FailurePhase = .observing, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: FailureClassification(domain: .artifact, code: code, phase: phase,
            retry: .never, effectCertainty: certainty, recoveryAction: .none), scope: presentation.context.scope)
    }

    func answer(_ request: DecisionRequest, choice: DecisionChoice = .approve, mismatched: Bool = false) -> DecisionAnswer {
        DecisionAnswer(requestID: mismatched ? DecisionID(rawValue: UUID()) : request.id, operationID: request.operationID,
            attemptID: request.attemptID, generations: request.generations, choice: choice)
    }

    func installed(foreignSource: Bool = false, staleDevice: Bool = false) throws -> AppInstalledStateSnapshot {
        let media = presentation.context
        let device = try XCTUnwrap(media.scope.deviceID)
        let key = InstalledApplicationKey(deviceID: device,
            effectiveBundleID: EffectiveBundleID(rawValue: "org.example.media-fixture.effective"))
        let scope = try Scope(installationID: media.scope.installationID, deviceID: device, appID: .installed(key),
            sourceID: foreignSource ? otherRelease.catalogRevision.sourceID : app.key.sourceID)
        let date = Date(timeIntervalSince1970: 1_723_234_892)
        let evidence = RedactedEvidence(level: .independentlyObserved)
        let record = try InstalledApplicationRecord(installedApplicationID: InstalledAppID(rawValue: UUID()),
            key: key, revision: InstalledApplicationRevision(rawValue: 1), scope: scope,
            mainBundlePath: BundleRelativePath(rawValue: "Payload/Fixture.app"), originalMainBundleID: app.key.originalBundleID,
            extensions: [], releaseID: release.id, profileBindings: [], version: "1.0", installedAt: date,
            activity: .active, evidence: evidence)
        return try AppInstalledStateSnapshot(operationID: OperationID(rawValue: UUID()), scope: scope,
            generations: staleDevice ? ContextGenerations(device: DeviceGeneration(rawValue: 2)) : media.generations,
            key: key, presence: .present, currentRecord: record, lastKnownGoodRecord: record,
            observedAt: date, evidence: evidence)
    }

    private static func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }

    private static func release(_ app: SourceApplication) throws -> ReleaseDescriptor {
        try ReleaseDescriptor(id: ReleaseID(rawValue: UUID()), sourceAppID: app.id, sourceApplication: app.key,
            track: ReleaseTrackID(rawValue: "stable"), version: ReleaseVersion(rawValue: "1.0"), build: nil,
            platform: ReleasePlatformID(rawValue: "ios"), descriptorDigest: ArtifactDescriptorDigest(digest: digest(4)),
            catalogRevision: app.revision, artifactURL: XCTUnwrap(URL(string: "https://media.invalid/fixture.ipa")),
            contentDigest: ArtifactContentDigest(digest: digest(5)), expectedByteCount: 512,
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion("15.0")), feedOrder: 1)
    }
}

import Foundation
import Combine
import ImageIO
import UniformTypeIdentifiers
import ByStoreDomain

/// The foreground catalog detail and the owner observations from which it was built.
struct AppMediaPresentation: Hashable, Sendable, CustomStringConvertible {
    let id: UUID
    let scene: IdentityDecisionScene
    let context: CatalogBrowseContext
    let application: SourceApplication
    let releases: [ReleaseDescriptor]
    let trust: SourceTrustChoice
    let isCurrent: Bool

    var description: String { "AppMediaPresentation(<redacted>)" }
}

struct AppMediaReadRequest: Hashable, Sendable {
    let presentation: AppMediaPresentation
    let context: CatalogRequestContext
}

struct AppMediaReleaseNote: Sendable {
    let release: ReleaseDescriptor
    let text: CatalogText
}

struct AppMediaNewsSupplement: Equatable, Sendable, CustomStringConvertible {
    let item: CatalogNewsItem
    let image: CatalogArtwork?
    let linkedApplication: AppMediaLinkedApplication?
    let action: AppMediaLinkedAction?

    var description: String { "AppMediaNewsSupplement(<redacted>)" }
}

struct AppMediaLinkedApplication: Equatable, Sendable, CustomStringConvertible {
    let id: SourceAppID
    let key: SourceApplicationKey
    let revision: CatalogRevision
    let name: CatalogText

    init(_ application: SourceApplication) {
        id = application.id
        key = application.key
        revision = application.revision
        name = application.name
    }

    var description: String { "AppMediaLinkedApplication(<redacted>)" }
}

enum AppMediaLinkedAction: Equatable, Sendable {
    case install(ReleaseDescriptor)
    case open(AppInstalledStateSnapshot)
}

enum AppMediaFreshness: Equatable, Sendable {
    case current, retained
}

/// The composition supplies the companions that the public Catalog DTOs do not store.
struct AppMediaReadResult: Sendable {
    let request: AppMediaReadRequest
    let notes: [AppMediaReleaseNote]
    let news: [AppMediaNewsSupplement]
    let freshness: AppMediaFreshness
}

enum AppMediaImageSubject: Hashable, Sendable, CustomStringConvertible {
    case screenshot(index: Int, artwork: CatalogArtwork)
    case news(item: CatalogNewsItem, artwork: CatalogArtwork)

    var artwork: CatalogArtwork {
        switch self {
        case .screenshot(_, let artwork), .news(_, let artwork): artwork
        }
    }

    var accessibilityTitle: String {
        if let label = artwork.accessibilityLabel { return label.value }
        switch self {
        case .screenshot(let index, _): return "Screenshot \(index + 1)"
        case .news: return "News image"
        }
    }

    var description: String { "AppMediaImageSubject(<redacted>)" }
}

struct AppMediaImageRequest: Hashable, Sendable {
    let media: AppMediaReadRequest
    let subject: AppMediaImageSubject
    var maximumBytes: Int { AppMediaImage.maximumBytes }
}

struct AppMediaImageResult: Sendable, CustomStringConvertible {
    let request: AppMediaImageRequest
    let data: Data
    let freshness: AppMediaFreshness

    var description: String { "AppMediaImageResult(<redacted>)" }
}

struct AppMediaImage: Sendable, CustomStringConvertible {
    // At most a single decoded rendition is retained by the presentation.
    static let maximumBytes = 8 * 1_024 * 1_024
    static let maximumSourceSide = 8_192
    static let maximumSourcePixels = 16_777_216
    static let maximumPreviewSide = 2_048

    let pixels: CGImage
    let width: Int
    let height: Int
    let freshness: AppMediaFreshness

    init(data: Data, freshness: AppMediaFreshness) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), [.png, .jpeg, .heic, .webP].contains(type),
              Self.hasCompleteFrame(in: data, type: type),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= Self.maximumSourceSide, height <= Self.maximumSourceSide,
              width <= Self.maximumSourcePixels / height else { throw CatalogScreenIssue.invalid }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maximumPreviewSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              pixels.width <= Self.maximumPreviewSide, pixels.height <= Self.maximumPreviewSide,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw CatalogScreenIssue.invalid }
        self.pixels = pixels
        self.width = width
        self.height = height
        self.freshness = freshness
    }

    private static func hasCompleteFrame(in data: Data, type: UTType) -> Bool {
        // ImageIO may return a thumbnail and .statusComplete for a truncated PNG.
        // Require the standard terminal PNG chunk or JPEG marker before decoding those formats.
        switch type {
        case .png: return data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
        case .jpeg: return data.suffix(2).elementsEqual([255, 217])
        default: return true
        }
    }

    var description: String { "AppMediaImage(\(width) × \(height))" }
}

private actor AppMediaImageDecoder {
    func decode(_ data: Data, freshness: AppMediaFreshness) throws -> AppMediaImage {
        try Task.checkCancellation()
        return try AppMediaImage(data: data, freshness: freshness)
    }
}

/// Only a separately activated, absolute web destination can be submitted to the scene broker.
/// The URL remains exact for the handoff and only its encoded host and port are displayed.
struct AppMediaWebLink: Hashable, Sendable, CustomStringConvertible {
    let url: URL
    let origin: String

    init(_ url: URL) throws {
        guard url.baseURL == nil, url.absoluteString.utf8.count <= SourceURLIdentity.maximumURLUTF8Count,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.percentEncodedHost, !host.isEmpty,
              host.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                      || [45, 46, 58, 91, 93].contains(byte)
              }),
              parts.port.map({ (1...65_535).contains($0) }) ?? true,
              let identity = try? SourceURLIdentity(normalizing: url), identity.requestURL != nil else {
            throw CatalogScreenIssue.invalid
        }
        self.url = url
        self.origin = "https://" + host.lowercased() + (parts.port.map { ":\($0)" } ?? "")
    }

    var description: String { "AppMediaWebLink(<redacted>)" }
}

struct AppMediaMarkdown: Sendable, CustomStringConvertible {
    static let maximumLinks = 32
    static let maximumRuns = 1_024

    let text: AttributedString
    let links: [AppMediaWebLink]

    init(_ content: CatalogText) throws {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard let parsed = try? AttributedString(markdown: content.value, options: options) else {
            self.text = AttributedString(content.value)
            self.links = []
            return
        }
        guard parsed.runs.count <= Self.maximumRuns else { throw CatalogScreenIssue.invalid }
        var safeText = AttributedString()
        var links: [AppMediaWebLink] = []
        var seen: Set<AppMediaWebLink> = []
        for run in parsed.runs {
            // Copy text and formatting only. Links, images and custom attributes never reach Text.
            var fragment = AttributedString(String(parsed.characters[run.range]))
            if let intent = run.inlinePresentationIntent {
                fragment.inlinePresentationIntent = intent.intersection([.emphasized, .stronglyEmphasized, .code, .strikethrough])
            }
            safeText.append(fragment)
            if let url = run.link, let link = try? AppMediaWebLink(url), seen.insert(link).inserted {
                guard links.count < Self.maximumLinks else { throw CatalogScreenIssue.invalid }
                links.append(link)
            }
        }
        self.text = safeText
        self.links = links
    }

    var description: String { "AppMediaMarkdown(<redacted>)" }
}

enum AppMediaDocument: Hashable, Sendable {
    case release(ReleaseID)
    case news(CatalogText)
}

struct AppMediaLinkedRequest: Hashable, Sendable {
    let read: AppMediaReadRequest
    let item: CatalogNewsItem
    let target: SourceApplicationKey
    let revision: CatalogRevision
}

enum AppMediaHandoff: Sendable, CustomStringConvertible {
    case install(AcquisitionSpec, SelectionContext)
    case open(InstalledApplicationRevisionBinding, SelectionContext)

    var description: String { "AppMediaHandoff(<redacted>)" }
}

enum AppMediaLinkedReceipt: Sendable {
    case submitted(AppMediaLinkedRequest, OperationHandle)
    case opened(AppMediaLinkedRequest)
}

/// Controlled adapters for M09 metadata, M08 image borrowers, and the composed action owners.
/// A cache adapter returns bounded bytes it already owns. The view receives neither a path nor a lease.
struct AppMediaAccess: Sendable {
    let read: @Sendable (AppMediaReadRequest) async throws -> AppMediaReadResult
    let readImage: @Sendable (AppMediaImageRequest) async throws -> AppMediaImageResult
    let handoff: (@Sendable (AppMediaLinkedRequest, AppMediaHandoff) async throws -> AppMediaLinkedReceipt)?
    let openWebsite: (@MainActor @Sendable (URL) async throws -> Bool)?
}

enum AppMediaActionStatus: Equatable {
    case idle, awaitingChoice, contactingOwner, opened, submitted(OperationHandle)
    case failed(CatalogScreenIssue), reconcile(CatalogScreenIssue)

    var blocksAction: Bool {
        switch self {
        case .awaitingChoice, .contactingOwner, .submitted, .reconcile: true
        default: false
        }
    }
}

@MainActor
final class AppMediaModel: ObservableObject {
    @Published private(set) var presentation: AppMediaPresentation?
    @Published private(set) var status: CatalogReadPhase = .inactive
    @Published private(set) var content: AppMediaReadResult?
    @Published private(set) var document: AppMediaDocument?
    @Published private(set) var markdown: AppMediaMarkdown?
    @Published private(set) var documentIssue: CatalogScreenIssue?
    @Published private(set) var imageSubject: AppMediaImageSubject?
    @Published private(set) var image: AppMediaImage?
    @Published private(set) var imageStatus: CatalogReadPhase = .inactive
    @Published private(set) var actionStatus: AppMediaActionStatus = .idle

    private let catalog: CatalogBrowseAccess?
    private let access: AppMediaAccess?
    private let decide: CatalogDecisionRequest?
    private let current: @MainActor () -> AppMediaPresentation?
    private let imageDecoder = AppMediaImageDecoder()
    private var documentToken = UUID()
    private var readToken = UUID()
    private var imageToken = UUID()
    private var actionToken = UUID()
    private var actionOrigin: AppMediaPresentation?
    private var readTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var decisionValidity: IdentityDecisionValidity?

    init(catalog: CatalogBrowseAccess?, access: AppMediaAccess?, decide: CatalogDecisionRequest?,
         current: @escaping @MainActor () -> AppMediaPresentation?) {
        self.catalog = catalog
        self.access = access
        self.decide = decide
        self.current = current
    }

    var canHandoff: Bool { access?.handoff != nil }

    @discardableResult
    func synchronize() -> Task<Void, Never>? {
        let next = current()
        guard next != presentation else { return nil }
        readToken = UUID()
        readTask?.cancel()
        retireDecision()
        if let next, let origin = actionOrigin,
           (next.id != origin.id || next.scene != origin.scene || next.context != origin.context) {
            // Detach from an already dispatched operation. Its owner still settles the original request.
            actionToken = UUID()
            actionOrigin = nil
            actionTask = nil
            actionStatus = .idle
        }
        let previous = presentation
        presentation = next
        // Previously accepted content may remain visible across freshness changes only.
        if previous?.application != next?.application || previous?.context != next?.context
            || previous?.id != next?.id || previous?.scene != next?.scene {
            content = nil
            document = nil
            markdown = nil
            documentIssue = nil
            closeImage()
        } else {
            imageToken = UUID()
            imageTask?.cancel()
            if imageStatus == .loading { imageStatus = .failed(.stale) }
            if previous?.releases != next?.releases, case .release = document { refreshDocument() }
        }
        return reload()
    }

    func disappear() {
        readToken = UUID()
        readTask?.cancel()
        retireDecision()
        closeImage()
        presentation = nil
        content = nil
        document = nil
        markdown = nil
        documentIssue = nil
        status = .inactive
    }

    @discardableResult
    func reload() -> Task<Void, Never>? {
        guard let presentation, live(presentation), let access, let catalog else {
            status = .failed(.unavailable)
            return nil
        }
        readTask?.cancel()
        retireDecision()
        let token = UUID()
        readToken = token
        status = .loading
        let task = Task { @MainActor [weak self] in
            guard let self, self.live(presentation), self.readToken == token else { return }
            do {
                let request = try self.request(presentation, catalog: catalog)
                let result = try await access.read(request)
                guard self.live(presentation), self.readToken == token else { return }
                try Self.check(request.context.deadline, clock: catalog.clock)
                try Self.validate(result, for: request)
                if self.content != nil, result.freshness == .retained {
                    self.status = .failed(.offline)
                } else {
                    self.content = result
                    if let imageSubject = self.imageSubject, !self.contains(imageSubject, in: presentation) { self.closeImage() }
                    self.refreshDocument()
                    self.status = .ready
                }
            } catch {
                guard self.live(presentation), self.readToken == token else { return }
                self.status = .failed(CatalogScreenIssue(error))
            }
        }
        readTask = task
        return task
    }

    var visibleNotes: [AppMediaReleaseNote] {
        guard let presentation else { return [] }
        return content?.notes.filter { presentation.releases.contains($0.release) } ?? []
    }

    func note(for release: ReleaseID) -> AppMediaReleaseNote? {
        visibleNotes.first { $0.release.id == release }
    }

    func news(for item: CatalogText) -> AppMediaNewsSupplement? {
        content?.news.first { $0.item.identifier == item }
    }

    func selectDocument(_ requested: AppMediaDocument?) {
        guard let presentation, live(presentation), requested != document else { return }
        retireDecision()
        if case .news = imageSubject { closeImage() }
        documentToken = UUID()
        document = requested
        refreshDocument()
    }

    private func refreshDocument() {
        let text: CatalogText?
        switch document {
        case .release(let id): text = note(for: id)?.text
        case .news(let id): text = presentation?.application.news.first { $0.identifier == id }?.body
        case nil: text = nil
        }
        do {
            markdown = try text.map(AppMediaMarkdown.init)
            documentIssue = nil
        } catch {
            markdown = nil
            documentIssue = CatalogScreenIssue(error)
        }
    }

    @discardableResult
    func showImage(_ subject: AppMediaImageSubject) -> Task<Void, Never>? {
        guard let presentation, live(presentation), self.contains(subject, in: presentation),
              let catalog, let access else { imageStatus = .failed(.unavailable); return nil }
        imageTask?.cancel()
        if imageSubject != subject { image = nil }
        imageSubject = subject
        let token = UUID()
        imageToken = token
        imageStatus = .loading
        let task = Task { @MainActor [weak self] in
            guard let self, self.live(presentation), self.imageToken == token else { return }
            do {
                let request = AppMediaImageRequest(media: try self.request(presentation, catalog: catalog), subject: subject)
                let result = try await access.readImage(request)
                guard self.live(presentation), self.imageToken == token, self.contains(subject, in: presentation) else { return }
                try Self.check(request.media.context.deadline, clock: catalog.clock)
                guard result.request == request else { throw CatalogScreenIssue.stale }
                let freshness: AppMediaFreshness = presentation.isCurrent ? result.freshness : .retained
                let decoded = try await self.imageDecoder.decode(result.data, freshness: freshness)
                guard self.live(presentation), self.imageToken == token, self.contains(subject, in: presentation) else { return }
                try Self.check(request.media.context.deadline, clock: catalog.clock)
                if self.image != nil, freshness == .retained {
                    self.imageStatus = .failed(.offline)
                } else {
                    self.image = decoded
                    self.imageStatus = .ready
                }
            } catch {
                guard self.live(presentation), self.imageToken == token else { return }
                self.imageStatus = .failed(CatalogScreenIssue(error))
            }
        }
        imageTask = task
        return task
    }

    func closeImage() {
        imageToken = UUID()
        imageTask?.cancel()
        imageTask = nil
        imageSubject = nil
        image = nil
        imageStatus = .inactive
    }

    func documentLinks() -> [AppMediaWebLink] {
        let inline = markdown?.links ?? []
        guard case .news(let identifier) = document,
              let url = presentation?.application.news.first(where: { $0.identifier == identifier })?.link,
              let article = try? AppMediaWebLink(url), !inline.contains(article) else { return inline }
        return [article] + inline
    }

    func canReviewWebsite(_ link: AppMediaWebLink, document origin: AppMediaDocument? = nil) -> Bool {
        guard let presentation, canAct(presentation), catalog != nil, decide != nil, access?.openWebsite != nil else { return false }
        return allows(link, from: origin)
    }

    @discardableResult
    func reviewWebsite(_ link: AppMediaWebLink, document origin: AppMediaDocument? = nil) -> Task<Void, Never>? {
        guard canReviewWebsite(link, document: origin), let presentation,
              let catalog, let decide, let open = access?.openWebsite else { return nil }
        let token = UUID()
        actionToken = token
        actionOrigin = presentation
        let validity = IdentityDecisionValidity()
        decisionValidity = validity
        actionStatus = .awaitingChoice
        let task = Task { @MainActor [weak self] in
            guard let self, self.actionToken == token else { return }
            defer { self.finishAction(token) }
            var ownerCalled = false
            do {
                guard self.live(presentation) else { throw CatalogScreenIssue.stale }
                let read = try self.request(presentation, catalog: catalog)
                let request = try DecisionRequest(id: DecisionID(rawValue: UUID()),
                    operationID: read.context.operation.operationID, attemptID: read.context.operation.attemptID,
                    generations: read.context.generations, deadline: read.context.deadline, choices: [.approve, .reject])
                let answer = try await decide(request, .visitExternal(origin: link.origin), presentation.scene, validity)
                guard self.live(presentation), self.actionToken == token, validity.isCurrent,
                      self.allows(link, from: origin) else { throw CatalogScreenIssue.stale }
                try Self.check(read.context.deadline, clock: catalog.clock)
                guard try request.validate(answer, in: DecisionValidationContext(operationID: request.operationID,
                    attemptID: request.attemptID, generations: read.context.generations), at: catalog.clock.now()) == .approve else {
                    throw CatalogScreenIssue.refused
                }
                self.decisionValidity = nil
                self.actionStatus = .contactingOwner
                ownerCalled = true
                let accepted = try await open(link.url)
                if self.actionToken == token { self.actionStatus = accepted ? .opened : .failed(.unavailable) }
            } catch { self.record(error, token: token, ownerCalled: ownerCalled) }
        }
        actionTask = task
        return task
    }

    func canUseLinkedAction(_ supplement: AppMediaNewsSupplement) -> Bool {
        guard let presentation, canAct(presentation), canHandoff,
              status == .ready, content?.freshness == .current,
              document == .news(supplement.item.identifier), news(for: supplement.item.identifier) == supplement else { return false }
        switch supplement.action {
        case .install(let release):
            return presentation.trust == .metadataAndReleaseSelection
                && presentation.context.scope.deviceID != nil && presentation.context.generations.device != nil
                && release.key.platform == presentation.context.platform
                && release.operatingSystems.contains(presentation.context.operatingSystem)
                && release.artifactURL.scheme?.lowercased() == "https"
        case .open: return true
        case nil: return false
        }
    }

    @discardableResult
    func followNews(_ supplement: AppMediaNewsSupplement) -> Task<Void, Never>? {
        guard let presentation, canUseLinkedAction(supplement), let catalog, let handoff = access?.handoff,
              let target = supplement.linkedApplication, let intent = supplement.action else { return nil }
        let token = UUID()
        actionToken = token
        actionOrigin = presentation
        actionStatus = .contactingOwner
        let expectedRead = readToken
        let expectedDocument = documentToken
        let task = Task { @MainActor [weak self] in
            guard let self, self.actionToken == token else { return }
            defer { self.finishAction(token) }
            var ownerCalled = false
            do {
                guard self.live(presentation) else { throw CatalogScreenIssue.stale }
                let read = try self.request(presentation, catalog: catalog)
                let request = AppMediaLinkedRequest(read: read, item: supplement.item, target: target.key, revision: target.revision)
                let context = try presentation.context.request(source: target.revision, application: target.key,
                    operation: read.context.operation, deadline: read.context.deadline)
                let transfer: AppMediaHandoff
                switch intent {
                case .install(let release):
                    let compatibility = try TargetCompatibility(sourceApplication: target.key,
                        operatingSystem: presentation.context.operatingSystem, platform: presentation.context.platform,
                        catalogRevision: target.revision, context: context, download: catalog.downloadIdentity(release, context))
                    let selected = try await catalog.catalog.select(release.id, target: compatibility)
                    guard self.live(presentation), self.actionToken == token else { throw CatalogScreenIssue.stale }
                    guard selected == (try release.select(for: compatibility, at: catalog.clock.now())) else {
                        throw CatalogScreenIssue.invalid
                    }
                    let selection = try Self.selection(.catalog(key: target.key, releaseID: release.id), scope: context.scope, read: read)
                    transfer = .install(selected, selection)
                case .open(let state):
                    guard let record = state.currentRecord else { throw CatalogScreenIssue.unavailable }
                    let binding = InstalledApplicationRevisionBinding(installedApplicationID: record.installedApplicationID,
                        key: record.key, revision: record.revision)
                    let selection = try Self.selection(.installed(id: binding.installedApplicationID, key: binding.key,
                        revision: binding.revision), scope: record.scope, read: read)
                    transfer = .open(binding, selection)
                }
                guard self.live(presentation), self.actionToken == token, self.status == .ready,
                      self.readToken == expectedRead, self.documentToken == expectedDocument,
                      self.content?.freshness == .current, self.document == .news(supplement.item.identifier),
                      self.news(for: supplement.item.identifier) == supplement else { throw CatalogScreenIssue.stale }
                try Self.check(read.context.deadline, clock: catalog.clock)
                ownerCalled = true
                let receipt = try await handoff(request, transfer)
                guard self.actionToken == token else { return }
                switch (transfer, receipt) {
                case (.install, .submitted(let returned, let handle))
                    where returned == request && handle.operationID == context.operation.operationID:
                    self.actionStatus = .submitted(handle)
                case (.open, .opened(let returned)) where returned == request:
                    self.actionStatus = .opened
                default: throw CatalogScreenIssue.unverified
                }
            } catch { self.record(error, token: token, ownerCalled: ownerCalled) }
        }
        actionTask = task
        return task
    }

    private func live(_ expected: AppMediaPresentation) -> Bool {
        !Task.isCancelled && presentation == expected && current() == expected
    }

    private func canAct(_ expected: AppMediaPresentation) -> Bool {
        live(expected) && expected.isCurrent && actionTask == nil && !actionStatus.blocksAction
    }

    private func allows(_ link: AppMediaWebLink, from origin: AppMediaDocument?) -> Bool {
        if let origin {
            guard origin == document else { return false }
            if case .release = origin, status != .ready || content?.freshness != .current { return false }
            return documentLinks().contains(link)
        }
        return presentation?.application.websiteURL == link.url
    }

    private func contains(_ subject: AppMediaImageSubject, in selection: AppMediaPresentation) -> Bool {
        switch subject {
        case .screenshot(let index, let artwork):
            selection.application.screenshots.indices.contains(index) && selection.application.screenshots[index] == artwork
        case .news(let item, let artwork):
            document == .news(item.identifier) && news(for: item.identifier)?.item == item
                && news(for: item.identifier)?.image == artwork
        }
    }

    private func retireDecision() {
        guard let decisionValidity else { return }
        decisionValidity.invalidate()
        self.decisionValidity = nil
        actionToken = UUID()
        actionTask?.cancel()
        actionTask = nil
        actionStatus = .idle
    }

    private func finishAction(_ token: UUID) {
        guard actionToken == token else { return }
        actionTask = nil
        decisionValidity = nil
    }

    private func record(_ error: any Error, token: UUID, ownerCalled: Bool) {
        guard actionToken == token else { return }
        let issue = error is DecisionValidationError ? CatalogScreenIssue.stale : CatalogScreenIssue(error)
        if ownerCalled {
            actionStatus = .reconcile(issue)
        } else {
            actionStatus = .failed(issue)
        }
    }

    private func request(_ selection: AppMediaPresentation, catalog: CatalogBrowseAccess) throws -> AppMediaReadRequest {
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        let deadline = try catalog.deadline()
        try Self.check(deadline, clock: catalog.clock)
        return AppMediaReadRequest(presentation: selection, context: try selection.context.request(
            source: selection.application.revision, application: selection.application.key, operation: operation, deadline: deadline))
    }

    private static func selection(_ selection: ApplicationSelection, scope: Scope, read: AppMediaReadRequest) throws -> SelectionContext {
        try SelectionContext(scope: scope, selectedApplications: [selection],
            configurationRevision: read.presentation.context.configuration.revision,
            generations: read.context.generations, interactionPolicy: .foreground, deadline: read.context.deadline)
    }

    private static func check(_ deadline: MonotonicDeadline, clock: any MonotonicClock) throws {
        try Task.checkCancellation()
        guard !deadline.isExpired(at: clock.now()) else { throw CatalogScreenIssue.expired }
    }

    private static func validate(_ result: AppMediaReadResult, for request: AppMediaReadRequest) throws {
        guard result.request == request else { throw CatalogScreenIssue.stale }
        let presentation = request.presentation
        let application = presentation.application
        guard result.notes.count <= min(presentation.releases.count, Int(ReleaseQuery.maximumResults)),
              result.news.count <= application.news.count,
              Set(result.notes.map(\.release.id)).count == result.notes.count,
              Set(result.news.map(\.item.identifier)).count == result.news.count,
              result.notes.allSatisfy({ presentation.releases.contains($0.release) }),
              result.notes.reduce(0, { $0 + $1.text.value.utf8.count })
                  + result.news.reduce(0, { $0 + ($1.linkedApplication?.name.value.utf8.count ?? 0) }) <= 1_048_576,
              result.news.allSatisfy({ item in
                  application.news.contains(item.item) && Self.validNews(item, in: presentation)
              }) else { throw CatalogScreenIssue.invalid }
    }

    private static func validNews(_ supplement: AppMediaNewsSupplement, in presentation: AppMediaPresentation) -> Bool {
        guard let linked = supplement.linkedApplication else { return supplement.action == nil }
        guard linked.revision == presentation.application.revision else { return false }
        switch supplement.action {
        case .install(let release):
            return release.sourceAppID == linked.id && release.key.sourceApplication == linked.key
                && release.catalogRevision == linked.revision
        case .open(let state):
            guard let record = state.currentRecord, state.presence == .present, record.activity == .active else { return false }
            let scope = presentation.context.scope
            return state.generations == presentation.context.generations && state.scope.deviceID == scope.deviceID
                && record.scope.installationID == scope.installationID && record.scope.accountID == scope.accountID
                && record.scope.teamID == scope.teamID && record.scope.deviceID == scope.deviceID
                && record.scope.sourceID == linked.key.sourceID && record.originalMainBundleID == linked.key.originalBundleID
        case nil: return true
        }
    }
}

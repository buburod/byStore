import SwiftUI
import ByStoreDomain

struct CatalogView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: CatalogPresentationModel
    @State private var sourceURL = ""
    @State private var showingNews = false
    @State private var trust: SourceTrustChoice = .metadataOnly
    private let context: CatalogBrowseContext?
    private let access: CatalogBrowseAccess?
    private let media: AppMediaAccess?
    private let decide: CatalogDecisionRequest?
    private let newsOwner: CatalogComposition?
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    private let selectedRelease: (@MainActor @Sendable (AcquisitionSpec) -> Void)?

    init(context: CatalogBrowseContext?, access: CatalogBrowseAccess?, decide: CatalogDecisionRequest? = nil,
         media: AppMediaAccess? = nil, newsOwner: CatalogComposition? = nil,
         selectedRelease: (@MainActor @Sendable (AcquisitionSpec) -> Void)? = nil, scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) {
        self.context = context
        self.access = access
        self.media = media
        self.decide = decide
        self.newsOwner = newsOwner
        self.scene = scene
        self.selectedRelease = selectedRelease
        _model = StateObject(wrappedValue: CatalogPresentationModel(access: access, scene: scene, decide: decide))
    }

    var body: some View {
        Group {
            if let presented = model.applicationPresentation, context == model.context {
                // Keep the detail beneath the originating scene's decision presenter.
                CatalogApplicationDetail(model: model, presentation: presented, access: access, media: media, decide: decide)
                    .id(presented.id)
                    .navigationTitle("App Details")
                    .navigationBarTitleDisplayMode(.inline)
            } else {
                browse
            }
        }
        .task(id: context) {
            if scenePhase == .active { model.appear(context) }
        }
        .onChange(of: model.frozen) { frozen in
            if let frozen, context == model.context { selectedRelease?(frozen) }
        }
        .onChange(of: context) { _ in
            showingNews = false
            sourceURL = ""
            trust = .metadataOnly
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.appear(context) }
            else { model.disappear() }
        }
        .sheet(isPresented: $showingNews) {
            if let newsOwner {
                CatalogNewsView(owner: newsOwner, decide: decide, scene: scene,
                                openApplication: { await model.openNewsApplication($0) })
            }
        }
        .onDisappear {
            model.disappear()
            sourceURL = ""
        }
    }

    private var browse: some View {
        let search = Binding(get: { model.searchText }, set: model.searchAction())
        return List {
            if context == nil {
                Label("The catalog is unavailable.", systemImage: "books.vertical")
                    .accessibilityIdentifier("catalog-context-unavailable")
            } else if context == model.context {
                if newsOwner != nil {
                    Button { showingNews = true } label: { Label("News", systemImage: "newspaper") }
                        .accessibilityIdentifier("catalog-news")
                }
                browseControls
                status
                if let snapshot = model.snapshot {
                    collection("Featured", keys: snapshot.featured, snapshot: snapshot)
                    collection("Recently updated", keys: snapshot.recentlyUpdated, snapshot: snapshot)
                    Section("Browse apps") {
                        if snapshot.applications.isEmpty, model.phase == .ready {
                            Text(model.criteria.search == nil ? "No apps in this selection." : "No apps match this search.")
                        }
                        ForEach(snapshot.applications, id: \.key) { app in
                            row(app, source: snapshot.source(app.key.sourceID))
                        }
                    }
                    sources(snapshot.sources)
                    addSource
                }
            } else {
                ProgressView("Opening catalog")
            }
        }
        .navigationTitle("Browse")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: search, prompt: "Search apps")
        .accessibilityIdentifier("catalog-browse")
    }

    private var browseControls: some View {
        let change = model.queryAction()
        let current = model.criteria
        return Section("Filter apps") {
            Picker("Source", selection: Binding(get: { current.source }, set: { source in
                var next = model.criteria
                next.source = source
                next.category = nil
                change(next)
            })) {
                Text("All Sources").tag(nil as SourceID?)
                ForEach(model.snapshot?.sources ?? []) { source in
                    Text(verbatim: source.name.value).tag(Optional(source.id))
                }
            }
            Picker("Category", selection: Binding(get: { current.category }, set: { category in
                var next = model.criteria
                next.category = category
                change(next)
            })) {
                Text("All Categories").tag(nil as CatalogText?)
                ForEach(model.snapshot?.categories ?? []) { category in
                    Text(verbatim: category.name.value).tag(Optional(category.id))
                }
            }
            Picker("Sort", selection: Binding(get: { current.sort }, set: { sort in
                var next = model.criteria
                next.sort = sort
                change(next)
            })) {
                ForEach(CatalogSort.allCases, id: \.self) { sort in Text(sort.title).tag(sort) }
            }
            if let issue = model.searchIssue {
                Text(issue == .tooLong ? "The search text is too long." : "Use plain text to search.")
                    .foregroundColor(.secondary)
            }
        }
    }

    private var status: some View {
        let reload = model.reloadAction()
        return Section {
            switch model.phase {
            case .inactive: EmptyView()
            case .loading: ProgressView("Loading catalog")
            case .ready: EmptyView()
            case .failed(let issue): Text(issue.message).accessibilityIdentifier("catalog-read-error")
            }
            if model.snapshot != nil, model.phase != .ready {
                Text("Previous catalog results").foregroundColor(.secondary)
            }
            if model.phase != .loading {
                Button("Reload Browse", action: reload)
                    .disabled(model.searchIssue != nil)
                    .accessibilityIdentifier("catalog-reload")
            }
            actionStatus
        }
    }

    @ViewBuilder
    private var actionStatus: some View {
        switch model.actionStatus {
        case .idle: EmptyView()
        case .awaitingChoice: Text("Waiting for your source decision")
        case .contactingOwner: ProgressView("Waiting for the catalog owner")
        case .added: Text("The catalog owner confirmed the source was added.")
        case .removed(let receipt):
            Text("The catalog owner confirmed the source was removed.")
            LabeledCatalogValue("Installed associations kept", receipt.retainedInstalledAssociations.formatted())
            LabeledCatalogValue("Active leases kept", receipt.retainedLeases.formatted())
        case .refreshed: Text("The catalog owner confirmed the refresh.")
        case .failed(let issue): Text(issue.message)
        case .reconcile(let issue):
            Text(issue.message)
            Text("Review the original operation before trying another source change.").foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func collection(_ title: LocalizedStringKey, keys: [SourceApplicationKey], snapshot: CatalogBrowseSnapshot) -> some View {
        if !keys.isEmpty {
            Section(title) {
                ForEach(keys, id: \.self) { key in
                    if let app = snapshot.application(key) { row(app, source: snapshot.source(key.sourceID)) }
                }
            }
        }
    }

    private func row(_ app: SourceApplication, source: CatalogBrowseSource?) -> some View {
        Button(action: model.applicationAction(app.key)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: app.name.value)
                if let developer = app.developer { Text(verbatim: developer.value).foregroundColor(.secondary) }
                if let source {
                    Text(verbatim: source.name.value).font(.caption).foregroundColor(.secondary)
                    if source.observation.freshness == .stale {
                        Text("Previous source data").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .accessibilityHint("Shows this app and its releases from the displayed source.")
    }

    private func sources(_ sources: [CatalogBrowseSource]) -> some View {
        Section("Sources") {
            if sources.isEmpty { Text("No sources configured.") }
            ForEach(sources) { source in
                let refresh = model.refreshAction(source)
                let remove = model.removeAction(source)
                DisclosureGroup(source.name.value) {
                    LabeledCatalogValue("Source access", source.trust.catalogTitle)
                    switch source.observation.freshness {
                    case .current:
                        Text(model.phase == .ready ? "Current source observation" : "Previous source observation")
                    case .stale: Text("Previous source data")
                    case .unavailable: Text("Source unavailable")
                    }
                    if let failure = source.observation.lastFailure {
                        Text(CatalogScreenIssue(failure).message).foregroundColor(.secondary)
                    }
                    Button("Refresh Source") { _ = refresh() }
                        .disabled(source.observation.lastGoodRevision == nil || model.actionStatus.blocksMutation)
                    if model.hasDecisionPresenter {
                        DecisionOriginButton("Review Source Removal", role: .destructive) { _ = remove() }
                            .disabled(model.phase != .ready || source.observation.lastGoodRevision == nil
                                      || model.actionStatus.blocksMutation)
                    }
                }
            }
            if !sources.isEmpty, !model.hasDecisionPresenter {
                Text("Source removal is unavailable in this session.").foregroundColor(.secondary)
            }
        }
    }

    private var addSource: some View {
        Section("Add a source") {
            TextField("Source URL", text: $sourceURL)
                .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                .accessibilityIdentifier("catalog-source-url")
                .onChange(of: sourceURL) { _ in model.clearPreview() }
            Button("Preview Source") { model.previewSource(sourceURL) }
                .disabled(sourceURL.isEmpty || model.actionStatus.blocksMutation)
            switch model.previewPhase {
            case .loading: ProgressView("Checking source")
            case .failed(let issue): Text(issue.message)
            default: EmptyView()
            }
            if let preview = model.preview {
                if let original = CatalogPresentationModel.displayOrigin(preview.requestIdentity) {
                    LabeledCatalogValue("Requested origin", original)
                }
                if preview.requestIdentity != preview.finalIdentity,
                   let final = CatalogPresentationModel.displayOrigin(preview.finalIdentity) {
                    LabeledCatalogValue("Final origin", final)
                }
                ForEach(preview.validation.issues, id: \.self) { issue in
                    LabeledCatalogValue(issue.severity == .blocking ? "Blocking issue" : "Warning", issue.code.catalogMessage)
                }
                if preview.validation.isAdmissible, model.hasDecisionPresenter {
                    Picker("Source access", selection: $trust) {
                        Text("Metadata only").tag(SourceTrustChoice.metadataOnly)
                        Text("Metadata and release selection").tag(SourceTrustChoice.metadataAndReleaseSelection)
                    }
                    let add = model.addAction(preview, trust: trust)
                    DecisionOriginButton("Review Source Trust") { _ = add() }
                        .disabled(model.actionStatus.blocksMutation)
                } else if preview.validation.isAdmissible {
                    Text("Adding sources is unavailable in this session.").foregroundColor(.secondary)
                }
            }
        }
    }
}

private struct CatalogApplicationDetail: View {
    @ObservedObject var model: CatalogPresentationModel
    let presentation: CatalogApplicationPresentation
    @StateObject private var mediaModel: AppMediaModel

    init(model: CatalogPresentationModel, presentation: CatalogApplicationPresentation,
         access: CatalogBrowseAccess?, media: AppMediaAccess?, decide: CatalogDecisionRequest?) {
        self.model = model
        self.presentation = presentation
        _mediaModel = StateObject(wrappedValue: AppMediaModel(catalog: access, access: media, decide: decide,
            current: { [weak model] in model?.mediaPresentation(for: presentation) }))
    }

    var body: some View {
        List {
            if model.applicationPresentation == presentation, let app = model.selectedApplication {
                Section {
                    Text(verbatim: app.name.value).font(.headline).accessibilityAddTraits(.isHeader)
                    if let developer = app.developer { LabeledCatalogValue("Developer", developer.value) }
                    if let source = model.snapshot?.source(app.key.sourceID) {
                        LabeledCatalogValue("Source", source.name.value)
                        LabeledCatalogValue("Source access", source.trust.catalogTitle)
                    }
                    LabeledCatalogValue("Bundle ID", app.key.originalBundleID.rawValue)
                    if let text = app.subtitle { Text(verbatim: text.value) }
                    if let text = app.localizedDescription { Text(verbatim: text.value) }
                }
                Section("Releases") {
                    let change = model.trackAction()
                    Picker("Release track", selection: Binding(get: { model.track }, set: { change($0) })) {
                        Text("All Tracks").tag(nil as ReleaseTrackID?)
                        ForEach(model.tracks, id: \.self) { track in Text(verbatim: track.rawValue).tag(Optional(track)) }
                    }
                    switch model.releasePhase {
                    case .loading: ProgressView("Loading releases")
                    case .failed(let issue): Text(issue.message)
                    case .ready:
                        if model.releases.isEmpty { Text("No releases in this selection.") }
                    case .inactive: EmptyView()
                    }
                    ForEach(model.releases, id: \.id) { release in releaseRow(release) }
                }
                if model.mediaPresentation(for: presentation) == mediaModel.presentation {
                    AppMediaView(media: mediaModel)
                }
            }
            Button("Close Details") { model.closeApplication(presentation) }
        }
        .accessibilityIdentifier("catalog-app-details")
        .task(id: model.mediaPresentation(for: presentation)) { mediaModel.synchronize() }
        .onDisappear { mediaModel.disappear() }
    }

    private func releaseRow(_ release: ReleaseDescriptor) -> some View {
        let select = model.selectAction(release)
        return VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: release.key.version.rawValue).font(.headline)
            if let build = release.key.build { LabeledCatalogValue("Build", build.rawValue) }
            LabeledCatalogValue("Track", release.key.trackID.rawValue)
            LabeledCatalogValue("Platform", release.key.platform.rawValue)
            if let minimum = release.operatingSystems.minimum { LabeledCatalogValue("Minimum OS", minimum.description) }
            if let maximum = release.operatingSystems.maximum { LabeledCatalogValue("Maximum OS", maximum.description) }
            if let published = release.publishedAt, published.timeIntervalSince1970.isFinite {
                LabeledCatalogValue("Published", published.formatted(date: .abbreviated, time: .omitted))
            }
            if let restriction = model.restriction(for: release) {
                Text(restriction.message).font(.footnote).foregroundColor(.secondary)
            }
            if model.selectingRelease == release.id {
                ProgressView("Selecting release")
            } else {
                Button("Select Release") { _ = select() }
                    .disabled(model.restriction(for: release) != nil || model.selectingRelease != nil)
            }
            if model.isFrozen(release) {
                Text("Release selected").font(.footnote).accessibilityIdentifier("catalog-release-selected")
            }
        }
    }
}

private struct LabeledCatalogValue: View {
    let title: LocalizedStringKey
    let detail: String

    init(_ title: LocalizedStringKey, _ detail: String) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline)
            Text(verbatim: detail).font(.footnote).foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension SourceTrustChoice {
    var catalogTitle: String {
        switch self {
        case .metadataOnly: String(localized: "Metadata only")
        case .metadataAndReleaseSelection: String(localized: "Metadata and release selection")
        case .blocked: String(localized: "Blocked")
        }
    }
}

private extension SourceValidationCode {
    var catalogMessage: String {
        switch self {
        case .unsupportedSchema: String(localized: "This source format is unsupported.")
        case .missingRequiredField: String(localized: "Required source information is missing.")
        case .malformedIdentifier: String(localized: "A source identifier is invalid.")
        case .duplicateIdentifier: String(localized: "The source contains duplicate identifiers.")
        case .invalidURL: String(localized: "The source contains an invalid address.")
        case .invalidDigest: String(localized: "An artifact digest is invalid.")
        case .invalidSize: String(localized: "An artifact size is invalid.")
        case .invalidOperatingSystemRange: String(localized: "An operating system range is invalid.")
        case .blockedSource: String(localized: "The catalog owner has blocked this source.")
        case .unsupportedPlatform: String(localized: "The source contains an unsupported platform.")
        case .unknownOptionalField: String(localized: "An optional field was unrecognized.")
        case .contentLimitExceeded: String(localized: "The source exceeds the accepted content limit.")
        }
    }
}

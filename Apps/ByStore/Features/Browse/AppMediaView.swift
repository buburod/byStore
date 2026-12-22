import SwiftUI
import ByStoreDomain

/// Catalog detail sections. Feed text is displayed as inert text and outgoing actions are buttons
/// that ask the model to validate the exact current subject before using the scene decision broker.
struct AppMediaView: View {
    @ObservedObject var media: AppMediaModel

    var body: some View {
        if let selection = media.presentation {
            website(selection)
            screenshots(selection.application.screenshots)
            releaseNotes
            news(selection.application.news)
            actionStatus
        }
    }

    @ViewBuilder
    private func website(_ selection: AppMediaPresentation) -> some View {
        if let url = selection.application.websiteURL {
            Section("Website") {
                if let link = try? AppMediaWebLink(url) {
                    linkButton(link, origin: nil)
                } else {
                    Text("This website address is unavailable.").foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func screenshots(_ screenshots: [CatalogArtwork]) -> some View {
        if !screenshots.isEmpty {
            Section("Screenshots") {
                ForEach(Array(screenshots.enumerated()), id: \.offset) { index, artwork in
                    imageButton(.screenshot(index: index, artwork: artwork))
                }
            }
        }
        if case .screenshot = media.imageSubject {
            Section("Screenshot preview") { imagePreview }
        }
    }

    @ViewBuilder
    private var releaseNotes: some View {
        Section("Release notes") {
            switch media.status {
            case .loading: ProgressView("Loading release notes")
            case .failed(let issue):
                Text(issue.message).foregroundColor(.secondary)
                Button("Reload Release Notes and News") { media.reload() }
            case .ready where media.visibleNotes.isEmpty: Text("No release notes are available.")
            default: EmptyView()
            }
            let notes = media.visibleNotes
            if !notes.isEmpty {
                if media.status != .ready || media.content?.freshness == .retained || media.presentation?.isCurrent == false {
                    Text("Previous release notes").foregroundColor(.secondary)
                }
                ForEach(notes, id: \.release.id) { note in
                    Button {
                        media.selectDocument(.release(note.release.id))
                    } label: {
                        Text(verbatim: note.release.key.version.rawValue)
                        Text(verbatim: note.release.key.trackID.rawValue).foregroundColor(.secondary)
                    }
                    .accessibilityHint("Shows the notes for this exact release.")
                }
            }
            if case .release = media.document { documentBody }
        }
    }

    @ViewBuilder
    private func news(_ articles: [CatalogNewsItem]) -> some View {
        if !articles.isEmpty {
            Section("News") {
                ForEach(articles, id: \.identifier) { item in
                    Button {
                        media.selectDocument(.news(item.identifier))
                    } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: item.title.value).font(.headline)
                            if let date = item.publishedAt, date.timeIntervalSince1970.isFinite {
                                Text(date, style: .date).font(.subheadline)
                            }
                        }
                    }
                    .accessibilityHint("Reads this news item.")
                    if media.document == .news(item.identifier) {
                        documentBody
                        let supplement = media.news(for: item.identifier)
                        if let artwork = supplement?.image {
                            imageButton(.news(item: item, artwork: artwork))
                            if case .news = media.imageSubject { imagePreview }
                        }
                        if let supplement, let linked = supplement.linkedApplication {
                            Text(verbatim: linked.name.value).font(.subheadline)
                            switch supplement.action {
                            case .install:
                                Button("Review Linked App Installation") { media.followNews(supplement) }
                                    .disabled(!media.canUseLinkedAction(supplement))
                            case .open:
                                Button("Open Linked App") { media.followNews(supplement) }
                                    .disabled(!media.canUseLinkedAction(supplement))
                            case nil:
                                Text("The linked app is currently unavailable.").foregroundColor(.secondary)
                            }
                        } else {
                            Text("No linked app is available.").foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var documentBody: some View {
        if let issue = media.documentIssue {
            Text(issue.message).foregroundColor(.secondary)
        } else if let markdown = media.markdown {
            Text(markdown.text)
                .textSelection(.enabled)
                .accessibilityIdentifier("catalog-media-document")
            ForEach(media.documentLinks(), id: \.self) { link in
                linkButton(link, origin: media.document)
            }
        }
    }

    private func linkButton(_ link: AppMediaWebLink, origin: AppMediaDocument?) -> some View {
        Button {
            media.reviewWebsite(link, document: origin)
        } label: {
            Label {
                VStack(alignment: .leading) {
                    Text("Review External Link")
                    Text(verbatim: link.origin).font(.caption).foregroundColor(.secondary)
                }
            } icon: { Image(systemName: "arrow.up.right.square").accessibilityHidden(true) }
        }
        .accessibilityHint("Shows the destination before leaving byStore.")
        .accessibilityIdentifier("catalog-media-external-link")
        .disabled(!media.canReviewWebsite(link, document: origin))
    }

    private func imageButton(_ subject: AppMediaImageSubject) -> some View {
        Button {
            media.showImage(subject)
        } label: {
            Label(subject.accessibilityTitle, systemImage: "photo")
        }
        .accessibilityHint("Shows a larger image and its dimensions.")
    }

    @ViewBuilder
    private var imagePreview: some View {
        if let subject = media.imageSubject {
            if let image = media.image {
                Image(image.pixels, scale: 1, label: Text(verbatim: subject.accessibilityTitle))
                    .resizable().scaledToFit()
                    .frame(maxWidth: 360, maxHeight: 520)
                    .accessibilityLabel(Text(verbatim: subject.accessibilityTitle))
                    .accessibilityIdentifier("catalog-media-image")
                Text("\(image.width) × \(image.height) pixels")
                    .accessibilityLabel("\(image.width) by \(image.height) pixels")
                if image.freshness == .retained || media.imageStatus != .ready {
                    Text("Previous cached image").foregroundColor(.secondary)
                }
            }
            switch media.imageStatus {
            case .loading: ProgressView("Loading image")
            case .failed(let issue):
                Text(issue.message).foregroundColor(.secondary)
                Button("Retry Image") { media.showImage(subject) }
            default: EmptyView()
            }
            Button("Close Image Preview") { media.closeImage() }
        }
    }

    @ViewBuilder
    private var actionStatus: some View {
        switch media.actionStatus {
        case .idle: EmptyView()
        case .awaitingChoice: Text("Waiting for your link decision")
        case .contactingOwner: ProgressView("Waiting for the operation owner")
        case .opened: Text("The destination accepted the open request.")
        case .submitted: Text("The installation request was submitted.")
        case .failed(let issue): Text(issue.message)
        case .reconcile(let issue):
            Text(issue.message)
            Text("Review the original operation before trying again.").foregroundColor(.secondary)
        }
    }
}

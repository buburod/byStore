import ByStoreDomain
import Combine
import Dispatch
import Foundation

enum SupportDestination: String, CaseIterable, Identifiable, Sendable {
    case website, pairingHelp, errorCodes, project, patreon, twitter, instagram, issues, discord, email

    var id: Self { self }

    var title: String {
        switch self {
        case .website: String(localized: "SideStore Website")
        case .pairingHelp: String(localized: "Pairing File Help")
        case .errorCodes: String(localized: "Error Codes")
        case .project: String(localized: "SideStore on GitHub")
        case .patreon: String(localized: "Support SideStore on Patreon")
        case .twitter: String(localized: "SideStore on X")
        case .instagram: String(localized: "SideStore on Instagram")
        case .issues: String(localized: "GitHub Issues")
        case .discord: String(localized: "Discord")
        case .email: String(localized: "Send Email")
        }
    }

    var webAddress: String? {
        switch self {
        case .website: "https://sidestore.io"
        case .pairingHelp: "https://docs.sidestore.io/docs/advanced/pairing-file"
        case .errorCodes: "https://docs.sidestore.io/docs/troubleshooting/error-codes"
        case .project: "https://github.com/SideStore"
        case .patreon: "https://www.patreon.com/SideStoreIO"
        case .twitter: "https://twitter.com/sidestoreio"
        case .instagram: "https://instagram.com/sidestore.io"
        case .issues: "https://github.com/SideStore/SideStore/issues"
        case .discord: "https://discord.gg/sidestore-949183273383395328"
        case .email: nil
        }
    }
}

struct SupportMailDraft: Equatable, Sendable {
    static let recipient = "support@sidestore.io"
    let subject: String

    init(version: String?) {
        // Only a bounded numeric marketing version may leave byStore in a draft.
        let components = version?.split(separator: ".", omittingEmptySubsequences: false)
        if let version, version.utf8.count <= 32, let components, (1...3).contains(components.count),
           components.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) {
            subject = "byStore \(version) Feedback"
        } else {
            subject = "byStore Feedback"
        }
    }
}

enum SupportNoticeDocument: String, CaseIterable, Identifiable, Sendable {
    case projectLicense, notices, openSSL, semanticVersion

    var id: Self { self }

    var title: String {
        switch self {
        case .projectLicense: String(localized: "byStore License")
        case .notices: String(localized: "Third-Party Notices")
        case .openSSL: String(localized: "OpenSSL License")
        case .semanticVersion: String(localized: "SemanticVersion License")
        }
    }

    var resource: (name: String, suffix: String?) {
        switch self {
        case .projectLicense: ("LICENSE", nil)
        case .notices: ("THIRD_PARTY_NOTICES", "md")
        case .openSSL: ("LICENSE", "txt")
        case .semanticVersion: ("SemanticVersion-LICENSE", "txt")
        }
    }

    func read(from bundle: Bundle) throws -> String {
        let resource = resource
        let limit = 128 * 1_024
        guard let url = bundle.url(forResource: resource.name, withExtension: resource.suffix),
              let handle = try? FileHandle(forReadingFrom: url) else {
            throw supportFailure(.unavailable)
        }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: limit + 1), !bytes.isEmpty, bytes.count <= limit,
              let text = String(data: bytes, encoding: .utf8) else {
            throw supportFailure(.integrityFailure)
        }
        return text
    }
}

struct SupportReview: Identifiable, Sendable {
    let destination: SupportDestination
    let request: DecisionRequest

    var id: DecisionID { request.id }

    func answer(_ choice: DecisionChoice) -> DecisionAnswer {
        DecisionAnswer(requestID: id, operationID: request.operationID, attemptID: request.attemptID,
                       generations: request.generations, choice: choice)
    }
}

private struct SupportClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

@MainActor
final class SupportFeedbackModel: ObservableObject {
    typealias OpenWebsite = @MainActor (URL, @escaping @MainActor @Sendable (Bool) -> Void) -> Void

    enum Handoff: Equatable {
        case openingBrowser, browserAccepted, openingMail, mailOpened, mailClosed, cancelled
    }

    @Published private(set) var handoff: Handoff?
    private(set) var handoffDestination: SupportDestination?
    @Published private(set) var review: SupportReview?
    @Published private(set) var mail: SupportReview?
    @Published private(set) var failure: Failure?
    private(set) var failedDestination: SupportDestination?
    private let clock: any MonotonicClock
    private let wait: @Sendable (UInt64) async throws -> Void
    private var foreground = false
    private var opening: SupportReview?
    private var openingTimer: Task<Void, Never>?
    private var mailPresented = false

    var canPrepare: Bool { review == nil && opening == nil && mail == nil }

    init(clock: (any MonotonicClock)? = nil,
         wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.clock = clock ?? SupportClock()
        self.wait = wait
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if !active {
            if let review { observe(.cancelled, for: review.destination) }
            review = nil
            if !mailPresented, mail != nil {
                mail = nil
                observe(.cancelled, for: .email)
            }
        }
    }

    func leave() {
        setForeground(false)
        // Departure retires unclaimed consent. A dispatched handoff stays with this scene.
    }

    func prepare(_ destination: SupportDestination) throws -> SupportReview {
        guard !Task.isCancelled else { throw supportFailure(.cancelled) }
        guard foreground else { throw supportFailure(.staleGeneration) }
        guard review == nil, opening == nil, mail == nil else { throw supportFailure(.unavailable) }
        let deadline = try MonotonicDeadline.after(nanoseconds: 30_000_000_000, using: clock)
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: OperationID(UUID()),
                                          attemptID: AttemptID(UUID()), generations: ContextGenerations(),
                                          deadline: deadline, choices: [.approve, .reject])
        let review = SupportReview(destination: destination, request: request)
        failure = nil
        handoff = nil
        self.review = review
        return review
    }

    func answer(_ answer: DecisionAnswer, canComposeMail: @MainActor () -> Bool, open: OpenWebsite) throws {
        guard !Task.isCancelled else { throw supportFailure(.cancelled) }
        guard foreground, let review, review.id == answer.requestID else { throw supportFailure(.staleGeneration) }
        let request = review.request
        let context = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                                generations: request.generations)
        let now = clock.now()
        let choice: DecisionChoice
        do {
            choice = try request.validate(answer, in: context, at: now)
        } catch DecisionValidationError.expired {
            self.review = nil
            throw supportFailure(.deadlineExceeded, review: review)
        } catch DecisionValidationError.choiceNotOffered {
            throw supportFailure(.invalidInput, review: review)
        } catch {
            throw supportFailure(.staleGeneration, review: review)
        }
        self.review = nil
        guard choice == .approve else {
            observe(.cancelled, for: review.destination)
            return
        }
        if review.destination == .email {
            guard canComposeMail() else { throw supportFailure(.unavailable, review: review) }
            mail = review
            observe(.openingMail, for: review.destination)
        } else {
            guard let address = review.destination.webAddress, let url = URL(string: address) else {
                throw supportFailure(.invalidInput, review: review)
            }
            opening = review
            observe(.openingBrowser, for: review.destination)
            let remaining = request.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
            openingTimer = Task { [weak self, wait] in
                do { try await wait(remaining) } catch { return }
                guard !Task.isCancelled, self?.opening?.id == review.id else { return }
                self?.completeOpen(review, failure: supportFailure(.deadlineExceeded, review: review, unknown: true))
            }
            open(url) { [weak self] accepted in
                guard let self, self.opening?.id == review.id else { return }
                let failure: Failure?
                if review.request.deadline.isExpired(at: self.clock.now()) {
                    failure = supportFailure(.deadlineExceeded, review: review, unknown: true)
                } else {
                    failure = accepted ? nil : supportFailure(.unavailable, review: review)
                }
                self.completeOpen(review, failure: failure)
            }
        }
    }

    private func completeOpen(_ review: SupportReview, failure: Failure?) {
        guard opening?.id == review.id else { return }
        opening = nil
        openingTimer?.cancel()
        openingTimer = nil
        if let failure { report(failure, for: review.destination) }
        else { observe(.browserAccepted, for: review.destination) }
    }

    func claimMail(_ id: DecisionID, available: Bool, version: String?) throws -> SupportMailDraft {
        guard !Task.isCancelled else { throw supportFailure(.cancelled) }
        guard foreground, let review = mail, review.id == id, !mailPresented else {
            throw supportFailure(.staleGeneration)
        }
        guard !review.request.deadline.isExpired(at: clock.now()) else {
            throw supportFailure(.deadlineExceeded, review: review)
        }
        guard available else { throw supportFailure(.unavailable, review: review) }
        mailPresented = true
        observe(.mailOpened, for: .email)
        return SupportMailDraft(version: version)
    }

    func finishMail(_ id: DecisionID, cancelled: Bool = false, failure: Failure? = nil) {
        guard mail?.id == id else { return }
        mail = nil
        mailPresented = false
        if let failure { report(failure, for: .email) }
        else { observe(cancelled ? .cancelled : .mailClosed, for: .email) }
    }

    func dismissMail(_ id: DecisionID) {
        guard let review = mail, review.id == id else { return }
        if mailPresented {
            finishMail(id, failure: supportFailure(.unknownOutcome, review: review, unknown: true))
        } else {
            finishMail(id, cancelled: true)
        }
    }

    private func observe(_ status: Handoff, for destination: SupportDestination) {
        handoffDestination = destination
        handoff = status
    }

    func report(_ failure: Failure, for destination: SupportDestination) {
        if destination == handoffDestination, opening == nil && mail == nil { handoff = nil }
        failedDestination = destination
        self.failure = failure
    }
}

private func supportFailure(_ code: FailureCode, review: SupportReview? = nil, unknown: Bool = false) -> Failure {
    Failure(classification: FailureClassification(domain: .userInteraction, code: code,
        phase: unknown ? .observing : .validating, retry: unknown ? .afterReconciliation : .userAction,
        effectCertainty: unknown ? .unknown : .unavailable, recoveryAction: unknown ? .reconcileEffect : .none),
        operationID: review?.request.operationID, attemptID: review?.request.attemptID)
}

#if os(iOS)
import MessageUI
import SwiftUI

@MainActor
struct SupportFeedbackAndLicensesView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: SupportFeedbackModel
    @State private var showsReview = false
    @State private var visible = false
    @State private var presentedMail: SupportReview?

    private let help: [SupportDestination] = [.website, .pairingHelp, .errorCodes, .project]
    private let community: [SupportDestination] = [.patreon, .twitter, .instagram]
    private let feedback: [SupportDestination] = [.issues, .discord, .email]

    var body: some View {
        List {
            Section("Help") { ForEach(help, content: actionRow) }
            Section("Community") { ForEach(community, content: actionRow) }
            Section("Feedback") { ForEach(feedback, content: actionRow) }
            Section("Licenses") {
                ForEach(SupportNoticeDocument.allCases) { document in
                    NavigationLink(document.title, destination: SupportNoticeView(document: document))
                        .accessibilityIdentifier("support.notice.\(document.rawValue)")
                }
            }
        }
        .navigationTitle("Support")
        .onAppear {
            visible = true
            model.setForeground(scenePhase == .active)
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { showsReview = false }
            if visible { model.setForeground(phase == .active) }
        }
        .onDisappear {
            visible = false
            showsReview = false
            model.leave()
        }
        .alert("Continue to SideStore support?", isPresented: $showsReview, presenting: model.review) { review in
            Button(review.destination == .email ? "Compose Email" : "Open Website") { answer(.approve, review) }
            Button("Cancel", role: .cancel) { answer(.reject, review) }
        } message: { review in
            if let address = review.destination.webAddress {
                Text(verbatim: address)
            } else {
                Text("Mail will prepare a draft to \(SupportMailDraft.recipient). You choose what to send.")
            }
        }
        .sheet(item: Binding(get: { presentedMail }, set: { value in
            if value == nil, let id = presentedMail?.id { model.dismissMail(id) }
            presentedMail = value
        })) { review in
            SupportMailComposer(model: model, review: review)
        }
        .onChange(of: model.mail?.id) { id in
            if id == nil { presentedMail = nil }
        }
    }

    @ViewBuilder
    private func actionRow(_ destination: SupportDestination) -> some View {
        Button(destination.title) {
            do {
                _ = try model.prepare(destination)
                showsReview = true
            } catch {
                model.report((error as? Failure) ?? supportFailure(.unavailable), for: destination)
            }
        }
        .disabled(!model.canPrepare)
        .accessibilityIdentifier("support.action.\(destination.rawValue)")
        .accessibilityHint(destination == .email ? "Review the email recipient." : "Review the website before opening.")
        if model.failedDestination == destination, let failure = model.failure,
           model.handoffDestination != destination || model.handoff == nil {
            Text(message(for: failure))
                .accessibilityIdentifier("support.status")
        } else if model.handoffDestination == destination, let handoff = model.handoff {
            Text(message(for: handoff))
                .accessibilityIdentifier("support.status")
        }
    }

    private func answer(_ choice: DecisionChoice, _ review: SupportReview) {
        guard visible else { return }
        model.setForeground(scenePhase == .active)
        do {
            try model.answer(review.answer(choice), canComposeMail: MFMailComposeViewController.canSendMail) { url, completion in
                openURL(url) { accepted in
                    Task { @MainActor in completion(accepted) }
                }
            }
            if model.mail?.id == review.id { presentedMail = review }
        } catch {
            model.report((error as? Failure) ?? supportFailure(.unavailable), for: review.destination)
        }
    }

    private func message(for handoff: SupportFeedbackModel.Handoff) -> LocalizedStringKey {
        switch handoff {
        case .openingBrowser: "Waiting for the browser to accept the link."
        case .browserAccepted: "The system accepted the link."
        case .openingMail: "Preparing a Mail draft."
        case .mailOpened: "Mail opened the draft."
        case .mailClosed: "Mail closed the draft."
        case .cancelled: "The support action was cancelled."
        }
    }

    private func message(for failure: Failure) -> LocalizedStringKey {
        switch failure.code {
        case .deadlineExceeded where failure.effectCertainty == .unknown:
            "Check your browser before opening the link again."
        case .deadlineExceeded, .staleGeneration:
            "Review the destination again to continue."
        case .unavailable where model.failedDestination == .email:
            "Mail is unavailable. You can use GitHub Issues or Discord for feedback."
        case .unknownOutcome, .partialEffect:
            "Check Mail before trying again."
        default:
            "The support action could not be completed."
        }
    }
}

private struct SupportNoticeView: View {
    let document: SupportNoticeDocument
    @State private var text: String?

    var body: some View {
        ScrollView {
            if let text {
                LazyVStack(alignment: .leading, spacing: 16) {
                    let paragraphs = text.components(separatedBy: "\n\n")
                    ForEach(paragraphs.indices, id: \.self) { index in
                        Text(verbatim: paragraphs[index])
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding()
                .accessibilityIdentifier("support.notice.body")
            } else {
                Text("The bundled notice is unavailable.").padding()
            }
        }
        .navigationTitle(document.title)
        .onAppear { text = try? document.read(from: .main) }
    }
}

private struct SupportMailComposer: UIViewControllerRepresentable {
    let model: SupportFeedbackModel
    let review: SupportReview

    func makeCoordinator() -> Coordinator { Coordinator(model: model, review: review) }

    func makeUIViewController(context: Context) -> UIViewController {
        do {
            let draft = try model.claimMail(review.id, available: MFMailComposeViewController.canSendMail(),
                                           version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            let composer = MFMailComposeViewController()
            composer.mailComposeDelegate = context.coordinator
            composer.setToRecipients([SupportMailDraft.recipient])
            composer.setSubject(draft.subject)
            return composer
        } catch {
            let failure = (error as? Failure) ?? supportFailure(.unavailable, review: review)
            Task { @MainActor in model.finishMail(review.id, failure: failure) }
            return UIViewController()
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let model: SupportFeedbackModel
        let review: SupportReview

        init(model: SupportFeedbackModel, review: SupportReview) {
            self.model = model
            self.review = review
        }

        nonisolated func mailComposeController(_ controller: MFMailComposeViewController,
                                               didFinishWith result: MFMailComposeResult, error: (any Error)?) {
            let finished = error == nil && (result == .cancelled || result == .saved || result == .sent)
            let cancelled = result == .cancelled
            Task { @MainActor in
                let failure = finished ? nil : supportFailure(.unknownOutcome, review: review, unknown: true)
                model.finishMail(review.id, cancelled: cancelled, failure: failure)
            }
        }
    }
}
#endif

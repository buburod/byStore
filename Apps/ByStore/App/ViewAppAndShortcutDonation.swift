import Foundation
import ByStoreDomain
import CryptoKit

/// Shortcuts retain only a versioned digest of the installed identity and its logical scope.
/// Current generations and revisions are established independently on each invocation.
struct ViewAppReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private static let prefix = "installed-v1:"
    let shortcutID: String

    init(_ record: InstalledApplicationRecord) {
        let scope = record.scope
        let fields = [record.installedApplicationID.rawValue.uuidString, scope.installationID.rawValue.uuidString,
                      scope.accountID?.rawValue.uuidString ?? "", scope.teamID?.rawValue ?? "",
                      record.key.deviceID.rawValue.uuidString, record.key.effectiveBundleID.rawValue,
                      record.originalMainBundleID.rawValue, scope.sourceID?.rawValue.uuidString ?? ""]
        var digest = SHA256()
        for field in fields {
            var length = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: Data(field.utf8))
        }
        shortcutID = Self.prefix + digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    init(shortcutID: String) throws {
        let length = Self.prefix.utf8.count + 64
        guard shortcutID.utf8.prefix(length + 1).count <= length else {
            throw viewAppFailure(.invalidInput)
        }
        // Legacy SideStore bundle identifiers have no byStore slot or account binding.
        // The user must select the installed app again.
        guard shortcutID.hasPrefix(Self.prefix) else { throw viewAppFailure(.unavailable) }
        let suffix = shortcutID.utf8.dropFirst(Self.prefix.utf8.count)
        guard suffix.count == 64, suffix.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw viewAppFailure(.invalidInput)
        }
        self.shortcutID = shortcutID
    }

    var description: String { "ViewAppReference(<redacted>)" }
    var debugDescription: String { description }
}

struct ViewAppOption: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let reference: ViewAppReference
    let name: CatalogText

    var description: String { "ViewAppOption(<redacted>)" }
    var debugDescription: String { description }
}

/// Supplied only while the scene is active, ready, and authorized for this exact owner context.
struct ViewAppScene: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let registration: IdentityDecisionScene
    let context: InstalledAppsContext

    var description: String { "ViewAppScene(<redacted>)" }
    var debugDescription: String { description }
}

struct ViewAppCommand: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let request: InstalledInventoryRequest
    let scene: ViewAppScene
    let route: UntrustedRoute
    let scope: Scope
    let target: InstalledApplicationRevisionBinding

    var description: String { "ViewAppCommand(<redacted>)" }
    var debugDescription: String { description }
}

/// A successful readback of the exact navigation handoff. This carries no operation authority.
struct ViewAppNavigationReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let command: ViewAppCommand

    var description: String { "ViewAppNavigationReceipt(<redacted>)" }
    var debugDescription: String { description }
}

struct ViewAppNavigation: Sendable {
    let isRegistered: @MainActor @Sendable (RegisteredRouteHost) -> Bool
    let show: @MainActor @Sendable (ViewAppCommand) throws -> ViewAppNavigationReceipt

    static func hasRegisteredScheme(_ bundle: Bundle) -> Bool {
        guard let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else {
            return false
        }
        return types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("bystore") == true }
    }
}

/// Scope-specific OS acknowledgement. Its cleanup closure is bound to the exact native donation.
struct ViewAppDonationReceipt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let command: ViewAppCommand
    let withdraw: @MainActor @Sendable () async throws -> Void

    var description: String { "ViewAppDonationReceipt(<redacted>)" }
    var debugDescription: String { description }
}

enum ViewAppDonationReconciliation: Sendable {
    case present(ViewAppDonationReceipt)
    case absent(ViewAppCommand)
}

struct ViewAppDonationOwner: Sendable {
    let submit: @MainActor @Sendable (ViewAppCommand, ViewAppOption) async throws -> ViewAppDonationReceipt
    let observe: (@MainActor @Sendable (ViewAppCommand) async throws -> ViewAppDonationReconciliation)?
}

enum ViewAppDonationDisposition: Hashable, Sendable {
    case acknowledged
    case alreadyAcknowledged
    case pending
    case failed(Failure)
}

struct ViewAppDonationOutcome: Hashable, Sendable {
    let navigation: ViewAppNavigationReceipt
    let donation: ViewAppDonationDisposition
}

/// M01 consumes the existing M11 inventory projection and delegates navigation to the selected scene.
/// The application composition retains one instance for the lifetime of the donation owner.
@MainActor
final class ViewAppAndShortcutDonation {
    private struct DonationKey: Hashable {
        let scope: Scope
        let reference: ViewAppReference
    }

    private enum DonationState {
        case busy
        case acknowledged(ViewAppDonationReceipt)
        case recovery(ViewAppCommand, ViewAppDonationReceipt?, Failure)
    }

    private let currentScene: @MainActor @Sendable () -> ViewAppScene?
    private let inventory: InstalledAppsAccess
    private let navigation: ViewAppNavigation
    private let donation: ViewAppDonationOwner?
    private let now: @Sendable () -> Date
    private var donations: [DonationKey: DonationState] = [:]

    init(
        currentScene: @escaping @MainActor @Sendable () -> ViewAppScene?,
        inventory: InstalledAppsAccess,
        navigation: ViewAppNavigation,
        donation: ViewAppDonationOwner? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.currentScene = currentScene
        self.inventory = inventory
        self.navigation = navigation
        self.donation = donation
        self.now = now
    }

    func options(for identifiers: [String]? = nil) async throws -> [ViewAppOption] {
        if let identifiers, identifiers.count > InstalledInventory.maximumVisibleSlots {
            throw viewAppFailure(.invalidInput)
        }
        let requested = identifiers.map { Set($0.compactMap { try? ViewAppReference(shortcutID: $0) }) }
        if requested?.isEmpty == true { return [] }
        guard navigation.isRegistered(.action) else { throw viewAppFailure(.unavailable) }
        let (_, inventory) = try await read()
        guard navigation.isRegistered(.action) else { throw viewAppFailure(.unavailable, request: inventory.request) }
        return inventory.slots.compactMap { slot in
            guard let record = eligibleRecord(for: slot) else { return nil }
            let reference = ViewAppReference(record)
            guard requested?.contains(reference) != false else { return nil }
            return ViewAppOption(reference: reference, name: slot.name)
        }.sorted { ($0.name.value, $0.reference.shortcutID) < ($1.name.value, $1.reference.shortcutID) }
    }

    /// System invocation is navigation only. It never submits a donation or another owner operation.
    func view(_ reference: ViewAppReference, interaction: InteractionPolicy) async throws -> ViewAppNavigationReceipt {
        guard interaction == .foreground else { throw viewAppFailure(.unavailable, domain: .userInteraction) }
        return try await show(reference).receipt
    }

    /// Called only following an explicit action initiated from byStore's own interface.
    func viewAndDonate(_ reference: ViewAppReference) async throws -> ViewAppDonationOutcome {
        let (receipt, option) = try await show(reference)
        let disposition = await donate(option, after: receipt)
        return ViewAppDonationOutcome(navigation: receipt, donation: disposition)
    }

    /// Exact acknowledgement or absence from the owning port is required before an uncertain
    /// donation can change state. Without this capability, the original attempt stays fenced.
    func reconcileDonation(_ reference: ViewAppReference) async throws {
        let (key, scene) = try donationContext(for: reference)
        guard case .recovery(let command, let receipt, let original) = donations[key],
              let observe = donation?.observe else { throw viewAppFailure(.unavailable) }
        donations[key] = .busy
        defer { if case .busy = donations[key] { donations[key] = .recovery(command, receipt, original) } }
        do {
            let result = try await observe(command)
            try check(scene: scene)
            switch result {
            case .absent(let acknowledged) where acknowledged == command:
                donations.removeValue(forKey: key)
            case .present(let confirmed) where confirmed.command == command:
                donations[key] = .acknowledged(confirmed)
            default:
                throw viewAppFailure(.unknownOutcome, command: command, effect: .unknown)
            }
        } catch {
            throw viewAppOwnerFailure(error, command: command, phase: .observing)
        }
    }

    /// The app can withdraw by ID even after the slot disappears, but only in its original scope.
    func withdrawDonation(_ reference: ViewAppReference) async throws {
        let (key, _) = try donationContext(for: reference)
        guard case .acknowledged(let receipt) = donations[key] else { throw viewAppFailure(.unavailable) }
        donations[key] = .busy
        do {
            try await receipt.withdraw()
            donations.removeValue(forKey: key)
        } catch {
            let failure = viewAppOwnerFailure(error, command: receipt.command, phase: .cleaning)
            donations[key] = .recovery(receipt.command, receipt, failure)
            throw failure
        }
    }

    private func read() async throws -> (ViewAppScene, InstalledInventory) {
        let scene = try requireActiveScene()
        let deadline: MonotonicDeadline
        do { deadline = try inventory.deadline() }
        catch { throw viewAppFailure(InstalledPresentationIssue(error).viewAppCode) }
        let request = InstalledInventoryRequest(context: scene.context, operationID: OperationID(rawValue: UUID()),
                                                deadline: deadline)
        do {
            try check(scene: scene, deadline: deadline)
            let result = try await inventory.read(request)
            try check(scene: scene, deadline: deadline)
            try result.validate(for: request, after: nil)
            return (scene, result)
        } catch {
            let issue = Task.isCancelled ? .cancelled : InstalledPresentationIssue(error)
            throw viewAppFailure(issue.viewAppCode, request: request)
        }
    }

    private func show(_ reference: ViewAppReference) async throws
        -> (receipt: ViewAppNavigationReceipt, option: ViewAppOption) {
        try checkCancellation()
        guard navigation.isRegistered(.action) else { throw viewAppFailure(.unavailable) }
        let (scene, inventory) = try await read()
        try check(scene: scene, deadline: inventory.request.deadline)
        guard navigation.isRegistered(.action) else {
            throw viewAppFailure(.unavailable, request: inventory.request)
        }
        for slot in inventory.slots {
            guard let record = eligibleRecord(for: slot), ViewAppReference(record) == reference else { continue }
            let command = ViewAppCommand(
                request: inventory.request, scene: scene,
                route: UntrustedRoute(host: .action, actionReference: PendingActionReference(id: UUID()),
                                      nonce: RouteNonce(id: UUID())),
                scope: record.scope,
                target: InstalledApplicationRevisionBinding(installedApplicationID: record.installedApplicationID,
                                                            key: record.key, revision: record.revision)
            )
            let receipt: ViewAppNavigationReceipt
            try check(scene: scene, deadline: inventory.request.deadline)
            do { receipt = try navigation.show(command) }
            catch { throw viewAppOwnerFailure(error, command: command, phase: .observing, fallback: .unavailable) }
            guard receipt.command == command else {
                throw viewAppFailure(.integrityFailure, command: command, phase: .observing)
            }
            return (receipt, ViewAppOption(reference: reference, name: slot.name))
        }
        throw viewAppFailure(.unavailable, request: inventory.request)
    }

    private func eligibleRecord(for slot: InstalledSlot) -> InstalledApplicationRecord? {
        guard slot.hasCurrentRecord, let record = slot.state.currentRecord, record.activity == .active,
              record.expiresAt.map({ $0 > now() }) != false else { return nil }
        return record
    }

    private func donate(_ option: ViewAppOption, after receipt: ViewAppNavigationReceipt) async -> ViewAppDonationDisposition {
        let command = receipt.command
        let key = DonationKey(scope: command.scene.context.scope, reference: option.reference)
        do { try check(scene: command.scene, deadline: command.request.deadline) }
        catch { return .failed(viewAppOwnerFailure(error, command: command, phase: .validating, fallback: .unavailable)) }
        guard let donation else { return .failed(viewAppFailure(.unavailable, command: command)) }
        switch donations[key] {
        case .busy: return .pending
        case .acknowledged: return .alreadyAcknowledged
        case .recovery(_, _, let failure): return .failed(failure)
        case nil: break
        }
        guard donations.count < InstalledInventory.maximumVisibleSlots else {
            return .failed(viewAppFailure(.unavailable, command: command))
        }
        donations[key] = .busy
        do {
            let response = try await donation.submit(command, option)
            guard response.command == command else {
                throw viewAppFailure(.unknownOutcome, command: command, effect: .unknown)
            }
            // Retain a confirmed effect even when the caller detaches during the OS handoff.
            donations[key] = .acknowledged(response)
        } catch {
            let failure = viewAppOwnerFailure(error, command: command, phase: .submitted)
            if failure.effectCertainty == .unavailable || failure.effectCertainty == .cancelled {
                donations.removeValue(forKey: key)
            } else {
                donations[key] = .recovery(command, nil, failure)
            }
            return .failed(failure)
        }
        do {
            try check(scene: command.scene, deadline: command.request.deadline)
            return .acknowledged
        } catch {
            let failure = viewAppOwnerFailure(error, command: command, phase: .observing, fallback: .unavailable)
            return .failed(viewAppFailure(failure.code, command: command, phase: .observing, effect: .confirmed))
        }
    }

    private func donationContext(for reference: ViewAppReference) throws -> (DonationKey, ViewAppScene) {
        let scene = try requireActiveScene()
        return (DonationKey(scope: scene.context.scope, reference: reference), scene)
    }

    private func requireActiveScene() throws -> ViewAppScene {
        try checkCancellation()
        guard let scene = currentScene(),
              scene.context.scope.accountID == nil || scene.context.generations.session != nil else {
            throw viewAppFailure(.unavailable, domain: .userInteraction)
        }
        return scene
    }

    private func checkCancellation() throws {
        if Task.isCancelled { throw viewAppFailure(.cancelled, effect: .cancelled) }
    }

    private func check(scene: ViewAppScene, deadline: MonotonicDeadline? = nil) throws {
        try checkCancellation()
        if deadline?.isExpired(at: inventory.clock.now()) == true { throw viewAppFailure(.deadlineExceeded) }
        guard currentScene() == scene else { throw viewAppFailure(.staleGeneration) }
    }
}

private extension InstalledPresentationIssue {
    var viewAppCode: FailureCode {
        switch self {
        case .unavailable: .unavailable
        case .invalid: .invalidInput
        case .stale: .staleGeneration
        case .expired: .deadlineExceeded
        case .cancelled: .cancelled
        case .declined: .userRejected
        case .storage: .persistenceFailure
        case .offline: .transportFailure
        case .partial: .partialEffect
        case .unknown: .unknownOutcome
        }
    }
}

private func viewAppOwnerFailure(_ error: any Error, command: ViewAppCommand, phase: FailurePhase,
                                 fallback: EffectCertainty = .unknown) -> Failure {
    if let failure = error as? Failure {
        guard (failure.operationID == nil || failure.operationID == command.request.operationID),
              (failure.scope == nil || failure.scope == command.scope) else {
            return viewAppFailure(.unknownOutcome, command: command, phase: phase, effect: fallback)
        }
        return viewAppFailure(failure.code, command: command, phase: phase, effect: failure.effectCertainty)
    }
    let code: FailureCode = fallback == .unavailable ? .unavailable : .unknownOutcome
    return viewAppFailure(error is CancellationError ? .cancelled : code,
                          command: command, phase: phase, effect: fallback)
}

func viewAppFailure(_ code: FailureCode, command: ViewAppCommand? = nil, request: InstalledInventoryRequest? = nil,
                    phase: FailurePhase = .validating, effect: EffectCertainty = .unavailable,
                    domain: FailureDomain = .application) -> Failure {
    let uncertain = effect == .partial || effect == .unknown
    return Failure(classification: FailureClassification(
        domain: code == .cancelled ? .cancellation : domain, code: code, phase: phase,
        retry: uncertain ? .afterReconciliation : .userAction, effectCertainty: effect,
        recoveryAction: uncertain ? .reconcileEffect : .none
    ), operationID: command?.request.operationID ?? request?.operationID,
       scope: command?.scope ?? request?.context.scope)
}

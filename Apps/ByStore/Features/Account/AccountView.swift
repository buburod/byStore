import Combine
import SwiftUI
import ByStoreDomain

typealias AccountLoginInputFactory = @MainActor (
    _ operation: OperationIdentity,
    _ scope: AccountTeamScope,
    _ email: String,
    _ password: String
) throws -> LoginInput

typealias AccountChallengeInputFactory = @MainActor (
    _ challenge: ChallengeID,
    _ answer: String
) throws -> SecretInput

enum AccountSignInObservation: Sendable {
    case signedIn(AccountSnapshot)
    case interactionRequired(AccountChallengeProgress)
}

typealias AccountSignInAction = @Sendable (LoginInput, any DecisionPort) async throws -> AccountSignInObservation

struct AccountSignInPresentation: Hashable {
    let id: UUID
    let activeAccount: AccountReference?
    let scope: AccountTeamScope?
}

struct AccountScreenIdentity: Equatable {
    let screen: AccountPresentationScreen
    let presentationID: UUID?
}

struct AccountLogoutPresentation: Hashable {
    let id: UUID
    let ownerContext: AccountLogoutContext
    var account: AccountReference { ownerContext.account }
    let scope: AccountTeamScope?
    fileprivate let scopeEpoch: UUID
}

struct AccountLoginFormState: Equatable {
    private(set) var presentationID: UUID?
    private(set) var email = ""
    private(set) var password = ""

    func values(for expectedID: UUID?, currentID: UUID?) -> (email: String, password: String)? {
        guard let expectedID, expectedID == currentID, expectedID == presentationID else { return nil }
        return (email, password)
    }

    mutating func setEmail(_ value: String, for expectedID: UUID?, currentID: UUID?) {
        guard let expectedID, expectedID == currentID else { return }
        claim(expectedID)
        email = value
    }

    mutating func setPassword(_ value: String, for expectedID: UUID?, currentID: UUID?) {
        guard let expectedID, expectedID == currentID else { return }
        claim(expectedID)
        password = value
    }

    mutating func clear(for expectedID: UUID?) {
        guard let expectedID, expectedID == presentationID else { return }
        email = ""
        password = ""
        presentationID = nil
    }

    mutating func clearAll() {
        email = ""
        password = ""
        presentationID = nil
    }

    mutating func retain(only id: UUID?) {
        guard presentationID == id else { clearAll(); return }
    }

    private mutating func claim(_ id: UUID) {
        guard presentationID != id else { return }
        clearAll()
        presentationID = id
    }
}

struct AccountPresentationTextState: Equatable {
    private(set) var presentationID: UUID?
    private(set) var value = ""

    func value(for expectedID: UUID?, currentID: UUID?) -> String {
        guard let expectedID, expectedID == currentID, expectedID == presentationID else { return "" }
        return value
    }

    mutating func set(_ newValue: String, for expectedID: UUID?, currentID: UUID?) {
        guard let expectedID, expectedID == currentID else { return }
        if presentationID != expectedID {
            value = ""
            presentationID = expectedID
        }
        value = newValue
    }

    mutating func clear(for expectedID: UUID?) {
        guard let expectedID, expectedID == presentationID else { return }
        value = ""
        presentationID = nil
    }

    mutating func clearAll() {
        value = ""
        presentationID = nil
    }

    mutating func retain(only id: UUID?) {
        guard presentationID == id else { clearAll(); return }
    }
}

struct AccountLogoutFormState: Equatable {
    private(set) var presentationID: UUID?
    private(set) var signingIdentities: ScopedMaterialRetention?
    private(set) var providerState: ScopedMaterialRetention?
    private(set) var anisetteHeaders: ScopedMaterialRetention?
    private(set) var sideSignHeaders: ScopedMaterialRetention?

    mutating func begin(_ id: UUID?) {
        guard presentationID != id else { return }
        clearAll()
        presentationID = id
    }

    mutating func setSigningIdentities(_ value: ScopedMaterialRetention?, for expected: UUID?, current: UUID?) {
        guard accepts(expected, current) else { return }
        signingIdentities = value
    }

    mutating func setProviderState(_ value: ScopedMaterialRetention?, for expected: UUID?, current: UUID?) {
        guard accepts(expected, current) else { return }
        providerState = value
    }

    mutating func setAnisetteHeaders(_ value: ScopedMaterialRetention?, for expected: UUID?, current: UUID?) {
        guard accepts(expected, current) else { return }
        anisetteHeaders = value
    }

    mutating func setSideSignHeaders(_ value: ScopedMaterialRetention?, for expected: UUID?, current: UUID?) {
        guard accepts(expected, current) else { return }
        sideSignHeaders = value
    }

    func retention(for expected: UUID?, current: UUID?) -> LogoutRetention? {
        guard accepts(expected, current),
              let signingIdentities, let providerState, let anisetteHeaders, let sideSignHeaders else { return nil }
        return LogoutRetention(signingIdentities: signingIdentities, providerState: providerState,
                               anisetteHeaders: anisetteHeaders, sideSignHeaders: sideSignHeaders)
    }

    func signingIdentitiesValue(for expected: UUID?, current: UUID?) -> ScopedMaterialRetention? {
        accepts(expected, current) ? signingIdentities : nil
    }

    func providerStateValue(for expected: UUID?, current: UUID?) -> ScopedMaterialRetention? {
        accepts(expected, current) ? providerState : nil
    }

    func anisetteHeadersValue(for expected: UUID?, current: UUID?) -> ScopedMaterialRetention? {
        accepts(expected, current) ? anisetteHeaders : nil
    }

    func sideSignHeadersValue(for expected: UUID?, current: UUID?) -> ScopedMaterialRetention? {
        accepts(expected, current) ? sideSignHeaders : nil
    }

    mutating func clearAll() {
        signingIdentities = nil
        providerState = nil
        anisetteHeaders = nil
        sideSignHeaders = nil
        presentationID = nil
    }

    private func accepts(_ expected: UUID?, _ current: UUID?) -> Bool {
        guard let expected else { return false }
        return expected == current && expected == presentationID
    }
}

struct AccountChallengePresentationActions {
    let verify: @MainActor (String) -> Void
    let cancel: @MainActor () -> Void
}

struct AccountRepairPresentationActions {
    let dismiss: @MainActor () -> Void
}

struct AccountSignInPresentationActions {
    let submit: @MainActor () -> Void
    let cancel: @MainActor () -> Void
}

struct AccountLogoutPresentationActions {
    let confirm: @MainActor (LogoutRetention) -> Void
}

@MainActor
func accountChallengePresentationActions(
    model: AccountPresentationModel,
    presentationID: UUID,
    presentationLifetimeID: UUID? = nil
) -> AccountChallengePresentationActions {
    AccountChallengePresentationActions(
        verify: { answer in
            model.submitChallenge(
                answer: answer,
                presentationID: presentationID,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        },
        cancel: {
            model.dismissChallenge(
                presentationID: presentationID,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        }
    )
}

@MainActor
func accountRepairPresentationActions(
    model: AccountPresentationModel,
    presentationID: UUID,
    presentationLifetimeID: UUID? = nil
) -> AccountRepairPresentationActions {
    AccountRepairPresentationActions(dismiss: {
        model.dismissRepair(
            presentationID: presentationID,
            expectedPresentationLifetimeID: presentationLifetimeID
        )
    })
}

@MainActor
func accountSignInPresentationActions(
    model: AccountPresentationModel,
    presentation: AccountSignInPresentation,
    presentationLifetimeID: UUID? = nil
) -> AccountSignInPresentationActions {
    AccountSignInPresentationActions(
        submit: {
            model.submitCurrentLogin(
                presentationID: presentation.id,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        },
        cancel: {
            model.cancelSignIn(
                presentationID: presentation.id,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        }
    )
}

@MainActor
func accountLogoutPresentationActions(
    model: AccountPresentationModel,
    presentation: AccountLogoutPresentation,
    presentationLifetimeID: UUID? = nil
) -> AccountLogoutPresentationActions {
    AccountLogoutPresentationActions(confirm: { retention in
        model.logoutCurrentAccount(
            retention: retention,
            presentation: presentation,
            expectedPresentationLifetimeID: presentationLifetimeID
        )
    })
}

struct AccountRootPresentationActions {
    let signIn: @MainActor () -> Void
    let restore: @MainActor () -> Void
    let selectTeam: @MainActor (TeamMembershipReference) -> Void
    let switchAccount: @MainActor () -> Void
    let logout: @MainActor () -> Void
}

@MainActor
func accountRootPresentationActions(
    model: AccountPresentationModel,
    presentationLifetimeID: UUID
) -> AccountRootPresentationActions {
    let account = model.currentAccount
    let expectedAccount = account?.reference
    let expectedScope = model.loginScope
    return AccountRootPresentationActions(
        signIn: {
            model.showSignIn(
                expectedAccount: expectedAccount,
                expectedScope: expectedScope,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        },
        restore: {
            guard let expectedAccount else { return }
            model.restoreCurrentAccount(
                expectedAccount: expectedAccount,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        },
        selectTeam: { membership in
            guard let expectedAccount else { return }
            model.selectTeam(
                membership,
                expectedAccount: expectedAccount,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        },
        switchAccount: {
            model.showSwitchAccount(
                expectedSource: expectedAccount,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        },
        logout: {
            guard let expectedAccount else { return }
            model.showLogout(
                expectedAccount: expectedAccount,
                expectedPresentationLifetimeID: presentationLifetimeID
            )
        }
    )
}

enum AccountPresentationScreen: Equatable {
    case accounts
    case signIn
    case challenge
    case repair
    case switchAccount
    case logout
}

enum AccountPresentationStatus: Equatable {
    case idle
    case working
    case cancelled
    case failure(FailureCode)
    case recoveryRequired
    case waitingForOwnerState
    case signedOut
    case session(SessionStatus)
}

/// Application-owned presentation state. Account snapshots are supplied by the owning scope;
/// this model keeps only an in-memory projection and never persists account or credential data.
@MainActor
final class AccountPresentationModel: ObservableObject, CustomStringConvertible, CustomDebugStringConvertible {
    @Published private(set) var accountSnapshots: [AccountSnapshot]
    @Published private(set) var activeAccountID: AccountID?
    @Published private(set) var challengeProgress: AccountChallengeProgress?
    @Published private(set) var screen: AccountPresentationScreen = .accounts
    @Published private(set) var status: AccountPresentationStatus = .idle
    @Published private(set) var isWorking = false
    @Published private(set) var challengePresentationID: UUID?
    @Published private(set) var repairPresentationID: UUID?
    @Published private(set) var loginScope: AccountTeamScope?
    @Published private(set) var signInPresentation: AccountSignInPresentation?
    @Published private(set) var logoutPresentation: AccountLogoutPresentation?
    @Published private(set) var switchPresentationID: UUID?
    @Published private(set) var presentationLifetimeID = UUID()
    @Published private(set) var isPresentationActive = true
    private var switchSourceReference: AccountReference?

    private let accountsPort: any AccountsPort
    private let decisionPort: any DecisionPort
    private let beginSignIn: AccountSignInAction
    private let makeLoginInput: AccountLoginInputFactory
    private let makeChallengeInput: AccountChallengeInputFactory
    private let publishAccountSnapshots: @MainActor ([AccountSnapshot]) -> Void
    private let publishActiveAccountID: @MainActor (AccountID?) -> Void
    private let publishChallengeProgress: @MainActor (AccountChallengeProgress?) -> Void

    private(set) var currentChallenge: ChallengeID?
    private(set) var currentRepair: AccountRepairRequirement?
    private enum ChallengeProgressFingerprint: Equatable {
        case waiting(UUID)
        case succeeded(AccountID, AccountRecordRevision, AccountGeneration)
        case repair(UUID)
    }

    private struct ChallengeProgressRevisionFence {
        let scope: AccountTeamScope
        let revision: UInt64
        let fingerprint: ChallengeProgressFingerprint
    }

    /// One bounded M01 consumer fence per account identity; M03 remains the authority
    /// that assigns generations. The observed generation/revision watermark survives
    /// snapshot omission, while progress revisions remain scoped to their exact
    /// account-team generations. Consolidating both fences prevents retiring old
    /// progress from erasing the floor used to reject delayed owner observations.
    private struct AccountOrderingFence {
        var generation: AccountGeneration
        var accountRevision: AccountRecordRevision?
        var progress: [Scope: ChallengeProgressRevisionFence]
    }

    private var challengeProgressFingerprint: ChallengeProgressFingerprint?
    // Both account-generation watermarks and exact progress revisions are retained
    // in one bounded table. Snapshot absence is not a retirement signal. A newer
    // owner generation can reclaim only older progress entries for that account.
    static let maximumChallengeProgressFenceCount = 256
    static let maximumAccountOrderingFenceCount = 256
    private var accountOrderingFences: [AccountID: AccountOrderingFence] = [:]
    var retainedAccountOrderingFenceCount: Int { accountOrderingFences.count }
    var retainedChallengeProgressFenceCount: Int {
        accountOrderingFences.values.reduce(0) { $0 + $1.progress.count }
    }
    private var pendingChallengePresentationID: UUID?
    private var requestID: UUID?
    private var operationTask: Task<Void, Never>?
    private var pendingRequestOperation: OperationIdentity?
    private var scopeEpoch = UUID()
    private var currentLoginOperation: OperationIdentity?
    @Published private var loginForm = AccountLoginFormState()
    @Published private var challengeAnswer = AccountPresentationTextState()
    @Published private var logoutForm = AccountLogoutFormState()
    @Published private var switchDrainPolicy: (presentationID: UUID, value: DrainPolicy)?

    init(
        accountSnapshots: [AccountSnapshot],
        activeAccountID: AccountID?,
        challengeProgress: AccountChallengeProgress?,
        loginScope: AccountTeamScope?,
        accountsPort: any AccountsPort,
        decisionPort: any DecisionPort,
        makeLoginInput: @escaping AccountLoginInputFactory,
        makeChallengeInput: @escaping AccountChallengeInputFactory,
        beginSignIn: AccountSignInAction? = nil,
        publishAccountSnapshots: @escaping @MainActor ([AccountSnapshot]) -> Void = { _ in },
        publishActiveAccountID: @escaping @MainActor (AccountID?) -> Void = { _ in },
        publishChallengeProgress: @escaping @MainActor (AccountChallengeProgress?) -> Void = { _ in }
    ) {
        let snapshotsAreUnique = Self.hasUniqueAccountIdentities(accountSnapshots)
        self.accountSnapshots = snapshotsAreUnique ? accountSnapshots : []
        self.activeAccountID = snapshotsAreUnique ? activeAccountID : nil
        self.challengeProgress = nil
        self.loginScope = snapshotsAreUnique ? loginScope : nil
        self.accountsPort = accountsPort
        self.decisionPort = decisionPort
        self.beginSignIn = beginSignIn ?? { .signedIn(try await accountsPort.login($0, decisions: $1)) }
        self.makeLoginInput = makeLoginInput
        self.makeChallengeInput = makeChallengeInput
        self.publishAccountSnapshots = publishAccountSnapshots
        self.publishActiveAccountID = publishActiveAccountID
        self.publishChallengeProgress = publishChallengeProgress
        if snapshotsAreUnique {
            acceptExternalChallengeProgress(challengeProgress)
        } else {
            status = .failure(.integrityFailure)
        }
    }

    var currentAccount: AccountSnapshot? {
        guard let activeAccountID else { return nil }
        return accountSnapshots.first { $0.reference.accountID == activeAccountID }
    }

    var switchableAccounts: [AccountSnapshot] {
        accountSnapshots.filter { $0.reference.accountID != activeAccountID }
    }

    var screenIdentity: AccountScreenIdentity {
        let id: UUID?
        switch screen {
        case .accounts: id = nil
        case .signIn: id = signInPresentation?.id
        case .challenge: id = challengePresentationID
        case .repair: id = repairPresentationID
        case .switchAccount: id = switchPresentationID
        case .logout: id = logoutPresentation?.id
        }
        return AccountScreenIdentity(screen: screen, presentationID: id)
    }

    nonisolated var description: String { "AccountPresentationModel(<redacted>)" }
    nonisolated var debugDescription: String { description }

    func updateOwnerState(
        accountSnapshots: [AccountSnapshot],
        activeAccountID: AccountID?,
        challengeProgress: AccountChallengeProgress?,
        loginScope: AccountTeamScope?
    ) {
        guard Self.hasUniqueAccountIdentities(accountSnapshots) else {
            status = .failure(.integrityFailure)
            return
        }
        guard Self.ownerSnapshotsAreNotStale(
            accountSnapshots,
            comparedTo: self.accountSnapshots,
            orderingFences: accountOrderingFences
        ) else {
            status = .failure(.staleGeneration)
            return
        }
        guard canRetainOwnerUpdate(accountSnapshots: accountSnapshots, challengeProgress: challengeProgress) else {
            status = .failure(.unavailable)
            return
        }

        var nextOrderingFences = accountOrderingFences
        let nextAccountIDs = Set(accountSnapshots.map(\.reference.accountID))
        for previous in self.accountSnapshots where !nextAccountIDs.contains(previous.reference.accountID) {
            let accountID = previous.reference.accountID
            if var fence = nextOrderingFences[accountID] {
                if previous.reference.generation.rawValue > fence.generation.rawValue {
                    fence.generation = previous.reference.generation
                    fence.accountRevision = previous.reference.revision
                    fence.progress = fence.progress.filter {
                        ($0.value.scope.generations.account?.rawValue ?? 0) >= previous.reference.generation.rawValue
                    }
                } else if previous.reference.generation == fence.generation,
                          previous.reference.revision.rawValue > (fence.accountRevision?.rawValue ?? 0) {
                    fence.accountRevision = previous.reference.revision
                }
                nextOrderingFences[accountID] = fence
            } else {
                nextOrderingFences[accountID] = AccountOrderingFence(
                    generation: previous.reference.generation,
                    accountRevision: previous.reference.revision,
                    progress: [:]
                )
            }
        }
        for candidate in accountSnapshots {
            guard var fence = nextOrderingFences[candidate.reference.accountID] else { continue }
            if candidate.reference.generation.rawValue > fence.generation.rawValue {
                fence.generation = candidate.reference.generation
                fence.accountRevision = candidate.reference.revision
                fence.progress = fence.progress.filter {
                    ($0.value.scope.generations.account?.rawValue ?? 0) >= candidate.reference.generation.rawValue
                }
            } else if candidate.reference.generation == fence.generation,
                      candidate.reference.revision.rawValue > (fence.accountRevision?.rawValue ?? 0) {
                fence.accountRevision = candidate.reference.revision
            }
            nextOrderingFences[candidate.reference.accountID] = fence
        }

        let previousReference = currentAccount?.reference
        let nextReference = accountSnapshots.first { $0.reference.accountID == activeAccountID }?.reference
        let selectedAccountChanged = self.activeAccountID != activeAccountID
        let selectedAccountRevisionChanged = previousReference != nextReference
        let scopeChanged = selectedAccountChanged || selectedAccountRevisionChanged || self.loginScope != loginScope
        if scopeChanged {
            let hadPendingRequest = requestID != nil
            let previousScreen = screen
            scopeEpoch = UUID()
            cancelPendingRequest(publishCancellation: false)
            currentLoginOperation = nil
            currentChallenge = nil
            currentRepair = nil
            challengePresentationID = nil
            repairPresentationID = nil
            challengeAnswer.clearAll()
            self.challengeProgress = nil
            signInPresentation = nil
            logoutPresentation = nil
            switchPresentationID = nil
            switchSourceReference = nil
            switchDrainPolicy = nil
            logoutForm.clearAll()
            loginForm.clearAll()
            if previousScreen == .challenge || previousScreen == .repair || previousScreen == .logout {
                screen = .accounts
            } else if previousScreen == .switchAccount {
                screen = .accounts
            }
            status = hadPendingRequest ? .cancelled : .idle
        }

        self.accountSnapshots = accountSnapshots
        self.activeAccountID = activeAccountID
        self.loginScope = loginScope
        accountOrderingFences = nextOrderingFences
        if scopeChanged, screen == .signIn {
            signInPresentation = AccountSignInPresentation(
                id: UUID(),
                activeAccount: accountSnapshots.first { $0.reference.accountID == activeAccountID }?.reference,
                scope: loginScope
            )
        }
        if scopeChanged || self.challengeProgress != challengeProgress {
            acceptExternalChallengeProgress(challengeProgress)
        }
    }

    func showSignIn(
        expectedAccount: AccountReference?,
        expectedScope: AccountTeamScope?,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard currentAccount?.reference == expectedAccount, expectedScope == loginScope else {
            status = .failure(.staleGeneration)
            return
        }
        dismissCurrentPresentation()
        currentLoginOperation = nil
        loginForm.clearAll()
        signInPresentation = AccountSignInPresentation(
            id: UUID(), activeAccount: expectedAccount, scope: expectedScope
        )
        logoutPresentation = nil
        screen = .signIn
        status = .idle
    }

    func showAccounts(expectedIdentity: AccountScreenIdentity, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard screenIdentity == expectedIdentity else { return }
        clearInput(for: expectedIdentity)
        dismissCurrentPresentation()
        signInPresentation = nil
        logoutPresentation = nil
        switchPresentationID = nil
        switchSourceReference = nil
        screen = .accounts
    }

    func cancelSignIn(presentationID: UUID, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard signInPresentation?.id == presentationID else { return }
        loginForm.clear(for: presentationID)
        showAccounts(expectedIdentity: screenIdentity, expectedPresentationLifetimeID: expectedPresentationLifetimeID)
    }

    func showSwitchAccount(expectedSource: AccountReference?, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard currentAccount?.reference == expectedSource else {
            status = .failure(.staleGeneration)
            return
        }
        dismissCurrentPresentation()
        signInPresentation = nil
        logoutPresentation = nil
        switchSourceReference = expectedSource
        switchPresentationID = UUID()
        switchDrainPolicy = nil
        screen = .switchAccount
        status = .idle
    }

    func showLogout(expectedAccount: AccountReference, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID), !isWorking else { return }
        guard currentAccount?.reference == expectedAccount else {
            status = .failure(.staleGeneration)
            return
        }
        dismissCurrentPresentation()
        signInPresentation = nil
        let expectedEpoch = scopeEpoch
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        startRequest(in: expectedEpoch) { [accountsPort] in
            try await accountsPort.prepareLogout(expectedAccount, operation: operation)
        } onSuccess: { [weak self] context in
            guard let self, self.currentAccount?.reference == expectedAccount,
                  context.account == expectedAccount, context.operation == operation else {
                self?.status = .failure(.staleGeneration)
                return
            }
            self.logoutPresentation = AccountLogoutPresentation(
                id: UUID(), ownerContext: context, scope: self.loginScope, scopeEpoch: expectedEpoch
            )
            self.logoutForm.begin(self.logoutPresentation?.id)
            self.screen = .logout
            self.status = .idle
        }
    }

    func loginValues(for presentationID: UUID) -> (email: String, password: String)? {
        loginForm.values(for: presentationID, currentID: signInPresentation?.id)
    }

    func setLoginEmail(_ value: String, presentationID: UUID) {
        loginForm.setEmail(value, for: presentationID, currentID: signInPresentation?.id)
    }

    func setLoginPassword(_ value: String, presentationID: UUID) {
        loginForm.setPassword(value, for: presentationID, currentID: signInPresentation?.id)
    }

    func clearLoginInput(presentationID: UUID) {
        loginForm.clear(for: presentationID)
    }

    func challengeAnswerValue(for presentationID: UUID) -> String {
        challengeAnswer.value(for: presentationID, currentID: challengePresentationID)
    }

    func setChallengeAnswer(_ value: String, presentationID: UUID) {
        challengeAnswer.set(value, for: presentationID, currentID: challengePresentationID)
    }

    func clearChallengeAnswer(presentationID: UUID) {
        challengeAnswer.clear(for: presentationID)
    }

    func logoutRetentionValue(for presentationID: UUID) -> LogoutRetention? {
        logoutForm.retention(for: presentationID, current: logoutPresentation?.id)
    }

    func setSigningIdentityRetention(_ value: ScopedMaterialRetention?, presentationID: UUID) {
        logoutForm.setSigningIdentities(value, for: presentationID, current: logoutPresentation?.id)
    }

    func signingIdentityRetentionValue(for presentationID: UUID) -> ScopedMaterialRetention? {
        logoutForm.signingIdentitiesValue(for: presentationID, current: logoutPresentation?.id)
    }

    func setProviderStateRetention(_ value: ScopedMaterialRetention?, presentationID: UUID) {
        logoutForm.setProviderState(value, for: presentationID, current: logoutPresentation?.id)
    }

    func providerStateRetentionValue(for presentationID: UUID) -> ScopedMaterialRetention? {
        logoutForm.providerStateValue(for: presentationID, current: logoutPresentation?.id)
    }

    func setAnisetteHeaderRetention(_ value: ScopedMaterialRetention?, presentationID: UUID) {
        logoutForm.setAnisetteHeaders(value, for: presentationID, current: logoutPresentation?.id)
    }

    func anisetteHeaderRetentionValue(for presentationID: UUID) -> ScopedMaterialRetention? {
        logoutForm.anisetteHeadersValue(for: presentationID, current: logoutPresentation?.id)
    }

    func setSideSignHeaderRetention(_ value: ScopedMaterialRetention?, presentationID: UUID) {
        logoutForm.setSideSignHeaders(value, for: presentationID, current: logoutPresentation?.id)
    }

    func sideSignHeaderRetentionValue(for presentationID: UUID) -> ScopedMaterialRetention? {
        logoutForm.sideSignHeadersValue(for: presentationID, current: logoutPresentation?.id)
    }

    func setSwitchDrainPolicy(
        _ value: DrainPolicy?,
        presentationID: UUID,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard switchPresentationID == presentationID else { return }
        switchDrainPolicy = value.map { (presentationID, $0) }
    }

    func switchDrainPolicyValue(
        for presentationID: UUID,
        expectedPresentationLifetimeID: UUID? = nil
    ) -> DrainPolicy? {
        guard admits(expectedPresentationLifetimeID) else { return nil }
        guard switchPresentationID == presentationID,
              switchDrainPolicy?.presentationID == presentationID else { return nil }
        return switchDrainPolicy?.value
    }

    func switchSource(for presentationID: UUID) -> AccountReference? {
        guard switchPresentationID == presentationID else { return nil }
        return switchSourceReference
    }

    func clearAllTransientInputs() {
        loginForm.clearAll()
        challengeAnswer.clearAll()
        logoutForm.clearAll()
    }

    func submitCurrentLogin(presentationID: UUID, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard !isWorking,
              screen == .signIn,
              let presentation = signInPresentation,
              presentation.id == presentationID,
              presentation.activeAccount == currentAccount?.reference,
              presentation.scope == loginScope else {
            status = .failure(.staleGeneration)
            return
        }
        guard presentation.scope != nil else {
            loginForm.clear(for: presentationID)
            status = .failure(.unavailable)
            return
        }
        guard let values = loginForm.values(for: presentationID, currentID: signInPresentation?.id) else {
            status = .failure(.invalidInput)
            return
        }
        loginForm.clear(for: presentationID)
        submitLogin(email: values.email, password: values.password, presentationID: presentationID)
    }

    func submitLogin(email: String, password: String, presentationID: UUID) {
        guard !isWorking else { return }
        guard screen == .signIn,
              let presentation = signInPresentation,
              presentation.id == presentationID,
              presentation.activeAccount == currentAccount?.reference,
              presentation.scope == loginScope else {
            status = .failure(.staleGeneration)
            return
        }
        guard let scope = presentation.scope else {
            status = .failure(.unavailable)
            return
        }

        let operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID())
        )
        let input: LoginInput
        do {
            input = try makeLoginInput(operation, scope, email, password)
        } catch {
            status = .failure(.invalidInput)
            return
        }
        guard input.operation == operation,
              input.scope == scope,
              input.emailLocator.rawValue == email,
              input.password.issuer == .appPresentation,
              input.password.intendedConsumer == .accounts,
              input.password.purpose == .accountCredential,
              input.password.operation == operation,
              input.password.scope == scope.scope,
              input.password.generations == scope.generations else {
            status = .failure(.invalidInput)
            return
        }

        currentLoginOperation = operation
        loginForm.clear(for: presentationID)
        signInPresentation = nil
        let expectedEpoch = scopeEpoch
        startRequest(in: expectedEpoch, authenticationOperation: operation) { [beginSignIn, decisionPort] in
            try await beginSignIn(input, decisionPort)
        } onSuccess: { [weak self] observed in
            guard let self else { return }
            let snapshot: AccountSnapshot
            switch observed {
            case .signedIn(let account):
                snapshot = account
            case .interactionRequired(let progress):
                self.acceptChallengeProgress(progress, expectedOperation: operation, expectedPresentationID: nil)
                return
            }
            guard snapshot.reference.accountID == input.scope.accountID,
                  snapshot.reference.generation == input.scope.generations.account else {
                self.currentLoginOperation = nil
                self.status = .failure(.staleGeneration)
                return
            }
            guard self.receiveOwnerSnapshot(snapshot) else {
                self.currentLoginOperation = nil
                self.status = .failure(.staleGeneration)
                return
            }
            self.currentLoginOperation = nil
            self.signInPresentation = nil
            self.screen = .accounts
            self.status = .idle
        }
    }

    func submitChallenge(
        answer: String,
        presentationID: UUID,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard !isWorking else { return }
        guard
              presentationID == challengePresentationID,
              let challenge = currentChallenge,
              loginScope == challenge.scope else {
            status = .failure(.staleGeneration)
            return
        }
        guard currentLoginOperation == nil || currentLoginOperation == challenge.operation else {
            status = .failure(.staleGeneration)
            return
        }

        challengeAnswer.clear(for: presentationID)
        let input: SecretInput
        do {
            input = try makeChallengeInput(challenge, answer)
        } catch {
            status = .failure(.invalidInput)
            return
        }
        guard input.issuer == .appPresentation,
              input.intendedConsumer == .accounts,
              input.purpose == .accountChallenge,
              input.operation == challenge.operation,
              input.scope == challenge.scope.scope,
              input.generations == challenge.scope.generations else {
            status = .failure(.staleGeneration)
            return
        }

        let expectedEpoch = scopeEpoch
        startRequest(
            in: expectedEpoch,
            challengePresentationID: presentationID,
            authenticationOperation: challenge.operation
        ) { [accountsPort] in
            try await accountsPort.answerChallenge(challenge, answer: input)
        } onSuccess: { [weak self] progress in
            guard let self else { return }
            self.acceptChallengeProgress(
                progress,
                expectedOperation: challenge.operation,
                expectedPresentationID: presentationID
            )
        }
    }

    func restoreCurrentAccount(
        expectedAccount: AccountReference,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard !isWorking else { return }
        guard let account = currentAccount, account.reference == expectedAccount else {
            status = .failure(.staleGeneration)
            return
        }
        let accountID = expectedAccount.accountID
        let expectedEpoch = scopeEpoch
        startRequest(in: expectedEpoch) { [accountsPort] in
            try await accountsPort.restore(accountID)
        } onSuccess: { [weak self] sessionStatus in
            self?.status = .session(sessionStatus)
        }
    }

    func selectTeam(
        _ membership: TeamMembershipReference,
        expectedAccount: AccountReference,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard !isWorking else { return }
        guard let account = currentAccount,
              account.reference == expectedAccount,
              account.memberships.contains(where: { $0.reference == membership }),
              membership.accountTeam.accountID == expectedAccount.accountID else {
            status = .failure(.staleGeneration)
            return
        }
        let expectedGeneration = account.reference.generation.rawValue
        let expectedEpoch = scopeEpoch
        startRequest(in: expectedEpoch) { [accountsPort] in
            try await accountsPort.selectTeam(membership.membershipID, expectedGeneration: expectedGeneration)
        } onSuccess: { [weak self] in
            self?.status = .waitingForOwnerState
        }
    }

    func switchAccount(
        to target: AccountReference,
        from source: AccountReference?,
        presentationID: UUID,
        policy: DrainPolicy,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard !isWorking,
              screen == .switchAccount,
              switchPresentationID == presentationID,
              switchSourceReference == source,
              currentAccount?.reference == source,
              target.accountID != activeAccountID,
              switchableAccounts.contains(where: { $0.reference == target }) else {
            status = .failure(.staleGeneration)
            return
        }
        let expectedEpoch = scopeEpoch
        startRequest(in: expectedEpoch) { [accountsPort] in
            try await accountsPort.switchAccount(target.accountID, policy: policy)
        } onSuccess: { [weak self] in
            self?.status = .waitingForOwnerState
            self?.switchPresentationID = nil
            self?.switchSourceReference = nil
            self?.switchDrainPolicy = nil
            self?.screen = .accounts
        }
    }

    func logoutCurrentAccount(
        retention: LogoutRetention,
        presentation: AccountLogoutPresentation,
        expectedPresentationLifetimeID: UUID? = nil
    ) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard !isWorking else { return }
        guard screen == .logout,
              logoutPresentation == presentation,
              presentation.scopeEpoch == scopeEpoch,
              presentation.scope == loginScope,
              let account = currentAccount,
              account.reference == presentation.account else {
            status = .failure(.staleGeneration)
            return
        }
        let request = AccountLogoutRequest(context: presentation.ownerContext, retention: retention)
        let expectedEpoch = scopeEpoch
        logoutPresentation = nil
        logoutForm.clearAll()
        startRequest(in: expectedEpoch) { [accountsPort, decisionPort] in
            try await accountsPort.logout(request, decisions: decisionPort)
        } onSuccess: { [weak self] receipt in
            guard let self, receipt.request == request, receipt.accountCredentialsRemoved else {
                self?.status = .recoveryRequired
                return
            }
            self.activeAccountID = nil
            self.publishActiveAccountID(nil)
            self.currentLoginOperation = nil
            self.logoutPresentation = nil
            self.scopeEpoch = UUID()
            self.status = .signedOut
            self.screen = .accounts
        }
    }

    func dismissChallenge(presentationID: UUID, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard presentationID == challengePresentationID else { return }
        challengeAnswer.clear(for: presentationID)
        if pendingChallengePresentationID == presentationID {
            cancelPendingRequest(publishCancellation: true)
        }
        currentChallenge = nil
        challengePresentationID = nil
        screen = .accounts
    }

    func dismissRepair(presentationID: UUID, expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        guard presentationID == repairPresentationID else { return }
        challengeAnswer.clearAll()
        currentRepair = nil
        repairPresentationID = nil
        screen = .accounts
    }

    func activatePresentationLifetime() {
        guard !isPresentationActive else { return }
        isPresentationActive = true
        if let challengeProgress {
            acceptChallengeProgress(
                challengeProgress,
                expectedOperation: nil,
                expectedPresentationID: nil,
                allowSameRevisionReactivation: true
            )
        }
    }

    func dismissView(expectedPresentationLifetimeID: UUID? = nil) {
        guard admits(expectedPresentationLifetimeID) else { return }
        let hadPendingRequest = requestID != nil
        isPresentationActive = false
        presentationLifetimeID = UUID()
        scopeEpoch = UUID()
        cancelPendingRequest(publishCancellation: false)
        currentLoginOperation = nil
        pendingChallengePresentationID = nil
        currentChallenge = nil
        currentRepair = nil
        challengePresentationID = nil
        repairPresentationID = nil
        challengeAnswer.clearAll()
        loginForm.clearAll()
        logoutForm.clearAll()
        signInPresentation = nil
        logoutPresentation = nil
        switchPresentationID = nil
        switchSourceReference = nil
        switchDrainPolicy = nil
        screen = .accounts
        status = hadPendingRequest ? .cancelled : .idle
    }

    func waitForPendingRequest() async {
        await operationTask?.value
    }

    private func startRequest<Value: Sendable>(
        in expectedEpoch: UUID,
        challengePresentationID: UUID? = nil,
        authenticationOperation: OperationIdentity? = nil,
        operation: @escaping @MainActor () async throws -> Value,
        onSuccess: @escaping @MainActor (Value) -> Void
    ) {
        guard !isWorking else { return }
        let token = UUID()
        requestID = token
        pendingChallengePresentationID = challengePresentationID
        pendingRequestOperation = authenticationOperation
        isWorking = true
        status = .working
        operationTask = Task { [weak self] in
            do {
                let result = try await operation()
                guard let self,
                      self.requestID == token,
                      self.scopeEpoch == expectedEpoch,
                      !Task.isCancelled else { return }
                self.requestID = nil
                self.operationTask = nil
                self.isWorking = false
                self.pendingChallengePresentationID = nil
                self.pendingRequestOperation = nil
                onSuccess(result)
            } catch {
                guard let self,
                      self.requestID == token,
                      self.scopeEpoch == expectedEpoch else { return }
                self.requestID = nil
                self.operationTask = nil
                self.isWorking = false
                self.pendingChallengePresentationID = nil
                self.pendingRequestOperation = nil
                self.recordFailure(error)
            }
        }
    }

    private func acceptExternalChallengeProgress(_ update: AccountChallengeProgress?) {
        guard let update else {
            if requestID != nil && (pendingChallengePresentationID != nil || challengeProgress != nil) {
                // This detaches the local observation. It does not claim that the owner
                // rolled back an answer already accepted by AccountsPort.
                cancelPendingRequest(publishCancellation: false)
            }
            currentChallenge = nil
            currentRepair = nil
            challengePresentationID = nil
            repairPresentationID = nil
            challengeAnswer.clearAll()
            challengeProgress = nil
            challengeProgressFingerprint = nil
            if screen == .challenge || screen == .repair { screen = .accounts }
            return
        }
        acceptChallengeProgress(update, expectedOperation: nil, expectedPresentationID: nil)
    }

    private func acceptChallengeProgress(
        _ update: AccountChallengeProgress,
        expectedOperation: OperationIdentity?,
        expectedPresentationID: UUID?,
        allowSameRevisionReactivation: Bool = false
    ) {
        guard expectedOperation == nil || expectedOperation == update.operation,
              expectedPresentationID == nil || expectedPresentationID == challengePresentationID,
              loginScope == update.scope,
              activeAccountID == nil || activeAccountID == update.scope.accountID,
              expectedOperation == nil || currentLoginOperation == nil || currentLoginOperation == update.operation else {
            status = .failure(.staleGeneration)
            return
        }

        let fingerprint: ChallengeProgressFingerprint
        switch update.progress {
        case .waiting(let challenge):
            guard challengeBelongsToCurrentContext(challenge, expectedOperation: expectedOperation) else {
                status = .failure(.staleGeneration)
                return
            }
            fingerprint = .waiting(challenge.rawValue)
        case .succeeded(let snapshot):
            guard snapshot.reference.accountID == update.scope.accountID,
                  snapshot.reference.generation == update.scope.generations.account,
                  currentChallenge?.operation == update.operation || expectedPresentationID == nil else {
                status = .failure(.staleGeneration)
                return
            }
            fingerprint = .succeeded(snapshot.reference.accountID, snapshot.reference.revision, snapshot.reference.generation)
        case .repairRequired(let requirement):
            guard repairBelongsToCurrentContext(requirement, expectedOperation: expectedOperation) else {
                status = .failure(.staleGeneration)
                return
            }
            fingerprint = .repair(requirement.id)
        }

        let accountID = update.scope.accountID
        let generation = update.scope.generations.account
        guard let generation else {
            status = .failure(.staleGeneration)
            return
        }
        if let orderingFence = accountOrderingFences[accountID],
           generation.rawValue < orderingFence.generation.rawValue {
            status = .failure(.staleGeneration)
            return
        }

        let scopeKey = update.scope.scope
        let previousFence = accountOrderingFences[accountID]?.progress[scopeKey]
        var revisionAdvanced = false
        if let previousFence, previousFence.scope == update.scope {
            if update.revision < previousFence.revision {
                status = .failure(.staleGeneration)
                return
            }
            if update.revision == previousFence.revision {
                guard previousFence.fingerprint == fingerprint else {
                    status = .failure(.integrityFailure)
                    return
                }
                if !allowSameRevisionReactivation || progressIsAlreadyPresented(update, fingerprint: fingerprint) {
                    return
                }
            } else {
                revisionAdvanced = true
            }
        }

        let progressFenceCount = retainedChallengeProgressFenceCount
        let supersededProgressFenceCount = accountOrderingFences[accountID]?.progress.values.filter {
            ($0.scope.generations.account?.rawValue ?? 0) < generation.rawValue
        }.count ?? 0
        let retainedAfterGenerationAdvance = progressFenceCount - supersededProgressFenceCount
        if previousFence == nil,
           retainedAfterGenerationAdvance >= Self.maximumChallengeProgressFenceCount {
            status = .failure(.unavailable)
            return
        }
        if accountOrderingFences[accountID] == nil,
           accountOrderingFences.count >= Self.maximumAccountOrderingFenceCount {
            status = .failure(.unavailable)
            return
        }

        let replacesCurrentProgress = challengeProgressFingerprint != fingerprint || revisionAdvanced
        if replacesCurrentProgress, requestID != nil {
            let isChallengeResponse = pendingChallengePresentationID != nil
            let continuesCurrentAttempt = pendingRequestOperation == update.operation
            if isChallengeResponse || !continuesCurrentAttempt {
                // This cancels only the obsolete local task. It does not roll back an owner
                // authentication effect that may already have committed.
                cancelPendingRequest(publishCancellation: false)
            } else {
                // The same owner attempt has advanced. Detach its login completion so it
                // cannot overwrite this progress, while allowing the owner operation to finish.
                detachPendingRequest()
            }
        }

        var orderingFence = accountOrderingFences[accountID] ?? AccountOrderingFence(
            generation: generation,
            accountRevision: accountSnapshots.first(where: { $0.reference.accountID == accountID })?.reference.revision,
            progress: [:]
        )
        if generation.rawValue > orderingFence.generation.rawValue {
            orderingFence.generation = generation
            orderingFence.accountRevision = nil
            orderingFence.progress = orderingFence.progress.filter {
                ($0.value.scope.generations.account?.rawValue ?? 0) >= generation.rawValue
            }
        }
        orderingFence.progress[scopeKey] = ChallengeProgressRevisionFence(
            scope: update.scope,
            revision: update.revision,
            fingerprint: fingerprint
        )
        accountOrderingFences[accountID] = orderingFence
        challengeProgressFingerprint = fingerprint
        currentLoginOperation = update.operation

        switch update.progress {
        case .waiting(let challenge):
            challengeAnswer.clearAll()
            currentChallenge = challenge
            currentRepair = nil
            challengeProgress = update
            challengePresentationID = UUID()
            repairPresentationID = nil
            logoutPresentation = nil
            screen = .challenge
            status = .idle
            publishChallengeProgress(update)
        case .succeeded(let snapshot):
            guard receiveOwnerSnapshot(snapshot) else {
                status = .failure(.staleGeneration)
                return
            }
            currentChallenge = nil
            currentRepair = nil
            challengePresentationID = nil
            repairPresentationID = nil
            challengeProgress = update
            publishChallengeProgress(update)
            currentLoginOperation = nil
            screen = .accounts
            status = .idle
        case .repairRequired(let requirement):
            challengeAnswer.clearAll()
            currentChallenge = nil
            currentRepair = requirement
            challengeProgress = update
            challengePresentationID = nil
            repairPresentationID = UUID()
            logoutPresentation = nil
            screen = .repair
            status = .recoveryRequired
            publishChallengeProgress(update)
        }
    }

    private func progressIsAlreadyPresented(
        _ update: AccountChallengeProgress,
        fingerprint: ChallengeProgressFingerprint
    ) -> Bool {
        guard challengeProgress == update,
              challengeProgressFingerprint == fingerprint else { return false }
        switch update.progress {
        case .waiting(let challenge):
            return screen == .challenge && currentChallenge == challenge
        case .repairRequired(let requirement):
            return screen == .repair && currentRepair == requirement
        case .succeeded(let snapshot):
            return activeAccountID == snapshot.reference.accountID
                && currentAccount?.reference == snapshot.reference
        }
    }

    private func canRetainOwnerUpdate(
        accountSnapshots incoming: [AccountSnapshot],
        challengeProgress: AccountChallengeProgress?
    ) -> Bool {
        let incomingIDs = Set(incoming.map(\.reference.accountID))
        let omittedIDs = self.accountSnapshots
            .filter { !incomingIDs.contains($0.reference.accountID) }
            .map(\.reference.accountID)
        var requiredAccountIDs = Set(omittedIDs.filter { accountOrderingFences[$0] == nil })
        if let challengeProgress, accountOrderingFences[challengeProgress.scope.accountID] == nil {
            requiredAccountIDs.insert(challengeProgress.scope.accountID)
        }
        guard accountOrderingFences.count + requiredAccountIDs.count <= Self.maximumAccountOrderingFenceCount else {
            return false
        }

        guard let challengeProgress else { return true }
        let existingProgress = accountOrderingFences[challengeProgress.scope.accountID]?.progress[
            challengeProgress.scope.scope
        ]
        var highestGenerations = incoming.reduce(into: [AccountID: UInt64]()) { result, snapshot in
            let accountID = snapshot.reference.accountID
            result[accountID] = max(result[accountID] ?? 0, snapshot.reference.generation.rawValue)
        }
        if let generation = challengeProgress.scope.generations.account {
            let accountID = challengeProgress.scope.accountID
            highestGenerations[accountID] = max(highestGenerations[accountID] ?? 0, generation.rawValue)
        }
        let progressFenceCount = retainedChallengeProgressFenceCount
        let reclaimable = accountOrderingFences.reduce(into: 0) { count, item in
            guard let newest = highestGenerations[item.key], newest > item.value.generation.rawValue else { return }
            count += item.value.progress.values.filter {
                ($0.scope.generations.account?.rawValue ?? 0) < newest
            }.count
        }
        let projectedProgressCount = progressFenceCount - reclaimable
        let priorFenceCanSurviveAdvance: Bool
        if let prior = existingProgress,
           let newest = highestGenerations[challengeProgress.scope.accountID],
           (prior.scope.generations.account?.rawValue ?? 0) < newest {
            priorFenceCanSurviveAdvance = false
        } else {
            priorFenceCanSurviveAdvance = existingProgress != nil
        }
        return priorFenceCanSurviveAdvance || projectedProgressCount < Self.maximumChallengeProgressFenceCount
    }

    private func challengeBelongsToCurrentContext(
        _ challenge: ChallengeID,
        expectedOperation: OperationIdentity?
    ) -> Bool {
        guard activeAccountID == nil || activeAccountID == challenge.scope.accountID,
              loginScope == challenge.scope,
              expectedOperation == nil || expectedOperation == challenge.operation,
              expectedOperation == nil || currentLoginOperation == nil || currentLoginOperation == challenge.operation else {
            return false
        }
        return true
    }

    private func repairBelongsToCurrentContext(
        _ requirement: AccountRepairRequirement,
        expectedOperation: OperationIdentity?
    ) -> Bool {
        guard activeAccountID == nil || activeAccountID == requirement.scope.accountID,
              loginScope == requirement.scope,
              expectedOperation == nil || expectedOperation == requirement.operation,
              expectedOperation == nil || currentLoginOperation == nil || currentLoginOperation == requirement.operation else {
            return false
        }
        return true
    }

    private func receiveOwnerSnapshot(_ snapshot: AccountSnapshot) -> Bool {
        guard Self.ownerSnapshotsAreNotStale(
            [snapshot],
            comparedTo: accountSnapshots,
            orderingFences: accountOrderingFences
        ) else {
            return false
        }
        if accountOrderingFences[snapshot.reference.accountID] == nil,
           accountOrderingFences.count >= Self.maximumAccountOrderingFenceCount {
            return false
        }
        var updated = accountSnapshots
        if let index = updated.firstIndex(where: { $0.reference.accountID == snapshot.reference.accountID }) {
            updated[index] = snapshot
        } else {
            updated.append(snapshot)
        }
        accountSnapshots = updated
        if var fence = accountOrderingFences[snapshot.reference.accountID] {
            if snapshot.reference.generation.rawValue > fence.generation.rawValue {
                fence.generation = snapshot.reference.generation
                fence.accountRevision = snapshot.reference.revision
                fence.progress = fence.progress.filter {
                    ($0.value.scope.generations.account?.rawValue ?? 0) >= snapshot.reference.generation.rawValue
                }
            } else if snapshot.reference.generation == fence.generation,
                      snapshot.reference.revision.rawValue > (fence.accountRevision?.rawValue ?? 0) {
                fence.accountRevision = snapshot.reference.revision
            }
            accountOrderingFences[snapshot.reference.accountID] = fence
        }
        publishAccountSnapshots(updated)
        activeAccountID = snapshot.reference.accountID
        publishActiveAccountID(snapshot.reference.accountID)
        scopeEpoch = UUID()
        return true
    }

    private func recordFailure(_ error: any Error) {
        if Task.isCancelled {
            status = .cancelled
            return
        }
        if screen == .signIn, signInPresentation == nil {
            signInPresentation = AccountSignInPresentation(
                id: UUID(), activeAccount: currentAccount?.reference, scope: loginScope
            )
        }
        guard let failure = error as? Failure else {
            status = .failure(.backendFailure)
            return
        }
        switch failure.code {
        case .partialEffect, .unknownOutcome:
            status = .recoveryRequired
        case .cancelled:
            status = .cancelled
        default:
            status = .failure(failure.code)
        }
    }

    private func supersedePendingRequest() {
        cancelPendingRequest(publishCancellation: false)
    }

    private func cancelPendingRequest(publishCancellation: Bool) {
        guard requestID != nil else { return }
        requestID = nil
        operationTask?.cancel()
        operationTask = nil
        isWorking = false
        pendingChallengePresentationID = nil
        pendingRequestOperation = nil
        currentLoginOperation = nil
        if publishCancellation { status = .cancelled }
    }

    private func detachPendingRequest() {
        guard requestID != nil else { return }
        requestID = nil
        operationTask = nil
        isWorking = false
        pendingChallengePresentationID = nil
        pendingRequestOperation = nil
    }

    private func admits(_ expectedPresentationLifetimeID: UUID?) -> Bool {
        guard isPresentationActive else { return false }
        guard let expectedPresentationLifetimeID else { return true }
        return expectedPresentationLifetimeID == presentationLifetimeID
    }

    private func dismissCurrentPresentation() {
        if screen == .challenge, let challengePresentationID {
            dismissChallenge(presentationID: challengePresentationID)
        } else if screen == .repair, let repairPresentationID {
            dismissRepair(presentationID: repairPresentationID)
        } else {
            cancelPendingRequest(publishCancellation: true)
        }
    }

    private func clearInput(for identity: AccountScreenIdentity) {
        guard let id = identity.presentationID else { return }
        switch identity.screen {
        case .signIn: loginForm.clear(for: id)
        case .challenge: challengeAnswer.clear(for: id)
        case .logout:
            guard logoutForm.presentationID == id else { return }
            logoutForm.clearAll()
        case .repair, .accounts, .switchAccount: break
        }
    }

    private static func hasUniqueAccountIdentities(_ snapshots: [AccountSnapshot]) -> Bool {
        let identities = snapshots.map(\.reference.accountID)
        return Set(identities).count == identities.count
    }

    private static func ownerSnapshotsAreNotStale(
        _ incoming: [AccountSnapshot],
        comparedTo current: [AccountSnapshot],
        orderingFences: [AccountID: AccountOrderingFence]
    ) -> Bool {
        for candidate in incoming {
            if let fence = orderingFences[candidate.reference.accountID] {
                let incomingGeneration = candidate.reference.generation.rawValue
                let acceptedGeneration = fence.generation.rawValue
                guard incomingGeneration >= acceptedGeneration else { return false }
                if incomingGeneration == acceptedGeneration,
                   let acceptedRevision = fence.accountRevision,
                   candidate.reference.revision.rawValue < acceptedRevision.rawValue {
                    return false
                }
            }
            guard let existing = current.first(where: { $0.reference.accountID == candidate.reference.accountID }) else {
                continue
            }
            let incomingGeneration = candidate.reference.generation.rawValue
            let currentGeneration = existing.reference.generation.rawValue
            guard incomingGeneration >= currentGeneration else { return false }
            if incomingGeneration == currentGeneration,
               candidate.reference.revision.rawValue < existing.reference.revision.rawValue {
                return false
            }
        }
        return true
    }
}

/// M01 account presentation. Snapshot and challenge values are owner-fed bindings; the view
/// does not create an account repository or infer authority from cached values.
enum AccountControlAccessibility {
    static let emailField = "account.email"
    static let passwordField = "account.password"
    static let signInOpen = "account.sign-in.open"
    static let signInSubmit = "account.sign-in.submit"
    static let challengeField = "account.challenge.answer"
    static let challengeSubmit = "account.challenge.submit"
    static let challengeDismiss = "account.challenge.dismiss"
    static let repairDismiss = "account.repair.dismiss"
    static let logoutOpen = "account.logout.open"
    static let logoutConfirm = "account.logout.confirm"

    static let signInOpenLabel = String(localized: "Sign in")
    static let signInSubmitLabel = String(localized: "Continue with Apple Account")
    static let passwordFieldLabel = String(localized: "Password")
    static let challengeFieldLabel = String(localized: "Verification code")
    static let challengeSubmitLabel = String(localized: "Verify account")
    static let challengeDismissLabel = String(localized: "Cancel verification")
    static let repairDismissLabel = String(localized: "Return to accounts")
    static let logoutOpenLabel = String(localized: "Sign out")
    static let logoutConfirmLabel = String(localized: "Confirm sign out")
    static let emailFieldLabel = String(localized: "Apple Account email")

    static let labels: [String: String] = [
        signInOpen: signInOpenLabel,
        signInSubmit: signInSubmitLabel,
        emailField: emailFieldLabel,
        passwordField: passwordFieldLabel,
        challengeField: challengeFieldLabel,
        challengeSubmit: challengeSubmitLabel,
        challengeDismiss: challengeDismissLabel,
        repairDismiss: repairDismissLabel,
        logoutOpen: logoutOpenLabel,
        logoutConfirm: logoutConfirmLabel
    ]
}

struct AccountSignInFields: View {
    @Binding var email: String
    @Binding var password: String
    let isWorking: Bool
    let onSubmit: () -> Void

    var body: some View {
        Section("Sign in") {
            TextField("Apple Account email", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(AccountControlAccessibility.emailFieldLabel)
                .accessibilityIdentifier(AccountControlAccessibility.emailField)

            SecureField("Password", text: $password)
                .textContentType(.password)
                .accessibilityLabel(AccountControlAccessibility.passwordFieldLabel)
                .accessibilityIdentifier(AccountControlAccessibility.passwordField)

            Button {
                onSubmit()
            } label: {
                Text("Continue")
            }
            .disabled(isWorking || email.isEmpty || password.isEmpty)
            .accessibilityLabel(AccountControlAccessibility.signInSubmitLabel)
            .accessibilityIdentifier(AccountControlAccessibility.signInSubmit)
        }
    }
}

struct AccountChallengeFields: View {
    let description: String
    let methods: String?
    @Binding var answer: String
    let isWorking: Bool
    let canVerify: Bool
    let onVerify: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        Section("Verification") {
            Text(description)
                .accessibilityIdentifier("account.challenge.description")
            if let methods {
                Text(methods)
                    .foregroundColor(.secondary)
                    .accessibilityIdentifier("account.challenge.methods")
            }
            SecureField("Verification code", text: $answer)
                .textContentType(.oneTimeCode)
                .accessibilityLabel(AccountControlAccessibility.challengeFieldLabel)
                .accessibilityIdentifier(AccountControlAccessibility.challengeField)
            Button("Verify") { onVerify(answer) }
                .disabled(isWorking || !canVerify)
                .accessibilityLabel(AccountControlAccessibility.challengeSubmitLabel)
                .accessibilityIdentifier(AccountControlAccessibility.challengeSubmit)
            Button("Cancel", role: .cancel, action: onDismiss)
                .accessibilityLabel(AccountControlAccessibility.challengeDismissLabel)
                .accessibilityIdentifier(AccountControlAccessibility.challengeDismiss)
        }
    }
}

struct AccountActionButton: View {
    let title: String
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let isEnabled: Bool
    let role: ButtonRole?
    let action: () -> Void

    init(
        title: String,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        isEnabled: Bool,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.isEnabled = isEnabled
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            Text(title)
        }
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

#if DEBUG
/// Explicit, no-effect screen used only by the UI test runner to inspect SwiftUI's real
/// accessibility tree for the account controls. The normal application shell is unchanged.
struct AccountAccessibilityRuntimeFixture: View {
    static let launchArgument = "--bst-app-0016-accessibility"

    @State private var email = ""
    @State private var password = ""
    @State private var challengeAnswer = ""
    var body: some View {
        NavigationView {
            Form {
                AccountSignInFields(
                    email: $email,
                    password: $password,
                    isWorking: false,
                    onSubmit: {}
                )
                AccountChallengeFields(
                    description: "Enter the verification code.",
                    methods: "One-time code",
                    answer: $challengeAnswer,
                    isWorking: true,
                    canVerify: false,
                    onVerify: { _ in },
                    onDismiss: {}
                )
                Section("Account repair") {
                    AccountActionButton(
                        title: "Return to accounts",
                        accessibilityLabel: AccountControlAccessibility.repairDismissLabel,
                        accessibilityIdentifier: AccountControlAccessibility.repairDismiss,
                        isEnabled: true,
                        action: {}
                    )
                }
                Section("Sign out") {
                    AccountActionButton(
                        title: "Confirm sign out",
                        accessibilityLabel: AccountControlAccessibility.logoutConfirmLabel,
                        accessibilityIdentifier: AccountControlAccessibility.logoutConfirm,
                        isEnabled: false,
                        role: .destructive,
                        action: {}
                    )
                }
            }
            .navigationTitle("Account controls")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
#endif

struct AccountView: View {
    static let passwordFieldAccessibilityIdentifier = AccountControlAccessibility.passwordField
    static let challengeFieldAccessibilityIdentifier = AccountControlAccessibility.challengeField
    static let logoutConfirmationAccessibilityIdentifier = AccountControlAccessibility.logoutConfirm
    static let accessibilityContract: Set<String> = Set(AccountControlAccessibility.labels.keys)

    @Binding private var accountSnapshots: [AccountSnapshot]
    @Binding private var activeAccountID: AccountID?
    @Binding private var challengeProgress: AccountChallengeProgress?
    @Binding private var loginScope: AccountTeamScope?
    @StateObject private var model: AccountPresentationModel

    init(
        accountSnapshots: Binding<[AccountSnapshot]>,
        activeAccountID: Binding<AccountID?>,
        challengeProgress: Binding<AccountChallengeProgress?>,
        loginScope: Binding<AccountTeamScope?>,
        accountsPort: any AccountsPort,
        decisionPort: any DecisionPort,
        makeLoginInput: @escaping AccountLoginInputFactory,
        makeChallengeInput: @escaping AccountChallengeInputFactory,
        beginSignIn: AccountSignInAction? = nil
    ) {
        self._accountSnapshots = accountSnapshots
        self._activeAccountID = activeAccountID
        self._challengeProgress = challengeProgress
        self._loginScope = loginScope
        _model = StateObject(wrappedValue: AccountPresentationModel(
            accountSnapshots: accountSnapshots.wrappedValue,
            activeAccountID: activeAccountID.wrappedValue,
            challengeProgress: challengeProgress.wrappedValue,
            loginScope: loginScope.wrappedValue,
            accountsPort: accountsPort,
            decisionPort: decisionPort,
            makeLoginInput: makeLoginInput,
            makeChallengeInput: makeChallengeInput,
            beginSignIn: beginSignIn,
            publishAccountSnapshots: { accountSnapshots.wrappedValue = $0 },
            publishActiveAccountID: { activeAccountID.wrappedValue = $0 },
            publishChallengeProgress: { challengeProgress.wrappedValue = $0 }
        ))
    }

    var body: some View {
        let presentationLifetimeID = model.presentationLifetimeID
        NavigationView {
            screenContent
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        if model.screen != .accounts {
                            let identity = model.screenIdentity
                            Button("Back") {
                                model.showAccounts(
                                    expectedIdentity: identity,
                                    expectedPresentationLifetimeID: presentationLifetimeID
                                )
                            }
                            .accessibilityIdentifier("account.back")
                        }
                    }
                }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .tint(Color("AccentColor"))
        .onAppear {
            model.activatePresentationLifetime()
        }
        .onChange(of: accountSnapshots) { snapshots in
            model.updateOwnerState(
                accountSnapshots: snapshots,
                activeAccountID: activeAccountID,
                challengeProgress: challengeProgress,
                loginScope: loginScope
            )
        }
        .onChange(of: activeAccountID) { accountID in
            model.updateOwnerState(
                accountSnapshots: accountSnapshots,
                activeAccountID: accountID,
                challengeProgress: challengeProgress,
                loginScope: loginScope
            )
        }
        .onChange(of: challengeProgress) { progress in
            model.updateOwnerState(
                accountSnapshots: accountSnapshots,
                activeAccountID: activeAccountID,
                challengeProgress: progress,
                loginScope: loginScope
            )
        }
        .onChange(of: loginScope) { scope in
            model.updateOwnerState(
                accountSnapshots: accountSnapshots,
                activeAccountID: activeAccountID,
                challengeProgress: challengeProgress,
                loginScope: scope
            )
        }
        .onDisappear {
            model.dismissView(expectedPresentationLifetimeID: presentationLifetimeID)
        }
    }

    @ViewBuilder
    private var screenContent: some View {
        switch model.screen {
        case .accounts:
            accountsScreen
        case .signIn:
            signInScreen
        case .challenge:
            challengeScreen
        case .repair:
            repairScreen
        case .switchAccount:
            switchAccountScreen
        case .logout:
            logoutScreen
        }
    }

    private var accountsScreen: some View {
        let expectedAccount = model.currentAccount?.reference
        let actions = accountRootPresentationActions(
            model: model,
            presentationLifetimeID: model.presentationLifetimeID
        )
        return Form {
            Section("Accounts") {
                if model.accountSnapshots.isEmpty {
                    Text("No saved accounts are available.")
                        .accessibilityIdentifier("account.empty")
                } else {
                    ForEach(model.accountSnapshots, id: \.reference.accountID) { account in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(account.displayName ?? String(localized: "Apple Account"))
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(accountStatus(account.status))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(account.displayName ?? String(localized: "Apple Account")), \(accountStatus(account.status))")
                        .accessibilityIdentifier("account.snapshot")
                    }
                }
            }

            if let account = model.currentAccount {
                Section("Teams") {
                    if account.memberships.isEmpty {
                        Text("No teams are available for this account.")
                            .accessibilityIdentifier("account.teams.empty")
                    } else {
                        ForEach(account.memberships, id: \.reference.membershipID) { membership in
                            Button {
                                actions.selectTeam(membership.reference)
                            } label: {
                                HStack {
                                    Text(membership.displayName)
                                    Spacer()
                                    if account.selectedMembership == membership.reference {
                                        Image(systemName: "checkmark")
                                            .accessibilityLabel("Selected team")
                                    }
                                }
                            }
                            .disabled(model.isWorking)
                            .accessibilityLabel("Select team \(membership.displayName)")
                            .accessibilityIdentifier("account.team.select")
                        }
                    }
                }

                Section("Account status") {
                    Text(accountStatus(account.status))
                        .accessibilityIdentifier("account.status.value")
                    Button("Check session status") {
                        actions.restore()
                    }
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("account.restore")
                }
            }

            Section("Account actions") {
                Button("Sign in") {
                    actions.signIn()
                }
                    .accessibilityLabel(AccountControlAccessibility.signInOpenLabel)
                    .accessibilityIdentifier(AccountControlAccessibility.signInOpen)
                if expectedAccount != nil, !model.switchableAccounts.isEmpty {
                    Button("Switch account") {
                        actions.switchAccount()
                    }
                    .accessibilityIdentifier("account.switch.open")
                }
                if expectedAccount != nil {
                    Button("Sign out", role: .destructive) {
                        actions.logout()
                    }
                    .accessibilityLabel(AccountControlAccessibility.logoutOpenLabel)
                    .accessibilityIdentifier(AccountControlAccessibility.logoutOpen)
                }
            }
            statusSection
        }
        .accessibilityIdentifier("account.screen")
    }

    private var signInScreen: some View {
        guard let presentation = model.signInPresentation else {
            return AnyView(Text("Sign-in is unavailable."))
        }
        let actions = accountSignInPresentationActions(
            model: model,
            presentation: presentation,
            presentationLifetimeID: model.presentationLifetimeID
        )
        return AnyView(
        Form {
            AccountSignInFields(
                email: loginEmailBinding(presentation.id),
                password: loginPasswordBinding(presentation.id),
                isWorking: model.isWorking,
                onSubmit: actions.submit
            )
            statusSection
        }
        )
    }

    private var challengeScreen: some View {
        guard let presentationID = model.challengePresentationID else {
            return AnyView(Text("Verification is unavailable."))
        }
        let actions = accountChallengePresentationActions(
            model: model,
            presentationID: presentationID,
            presentationLifetimeID: model.presentationLifetimeID
        )
        let methods = model.currentChallenge.map { challengeMethods($0.permittedMethods) }
        return AnyView(
            Form {
                AccountChallengeFields(
                    description: challengeDescription,
                    methods: methods,
                    answer: challengeAnswerBinding(presentationID),
                    isWorking: model.isWorking,
                    canVerify: !model.challengeAnswerValue(for: presentationID).isEmpty,
                    onVerify: actions.verify,
                    onDismiss: { actions.cancel() }
                )
                statusSection
            }
            .id(model.challengePresentationID)
        )
    }

    private var repairScreen: some View {
        guard let presentationID = model.repairPresentationID else {
            return AnyView(Text("Account repair is unavailable."))
        }
        let actions = accountRepairPresentationActions(
            model: model,
            presentationID: presentationID,
            presentationLifetimeID: model.presentationLifetimeID
        )
        return AnyView(
        Form {
            Section("Account repair") {
                Text(repairDescription)
                    .accessibilityIdentifier("account.repair.reason")
                Text("The account owner must provide the repair operation. This screen does not change account state.")
                    .foregroundColor(.secondary)
                    .accessibilityIdentifier("account.repair.owner-boundary")
                AccountActionButton(
                    title: "Return to accounts",
                    accessibilityLabel: AccountControlAccessibility.repairDismissLabel,
                    accessibilityIdentifier: AccountControlAccessibility.repairDismiss,
                    isEnabled: true,
                    action: actions.dismiss
                )
            }
            statusSection
        }
        .id(model.repairPresentationID)
        )
    }

    private var switchAccountScreen: some View {
        guard let presentationID = model.switchPresentationID,
              let source = model.switchSource(for: presentationID) else {
            return AnyView(Text("Account switching is unavailable."))
        }
        let presentationLifetimeID = model.presentationLifetimeID
        let policyBinding = switchPolicyBinding(presentationID, presentationLifetimeID: presentationLifetimeID)
        return Form {
            Section("Switch account") {
                Picker("Work handling", selection: policyBinding) {
                    Text("Choose a policy").tag(nil as DrainPolicy?)
                    ForEach(DrainPolicy.allCases, id: \.self) { policy in
                        Text(drainPolicyTitle(policy)).tag(Optional(policy))
                    }
                }
                .accessibilityIdentifier("account.switch.policy")

                if model.switchableAccounts.isEmpty {
                    Text("No other account snapshots are available.")
                } else {
                    ForEach(model.switchableAccounts, id: \.reference.accountID) { account in
                        Button(account.displayName ?? "Apple Account") {
                            guard let policy = model.switchDrainPolicyValue(
                                for: presentationID,
                                expectedPresentationLifetimeID: presentationLifetimeID
                            ) else { return }
                            model.switchAccount(
                                to: account.reference,
                                from: source,
                                presentationID: presentationID,
                                policy: policy,
                                expectedPresentationLifetimeID: presentationLifetimeID
                            )
                        }
                        .disabled(model.isWorking || model.switchDrainPolicyValue(
                            for: presentationID,
                            expectedPresentationLifetimeID: presentationLifetimeID
                        ) == nil)
                        .accessibilityLabel("Switch to \(account.displayName ?? "Apple Account")")
                        .accessibilityIdentifier("account.switch.submit")
                    }
                }
            }
            statusSection
        }
        .eraseToAnyView()
    }

    private var logoutScreen: some View {
        guard let presentation = model.logoutPresentation else {
            return AnyView(Text("Sign-out confirmation is unavailable."))
        }
        let actions = accountLogoutPresentationActions(
            model: model,
            presentation: presentation,
            presentationLifetimeID: model.presentationLifetimeID
        )
        return Form {
            Section("Sign out") {
                retentionPicker("Signing identities", selection: signingIdentityBinding(presentation.id)) {
                    ForEach(ScopedMaterialRetention.allCases, id: \.self) { value in
                        Text(retentionTitle(value)).tag(Optional(value))
                    }
                }
                retentionPicker("Provider state", selection: providerStateBinding(presentation.id)) {
                    ForEach(ScopedMaterialRetention.allCases, id: \.self) { value in
                        Text(retentionTitle(value)).tag(Optional(value))
                    }
                }
                retentionPicker("Anisette headers", selection: anisetteHeaderRetentionBinding(presentation.id)) {
                    ForEach(ScopedMaterialRetention.allCases, id: \.self) { value in
                        Text(retentionTitle(value)).tag(Optional(value))
                    }
                }
                retentionPicker("SideSign headers", selection: sideSignHeaderRetentionBinding(presentation.id)) {
                    ForEach(ScopedMaterialRetention.allCases, id: \.self) { value in
                        Text(retentionTitle(value)).tag(Optional(value))
                    }
                }
                Text("Account credentials are always removed by the account owner.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .accessibilityIdentifier("account.logout.credentials-policy")
                AccountActionButton(
                    title: "Confirm sign out",
                    accessibilityLabel: AccountControlAccessibility.logoutConfirmLabel,
                    accessibilityIdentifier: Self.logoutConfirmationAccessibilityIdentifier,
                    isEnabled: !model.isWorking && model.logoutRetentionValue(for: presentation.id) != nil,
                    role: .destructive
                ) {
                    guard let retention = model.logoutRetentionValue(for: presentation.id) else { return }
                    actions.confirm(retention)
                }
            }
            statusSection
        }
        .eraseToAnyView()
    }

    private var statusSection: some View {
        Section("Status") {
            Text(statusText)
                .accessibilityLabel(statusText)
                .accessibilityIdentifier("account.workflow.status")
            if model.isWorking {
                ProgressView("Working")
                    .accessibilityIdentifier("account.workflow.progress")
            }
        }
    }

    @ViewBuilder
    private func retentionPicker<Value: Hashable, Options: View>(
        _ title: String,
        selection: Binding<Value?>,
        @ViewBuilder options: () -> Options
    ) -> some View {
        Picker(title, selection: selection) {
            Text("Choose").tag(nil as Value?)
            options()
        }
    }

    private func loginEmailBinding(_ id: UUID) -> Binding<String> {
        Binding(get: { model.loginValues(for: id)?.email ?? "" }, set: { model.setLoginEmail($0, presentationID: id) })
    }

    private func loginPasswordBinding(_ id: UUID) -> Binding<String> {
        Binding(get: { model.loginValues(for: id)?.password ?? "" }, set: { model.setLoginPassword($0, presentationID: id) })
    }

    private func challengeAnswerBinding(_ id: UUID) -> Binding<String> {
        Binding(get: { model.challengeAnswerValue(for: id) }, set: { model.setChallengeAnswer($0, presentationID: id) })
    }

    private func switchPolicyBinding(_ id: UUID, presentationLifetimeID: UUID) -> Binding<DrainPolicy?> {
        Binding(
            get: {
                model.switchDrainPolicyValue(
                    for: id,
                    expectedPresentationLifetimeID: presentationLifetimeID
                )
            },
            set: {
                model.setSwitchDrainPolicy(
                    $0,
                    presentationID: id,
                    expectedPresentationLifetimeID: presentationLifetimeID
                )
            }
        )
    }

    private func signingIdentityBinding(_ id: UUID) -> Binding<ScopedMaterialRetention?> {
        Binding(get: { model.signingIdentityRetentionValue(for: id) }, set: { model.setSigningIdentityRetention($0, presentationID: id) })
    }

    private func providerStateBinding(_ id: UUID) -> Binding<ScopedMaterialRetention?> {
        Binding(get: { model.providerStateRetentionValue(for: id) }, set: { model.setProviderStateRetention($0, presentationID: id) })
    }

    private func anisetteHeaderRetentionBinding(_ id: UUID) -> Binding<ScopedMaterialRetention?> {
        Binding(get: { model.anisetteHeaderRetentionValue(for: id) }, set: { model.setAnisetteHeaderRetention($0, presentationID: id) })
    }

    private func sideSignHeaderRetentionBinding(_ id: UUID) -> Binding<ScopedMaterialRetention?> {
        Binding(get: { model.sideSignHeaderRetentionValue(for: id) }, set: { model.setSideSignHeaderRetention($0, presentationID: id) })
    }

    private var title: String {
        switch model.screen {
        case .accounts: "Accounts"
        case .signIn: "Sign in"
        case .challenge: "Verification"
        case .repair: "Account repair"
        case .switchAccount: "Switch account"
        case .logout: "Sign out"
        }
    }

    private var challengeDescription: String {
        guard let challenge = model.currentChallenge else { return "Verification is unavailable." }
        switch challenge.kind {
        case .twoFactor: return "Complete two-factor authentication to continue."
        case .trustedDevice: return "Confirm the request on a trusted device."
        case .accountRepair: return "The account owner requires additional verification."
        }
    }

    private var repairDescription: String {
        guard let repair = model.currentRepair else { return "Account repair is unavailable." }
        switch repair.reason {
        case .verificationRequired: return "Additional account verification is required."
        case .termsReview: return "The account owner requires a terms review."
        case .passwordChangeRequired: return "The account owner requires a password change."
        case .accountLocked: return "The account owner reports that the account is locked."
        case .providerRepairRequired: return "The selected provider requires repair."
        }
    }

    private var statusText: String {
        switch model.status {
        case .idle: "Ready"
        case .working: "Request in progress"
        case .cancelled: "Request cancelled"
        case .failure(let code): failureTitle(code)
        case .recoveryRequired: "The account owner requires recovery review."
        case .waitingForOwnerState: "Waiting for updated account state."
        case .signedOut: "Signed out."
        case .session(let status): sessionTitle(status)
        }
    }

    private func accountStatus(_ status: AccountLifecycleStatus) -> String {
        switch status {
        case .unverified: "Verification required"
        case .verified: "Verified account"
        case .signedOut: "Signed out"
        case .locked: "Locked"
        }
    }

    private func challengeMethods(_ methods: Set<ChallengeMethod>) -> String {
        let labels = methods.map { method -> String in
            switch method {
            case .trustedDevice: "Trusted device"
            case .sms: "Text message"
            case .voice: "Voice call"
            case .pushedCode: "Verification code"
            }
        }.sorted()
        return labels.joined(separator: ", ")
    }

    private func drainPolicyTitle(_ policy: DrainPolicy) -> String {
        switch policy {
        case .waitForSafeBoundary: "Wait for a safe boundary"
        case .cancelQueuedWork: "Cancel queued work"
        case .requireExplicitReplan: "Require explicit replan"
        }
    }

    private func retentionTitle(_ value: ScopedMaterialRetention) -> String {
        switch value {
        case .retainWithinOwnerScope: "Keep within its owner scope"
        case .remove: "Remove"
        }
    }

    private func failureTitle(_ code: FailureCode) -> String {
        switch code {
        case .invalidInput: "The request could not be validated."
        case .staleGeneration: "Account state changed. Review it and try again."
        case .deadlineExceeded: "The request expired. Start a new attempt."
        case .cancelled: "Request cancelled."
        case .unavailable: "The account service is unavailable."
        case .userRejected: "The request was not approved."
        case .backendFailure, .transportFailure, .persistenceFailure, .integrityFailure,
             .partialEffect, .unknownOutcome, .invariantViolation, .duplicateIdentity, .conflictingIdentity:
            "The account owner could not complete this request."
        }
    }

    private func sessionTitle(_ session: SessionStatus) -> String {
        switch session {
        case .storedUnverified: "Stored session needs verification."
        case .liveAccepted: "The owner accepted the current session."
        case .expired: "The session expired."
        case .invalidated: "The session is invalidated."
        case .locked: "The session is locked."
        }
    }

}

private extension View {
    func eraseToAnyView() -> AnyView { AnyView(self) }
}

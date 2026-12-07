import Foundation
import ByStoreDomain

private enum ConfigurationEditorFailure {
    static func make(
        _ code: FailureCode,
        scope: SettingScope,
        context: FrozenContext?,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .configuration,
                code: code,
                phase: phase,
                retry: certainty == .unknown || certainty == .partial ? .afterReconciliation : .newAttempt,
                effectCertainty: certainty,
                recoveryAction: certainty == .unknown || certainty == .partial ? .reconcileEffect : .repairConfiguration
            ),
            operationID: context?.operationID,
            scope: scope.identity
        )
    }

    static func invalid(scope: SettingScope, context: FrozenContext?) -> Failure {
        make(.invalidInput, scope: scope, context: context)
    }

    static func stale(scope: SettingScope, context: FrozenContext?) -> Failure {
        make(.staleGeneration, scope: scope, context: context)
    }

    static func cancelled(scope: SettingScope, context: FrozenContext?) -> Failure {
        make(.cancelled, scope: scope, context: context, certainty: .cancelled)
    }

    static func unauthorized(scope: SettingScope, context: FrozenContext?) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .authorization,
                code: .userRejected,
                phase: .awaitingDecision,
                retry: .userAction,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: context?.operationID,
            scope: scope.identity
        )
    }
}

/// The only configuration editors covered by FEAT-179. This type selects a closed M02 setting
/// surface; it does not provide configuration or operation authority.
public enum ConfigurationEditorKind: String, CaseIterable, Hashable, Sendable {
    case anisette
    case sideSign

    fileprivate var scopeKind: SettingScopeKind {
        switch self {
        case .anisette: .accountProvider
        case .sideSign: .account
        }
    }
}

/// Typed interactive fields. Their raw JSON names and SET identities are fixed by the accepted
/// M04/M03 setting contracts and cannot be supplied by an editor caller.
public enum ConfigurationEditorField: String, CaseIterable, Hashable, Sendable {
    case anisetteClientInfo
    case anisetteUserAgent
    case anisetteCustomDeviceID
    case anisetteCustomLocalUserID
    case anisetteCustomLocale
    case anisetteCustomTimeZone
    case anisetteCustomXcodeVersion
    case anisetteCustomSerialNumber
    case anisetteCustomRoutingInfo

    case sideSignGrandSlamService
    case sideSignGrandSlamHeaderVersion
    case sideSignGrandSlamAuthApp
    case sideSignGrandSlamUserAgent
    case sideSignAppleAuthAppIDKey
    case sideSignAppleAuthUserAgent
    case sideSignDeveloperServicesClientID
    case sideSignDeveloperServicesProtocolVersion
    case sideSignDeveloperServicesServicesProtocolVersion
    case sideSignDeveloperServicesUserAgent
}

/// One staged change from an interactive editor. Passing a collection applies it as one
/// candidate so the session never retains a partial set of fields after a failed preview.
public struct ConfigurationEditorFieldChange: Hashable, Sendable {
    public let field: ConfigurationEditorField
    public let value: String?

    public init(field: ConfigurationEditorField, value: String?) {
        self.field = field
        self.value = value
    }
}

private struct ConfigurationEditorFieldContract: Sendable {
    let field: ConfigurationEditorField
    let settingID: SettingID
    let jsonPath: [String]
}

/// A value-free state snapshot for an editor view model. `candidate` is the shared M02 typed
/// candidate for both presentations; `rawJSONText` is transient text and may be invalid.
public struct ConfigurationEditorSessionState: Sendable,
    CustomStringConvertible,
    CustomDebugStringConvertible
{
    public let editor: ConfigurationEditorKind
    public let viewMode: ConfigurationEditorViewMode
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let candidate: ConfigurationCandidate
    /// Current M02 preview. A caller may obtain the required decision outside this task and pass
    /// the exact authorized plan back to `save(authorizedPlan:)`.
    public let changePlan: ChangePlan
    public let rawJSONText: String?
    public let proposedSnapshotID: ConfigSnapshotID?
    public let savedSnapshotID: ConfigSnapshotID?
    public let applyStatus: ConfigurationPlanApplyStatus?
    public let requiresReconciliation: Bool
    public let isClosed: Bool

    fileprivate init(
        editor: ConfigurationEditorKind,
        viewMode: ConfigurationEditorViewMode,
        scope: SettingScope,
        baseSnapshotID: ConfigSnapshotID,
        candidate: ConfigurationCandidate,
        changePlan: ChangePlan,
        rawJSONText: String?,
        proposedSnapshotID: ConfigSnapshotID?,
        savedSnapshotID: ConfigSnapshotID?,
        applyStatus: ConfigurationPlanApplyStatus?,
        requiresReconciliation: Bool,
        isClosed: Bool
    ) {
        self.editor = editor
        self.viewMode = viewMode
        self.scope = scope
        self.baseSnapshotID = baseSnapshotID
        self.candidate = candidate
        self.changePlan = changePlan
        self.rawJSONText = rawJSONText
        self.proposedSnapshotID = proposedSnapshotID
        self.savedSnapshotID = savedSnapshotID
        self.applyStatus = applyStatus
        self.requiresReconciliation = requiresReconciliation
        self.isClosed = isClosed
    }

    public var description: String { "ConfigurationEditorSessionState(<redacted>)" }
    public var debugDescription: String { description }
}

/// Session-local workflow for the M04 Anisette and M03 SideSign configuration editors.
///
/// A session is opened only through the M02 ConfigurationService read boundary. Every edit,
/// raw decode, import preparation and reset is previewed through that service. Save uses its
/// existing `apply` path, which persists by CAS and then reports owner activation separately.
/// No raw JSON, scope, revision or generation supplied by an import can replace the frozen
/// session context. The actor owns no durable state.
public actor ConfigurationEditorSession {
    /// Enough for ten accepted 4 KiB strings represented with JSON escaping, keys and nesting.
    /// The decoded setting values still pass the narrower descriptor bounds.
    public static let maximumRawJSONBytes = 262_144
    private static let maximumJSONDepth = 8
    private static let maximumJSONMembers = 32

    public let editor: ConfigurationEditorKind
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID

    private let configuration: ConfigurationService
    private let context: FrozenContext
    private let fields: [ConfigurationEditorFieldContract]
    private let descriptorsByID: [SettingID: SettingDescriptor]

    private var anisetteSessionSettings: AnisetteEditorSessionSettings?
    private var sideSignSessionSettings: SideSignEditorSessionSettings?
    private var candidate: ConfigurationCandidate
    private var changePlan: ChangePlan
    private var rawJSONText: String?
    /// Binds programmatically rendered text to the exact candidate it presents. This preserves
    /// action intent (notably `.reset`) without adding reset markers to the editor JSON format.
    private var generatedRawJSONText: String?
    private var generatedRawJSONCandidate: ConfigurationCandidate?
    private var isBusy = false
    private var isClosed = false
    private var savedSnapshotID: ConfigSnapshotID?
    private var applyStatus: ConfigurationPlanApplyStatus?
    private var requiresReconciliation = false

    private init(
        editor: ConfigurationEditorKind,
        configuration: ConfigurationService,
        scope: SettingScope,
        context: FrozenContext,
        snapshot: ConfigSnapshot,
        fields: [ConfigurationEditorFieldContract],
        descriptors: [SettingDescriptor],
        candidate: ConfigurationCandidate,
        changePlan: ChangePlan
    ) {
        self.editor = editor
        self.configuration = configuration
        self.scope = scope
        self.context = context
        baseSnapshotID = snapshot.id
        self.fields = fields
        descriptorsByID = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0) })
        self.candidate = candidate
        self.changePlan = changePlan
        switch editor {
        case .anisette:
            anisetteSessionSettings = AnisetteEditorSessionSettings()
        case .sideSign:
            sideSignSessionSettings = SideSignEditorSessionSettings()
        }
    }

    /// Opens against the authorized M02 reader. `ConfigurationService.snapshot` delegates to
    /// the repository's complete-schema validation boundary; a caller-created snapshot is never
    /// accepted as an initializer argument.
    public static func open(
        editor: ConfigurationEditorKind,
        configuration: ConfigurationService,
        scope: SettingScope,
        context: FrozenContext
    ) async throws -> ConfigurationEditorSession {
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        guard scope.kind == editor.scopeKind,
              context.scope == scope.identity else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }

        let fields = try fieldContracts(for: editor)
        let descriptors = try expectedDescriptors(
            for: editor,
            fields: fields,
            scope: scope,
            context: context
        )
        let snapshot: ConfigSnapshot
        do {
            snapshot = try await configuration.snapshot(scope)
        } catch is CancellationError {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        guard snapshot.scope == scope,
              snapshot.schemaVersion == SettingSchema.v1Version,
              snapshot.id.scope == scope.identity,
              snapshot.revision == context.configurationRevision else {
            throw ConfigurationEditorFailure.stale(scope: scope, context: context)
        }

        let descriptorsByID = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0) })
        var entries: [SettingCandidateEntry] = []
        entries.reserveCapacity(fields.count)
        for field in fields {
            let action: SettingCandidateAction
            if let setting = snapshot.setting(field.settingID) {
                guard let descriptor = descriptorsByID[field.settingID],
                      setting.identity.scope == scope,
                      setting.businessOwner == descriptor.businessOwner,
                      setting.value.kind == .string,
                      descriptor.accepts(
                        setting.identity,
                        action: .set(setting.value)
                      ) == nil else {
                    throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                }
                action = .set(try SettingCandidateValue(settingValue: setting.value))
            } else {
                action = .reset
            }
            entries.append(try SettingCandidateEntry(identifier: field.settingID.rawValue, action: action))
        }

        let candidate = try ConfigurationCandidate(
            schemaVersion: snapshot.schemaVersion,
            scope: scope,
            baseSnapshotID: snapshot.id,
            context: context,
            entries: entries
        )
        let draft = try makeDraft(candidate: candidate)
        let plan = try await configuration.preview(draft, expectedRevision: snapshot.revision.rawValue)
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        guard plan.scope == scope,
              plan.baseSnapshotID == snapshot.id,
              plan.validation.context == context else {
            throw ConfigurationEditorFailure.stale(scope: scope, context: context)
        }

        return ConfigurationEditorSession(
            editor: editor,
            configuration: configuration,
            scope: scope,
            context: context,
            snapshot: snapshot,
            fields: fields,
            descriptors: descriptors,
            candidate: candidate,
            changePlan: plan
        )
    }

    public func state() -> ConfigurationEditorSessionState {
        ConfigurationEditorSessionState(
            editor: editor,
            viewMode: currentViewMode,
            scope: scope,
            baseSnapshotID: baseSnapshotID,
            candidate: candidate,
            changePlan: changePlan,
            rawJSONText: rawJSONText,
            proposedSnapshotID: changePlan.proposedSnapshotID,
            savedSnapshotID: savedSnapshotID,
            applyStatus: applyStatus,
            requiresReconciliation: requiresReconciliation,
            isClosed: isClosed
        )
    }

    /// Selects one of the approved session-only SET-186/SET-187 raw identities. Leaving Raw JSON
    /// validates pending text before changing mode; an invalid buffer remains available in Raw JSON.
    public func selectViewMode(rawValue: Int) async throws -> ConfigurationEditorSessionState {
        try ensureEditable()
        let selected = try ConfigurationEditorViewMode(validatingRawValue: rawValue)
        guard selected != currentViewMode else { return state() }

        var nextCandidate = candidate
        var nextPlan = changePlan
        if currentViewMode == .rawJSON,
           let pendingText = rawJSONText,
           !isGeneratedRawPresentation(pendingText, for: candidate) {
            // Leaving Raw JSON is an explicit presentation transition, not permission to discard
            // edits. Accept valid pending text through the same parser and M02 preview; invalid
            // text leaves the raw mode, buffer and last accepted candidate untouched.
            let decoded = try candidate(fromRawJSON: Data(pendingText.utf8))
            if decoded != candidate {
                nextPlan = try await preview(decoded)
                nextCandidate = decoded
            }
        }

        let nextRawText = selected == .rawJSON ? try renderRawJSON(for: nextCandidate) : nil
        switch editor {
        case .anisette:
            anisetteSessionSettings = try (anisetteSessionSettings ?? AnisetteEditorSessionSettings())
                .selecting(rawValue: selected.rawValue)
        case .sideSign:
            sideSignSessionSettings = try (sideSignSessionSettings ?? SideSignEditorSessionSettings())
                .selecting(rawValue: selected.rawValue)
        }

        // The raw buffer remains transient session data. It is not an alternate candidate.
        candidate = nextCandidate
        changePlan = nextPlan
        rawJSONText = nextRawText
        rememberGeneratedRawPresentation(nextRawText, for: nextCandidate)
        return state()
    }

    /// Changes one interactive string field, then asks M02 to validate the entire candidate.
    /// `nil` means reset to the accepted M02 default/absence for that exact setting.
    public func updateInteractive(
        field: ConfigurationEditorField,
        value: String?
    ) async throws -> ConfigurationEditorSessionState {
        try await updateInteractive([ConfigurationEditorFieldChange(field: field, value: value)])
    }

    /// Validates and previews a complete group of interactive edits atomically. No field is
    /// installed in the session candidate until the one resulting M02 preview succeeds.
    public func updateInteractive(
        _ changes: [ConfigurationEditorFieldChange]
    ) async throws -> ConfigurationEditorSessionState {
        try ensureEditable()
        guard currentViewMode == .interactive,
              !changes.isEmpty,
              Set(changes.map(\.field)).count == changes.count else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }

        var actions = try actionsByID(candidate)
        for change in changes {
            let contract = try fieldContract(change.field)
            if let value = change.value {
                let settingValue = try SettingValue(string: value)
                actions[contract.settingID] = .set(try SettingCandidateValue(settingValue: settingValue))
            } else {
                actions[contract.settingID] = .reset
            }
        }
        let replacement = try makeCandidate(actions: actions)
        let plan = try await preview(replacement)
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        candidate = replacement
        changePlan = plan
        rawJSONText = nil
        rememberGeneratedRawPresentation(nil, for: replacement)
        return state()
    }

    /// A raw text edit is only a transient buffer. It does not replace the last valid typed
    /// candidate or invoke the M02 writer.
    public func editRawJSON(_ text: String) throws -> ConfigurationEditorSessionState {
        try ensureEditable()
        guard currentViewMode == .rawJSON,
              text.utf8.count <= Self.maximumRawJSONBytes else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        rawJSONText = text
        // Even an edit that happens to reproduce the same bytes is an explicit raw edit. It
        // must pass the normal decoder before it can replace or save the typed candidate.
        rememberGeneratedRawPresentation(nil, for: candidate)
        return state()
    }

    /// Decodes the current raw buffer and validates the resulting typed candidate through M02.
    /// A failure preserves both the previous candidate and the unvalidated text for correction.
    public func decodeRawJSON() async throws -> ConfigurationEditorSessionState {
        try ensureEditable()
        guard currentViewMode == .rawJSON, let rawJSONText else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        if isGeneratedRawPresentation(rawJSONText, for: candidate) {
            return state()
        }
        let replacement = try candidate(fromRawJSON: Data(rawJSONText.utf8))
        let plan = try await preview(replacement)
        candidate = replacement
        changePlan = plan
        rememberGeneratedRawPresentation(nil, for: replacement)
        return state()
    }

    /// Imports in-memory JSON as a candidate only. It never commits, chooses a scope/revision,
    /// or creates a file-access capability.
    public func importRawJSON(_ data: Data) async throws -> ConfigurationEditorSessionState {
        try ensureEditable()
        let replacement = try candidate(fromRawJSON: data)
        let plan = try await preview(replacement)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        candidate = replacement
        changePlan = plan
        rawJSONText = text
        rememberGeneratedRawPresentation(nil, for: replacement)
        return state()
    }

    /// Resets only this editor's allowlisted typed settings. This explicit action replaces any
    /// pending raw text and remains a preview until `save()` crosses the common M02 commit boundary.
    public func resetCandidate() async throws -> ConfigurationEditorSessionState {
        try ensureEditable()
        var actions: [SettingID: SettingCandidateAction] = [:]
        for field in fields { actions[field.settingID] = .reset }
        let replacement = try makeCandidate(actions: actions)
        let plan = try await preview(replacement)
        candidate = replacement
        changePlan = plan
        if currentViewMode == .rawJSON {
            rawJSONText = try renderRawJSON(for: replacement)
            rememberGeneratedRawPresentation(rawJSONText, for: replacement)
        } else {
            rawJSONText = nil
            rememberGeneratedRawPresentation(nil, for: replacement)
        }
        return state()
    }

    /// Returns the accepted typed candidate as a deterministic JSON string for the raw editor
    /// view. The string may contain sensitive values and is for in-memory presentation only: it
    /// does not write or publish a file and is not an authorized portable/protected export.
    public func rawJSONForPresentation() throws -> String {
        try ensureEditable()
        return try renderRawJSON(for: candidate)
    }

    /// Commits through ConfigurationService.apply so M02 owns CAS persistence and the existing
    /// owner transition sequence. The returned result distinguishes saved state from activation.
    /// After any returned result this session is closed; unknown/partial outcomes require the
    /// existing M02 reconciliation boundary and are never replayed here.
    public func save(authorizedPlan: ChangePlan? = nil) async throws -> ConfigurationPlanApplyResult {
        try ensureEditable()
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        if currentViewMode == .rawJSON {
            guard let rawJSONText else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            if !isGeneratedRawPresentation(rawJSONText, for: candidate) {
                let decoded = try candidate(fromRawJSON: Data(rawJSONText.utf8))
                guard decoded == candidate else {
                    throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                }
            }
        }
        let planToApply = try authorizedPlanForSave(authorizedPlan)
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }

        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await configuration.apply(planToApply)
            isClosed = true
            savedSnapshotID = result.savedSnapshot.id
            applyStatus = result.status
            requiresReconciliation = result.status == .unknown || result.status == .partiallyApplied
            return result
        } catch let failure as Failure {
            if failure.code == .unknownOutcome
                || failure.code == .partialEffect
                || failure.effectCertainty == .unknown
                || failure.effectCertainty == .partial
                || failure.recoveryAction == .reconcileEffect
                || failure.code == .staleGeneration {
                isClosed = true
                requiresReconciliation = failure.recoveryAction == .reconcileEffect
                    || failure.code == .unknownOutcome
                    || failure.code == .partialEffect
            }
            throw failure
        } catch is CancellationError {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        } catch {
            throw ConfigurationEditorFailure.make(
                .backendFailure,
                scope: scope,
                context: context,
                phase: .committing
            )
        }
    }

    private func authorizedPlanForSave(_ supplied: ChangePlan?) throws -> ChangePlan {
        guard let supplied else {
            guard !changePlan.requiresExplicitAuthorization else {
                throw ConfigurationEditorFailure.unauthorized(scope: scope, context: context)
            }
            return changePlan
        }
        guard supplied.id == changePlan.id,
              supplied.scope == changePlan.scope,
              supplied.baseSnapshotID == changePlan.baseSnapshotID,
              supplied.proposedSnapshotID == changePlan.proposedSnapshotID,
              supplied.validation == changePlan.validation,
              supplied.importCandidate == changePlan.importCandidate else {
            throw ConfigurationEditorFailure.stale(scope: scope, context: context)
        }
        guard !changePlan.requiresExplicitAuthorization || supplied.isAuthorized else {
            throw ConfigurationEditorFailure.unauthorized(scope: scope, context: context)
        }
        return supplied
    }

    private var currentViewMode: ConfigurationEditorViewMode {
        switch editor {
        case .anisette: anisetteSessionSettings?.viewMode ?? .interactive
        case .sideSign: sideSignSessionSettings?.viewMode ?? .interactive
        }
    }

    private func isGeneratedRawPresentation(
        _ text: String,
        for candidate: ConfigurationCandidate
    ) -> Bool {
        generatedRawJSONText == text && generatedRawJSONCandidate == candidate
    }

    private func rememberGeneratedRawPresentation(
        _ text: String?,
        for candidate: ConfigurationCandidate
    ) {
        generatedRawJSONText = text
        generatedRawJSONCandidate = text == nil ? nil : candidate
    }

    private func ensureEditable() throws {
        guard !isBusy, !isClosed else {
            throw ConfigurationEditorFailure.stale(scope: scope, context: context)
        }
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
    }

    private func fieldContract(_ field: ConfigurationEditorField) throws -> ConfigurationEditorFieldContract {
        guard let contract = fields.first(where: { $0.field == field }) else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        return contract
    }

    private func actionsByID(_ candidate: ConfigurationCandidate) throws -> [SettingID: SettingCandidateAction] {
        guard candidate.scope == scope,
              candidate.baseSnapshotID == baseSnapshotID,
              candidate.context == context,
              candidate.entries.count == fields.count else {
            throw ConfigurationEditorFailure.stale(scope: scope, context: context)
        }
        var actions: [SettingID: SettingCandidateAction] = [:]
        for entry in candidate.entries {
            guard let field = fields.first(where: { $0.settingID.rawValue == entry.identifier }),
                  actions[field.settingID] == nil else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            actions[field.settingID] = entry.action
        }
        guard actions.count == fields.count else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        return actions
    }

    private func makeCandidate(actions: [SettingID: SettingCandidateAction]) throws -> ConfigurationCandidate {
        guard actions.count == fields.count,
              fields.allSatisfy({ actions[$0.settingID] != nil }) else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        let entries = try fields.sorted { $0.settingID.rawValue < $1.settingID.rawValue }.map { field in
            guard let action = actions[field.settingID] else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            return try SettingCandidateEntry(identifier: field.settingID.rawValue, action: action)
        }
        return try ConfigurationCandidate(
            schemaVersion: baseSnapshotID.schemaVersion,
            scope: scope,
            baseSnapshotID: baseSnapshotID,
            context: context,
            entries: entries
        )
    }

    private func preview(_ candidate: ConfigurationCandidate) async throws -> ChangePlan {
        isBusy = true
        defer { isBusy = false }
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        let draft = try Self.makeDraft(candidate: candidate)
        let plan: ChangePlan
        do {
            plan = try await configuration.preview(draft, expectedRevision: baseSnapshotID.revision.rawValue)
        } catch is CancellationError {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        guard !Task.isCancelled else {
            throw ConfigurationEditorFailure.cancelled(scope: scope, context: context)
        }
        guard plan.scope == scope,
              plan.baseSnapshotID == baseSnapshotID,
              plan.validation.context == context else {
            throw ConfigurationEditorFailure.stale(scope: scope, context: context)
        }
        return plan
    }

    private static func makeDraft(candidate: ConfigurationCandidate) throws -> ConfigDraft {
        guard let context = candidate.context else {
            throw ConfigurationEditorFailure.invalid(scope: candidate.scope, context: nil)
        }
        let changes = try candidate.entries.map { entry -> SettingChange in
            let id = try SettingID(entry.identifier)
            let identity = SettingIdentity(id: id, scope: candidate.scope)
            switch entry.action {
            case .set(let value):
                return .set(try value.settingValue(), for: identity)
            case .reset:
                return .reset(identity)
            }
        }
        return try ConfigDraft(
            scope: candidate.scope,
            baseSnapshotID: candidate.baseSnapshotID,
            context: context,
            changes: changes
        )
    }

    private func candidate(fromRawJSON data: Data) throws -> ConfigurationCandidate {
        guard data.count <= Self.maximumRawJSONBytes,
              String(data: data, encoding: .utf8) != nil else {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        do {
            var scanner = DuplicateMemberJSONScanner(
                data: data,
                maximumDepth: Self.maximumJSONDepth,
                maximumMembers: Self.maximumJSONMembers
            )
            try scanner.validate()
        } catch {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }

        var actions: [SettingID: SettingCandidateAction] = [:]
        switch editor {
        case .anisette:
            guard let root = object as? [String: Any] else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            let acceptedNames = Set(fields.map { $0.jsonPath[0] })
            guard Set(root.keys).isSubset(of: acceptedNames) else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            for field in fields {
                if let rawValue = root[field.jsonPath[0]] {
                    guard let value = rawValue as? String else {
                        throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                    }
                    actions[field.settingID] = .set(.string(value))
                } else {
                    // M04 models these nine leaves as optional overrides. Omission requests the
                    // descriptor's accepted default/absence; it never materializes a guessed value.
                    actions[field.settingID] = .reset
                }
            }
        case .sideSign:
            guard let root = object as? [String: Any],
                  Set(root.keys) == Set(["grandSlam", "appleAuth", "developerServices"]) else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            for groupName in ["grandSlam", "appleAuth", "developerServices"] {
                guard let group = root[groupName] as? [String: Any] else {
                    throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                }
                let expectedKeys = Set(fields.compactMap { $0.jsonPath.first == groupName ? $0.jsonPath.last : nil })
                guard Set(group.keys) == expectedKeys else {
                    throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                }
                for field in fields where field.jsonPath.first == groupName {
                    guard let key = field.jsonPath.last,
                          let rawValue = group[key] as? String else {
                        throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                    }
                    actions[field.settingID] = .set(.string(rawValue))
                }
            }
        }
        return try makeCandidate(actions: actions)
    }

    private func renderRawJSON(for candidate: ConfigurationCandidate) throws -> String {
        let actions = try actionsByID(candidate)
        var values: [SettingID: String] = [:]
        for field in fields {
            guard let action = actions[field.settingID] else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            switch action {
            case .set(let candidateValue):
                guard case .string(let value) = candidateValue else {
                    throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                }
                values[field.settingID] = value
            case .reset:
                guard let descriptor = descriptorsByID[field.settingID] else {
                    throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                }
                if case .value(let value) = descriptor.effectiveDefault {
                    guard let stringValue = value.stringValue else {
                        throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
                    }
                    values[field.settingID] = stringValue
                }
            }
        }

        var root: [String: Any] = [:]
        for field in fields {
            guard let value = values[field.settingID] else { continue }
            if field.jsonPath.count == 1 {
                root[field.jsonPath[0]] = value
            } else if field.jsonPath.count == 2 {
                var group = root[field.jsonPath[0]] as? [String: Any] ?? [:]
                group[field.jsonPath[1]] = value
                root[field.jsonPath[0]] = group
            } else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
        }
        do {
            let data = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            guard data.count <= Self.maximumRawJSONBytes,
                  let text = String(data: data, encoding: .utf8) else {
                throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
            }
            return text
        } catch let failure as Failure {
            throw failure
        } catch {
            throw ConfigurationEditorFailure.invalid(scope: scope, context: context)
        }
    }

    private static func fieldContracts(for editor: ConfigurationEditorKind) throws -> [ConfigurationEditorFieldContract] {
        let entries: [(ConfigurationEditorField, String, [String])]
        switch editor {
        case .anisette:
            entries = [
                (.anisetteClientInfo, "SET-012", ["clientInfo"]),
                (.anisetteUserAgent, "SET-013", ["userAgent"]),
                (.anisetteCustomDeviceID, "SET-014", ["customDeviceID"]),
                (.anisetteCustomLocalUserID, "SET-015", ["customLocalUserID"]),
                (.anisetteCustomLocale, "SET-016", ["customLocale"]),
                (.anisetteCustomTimeZone, "SET-017", ["customTimeZone"]),
                (.anisetteCustomXcodeVersion, "SET-018", ["customXcodeVersion"]),
                (.anisetteCustomSerialNumber, "SET-019", ["customSerialNumber"]),
                (.anisetteCustomRoutingInfo, "SET-020", ["customRoutingInfo"])
            ]
        case .sideSign:
            entries = [
                (.sideSignGrandSlamService, "SET-115", ["grandSlam", "service"]),
                (.sideSignGrandSlamHeaderVersion, "SET-116", ["grandSlam", "headerVersion"]),
                (.sideSignGrandSlamAuthApp, "SET-117", ["grandSlam", "authApp"]),
                (.sideSignGrandSlamUserAgent, "SET-118", ["grandSlam", "userAgent"]),
                (.sideSignAppleAuthAppIDKey, "SET-119", ["appleAuth", "appIDKey"]),
                (.sideSignAppleAuthUserAgent, "SET-120", ["appleAuth", "userAgent"]),
                (.sideSignDeveloperServicesClientID, "SET-121", ["developerServices", "clientID"]),
                (.sideSignDeveloperServicesProtocolVersion, "SET-122", ["developerServices", "protocolVersion"]),
                (.sideSignDeveloperServicesServicesProtocolVersion, "SET-123", ["developerServices", "servicesProtocolVersion"]),
                (.sideSignDeveloperServicesUserAgent, "SET-124", ["developerServices", "userAgent"])
            ]
        }
        return try entries.map { field, identifier, path in
            ConfigurationEditorFieldContract(field: field, settingID: try SettingID(identifier), jsonPath: path)
        }
    }

    private static func expectedDescriptors(
        for editor: ConfigurationEditorKind,
        fields: [ConfigurationEditorFieldContract],
        scope: SettingScope,
        context: FrozenContext
    ) throws -> [SettingDescriptor] {
        let all: [SettingDescriptor]
        switch editor {
        case .anisette:
            all = try ProviderSettings.configurationDescriptors()
        case .sideSign:
            all = try AppleheadersSettings.configurationDescriptors()
        }
        let expectedOwner: ConfigurationModule = editor == .anisette ? .anisette : .accounts
        let expectedScope: SettingScopeKind = editor.scopeKind
        let selected = try fields.map { field -> SettingDescriptor in
            guard let descriptor = all.first(where: { $0.id == field.settingID }),
                  descriptor.businessOwner == expectedOwner,
                  descriptor.writer == .configuration,
                  descriptor.scopes == [expectedScope],
                  descriptor.valueKind == .string,
                  descriptor.isSensitive else {
                throw ConfigurationEditorFailure.invalid(
                    scope: scope,
                    context: context
                )
            }
            return descriptor
        }
        return selected
    }

}

/// Bounded duplicate-key scanner used before Foundation materializes the JSON object. Foundation
/// dictionary decoding is last-key-wins for duplicate members, so it cannot be the first authority
/// boundary for untrusted editor input.
private struct DuplicateMemberJSONScanner {
    private let bytes: [UInt8]
    private let maximumDepth: Int
    private let maximumMembers: Int
    private var index = 0
    private var memberCount = 0

    init(data: Data, maximumDepth: Int, maximumMembers: Int) {
        bytes = Array(data)
        self.maximumDepth = maximumDepth
        self.maximumMembers = maximumMembers
    }

    mutating func validate() throws {
        try skipWhitespace()
        try scanValue(depth: 0)
        try skipWhitespace()
        guard index == bytes.count else { throw JSONScanFailure.invalid }
    }

    private mutating func scanValue(depth: Int) throws {
        guard depth <= maximumDepth, index < bytes.count else { throw JSONScanFailure.invalid }
        switch bytes[index] {
        case 0x22:
            _ = try scanString()
        case 0x7B:
            try scanObject(depth: depth + 1)
        case 0x5B:
            try scanArray(depth: depth + 1)
        case 0x74:
            try scanLiteral(Array("true".utf8))
        case 0x66:
            try scanLiteral(Array("false".utf8))
        case 0x6E:
            try scanLiteral(Array("null".utf8))
        case 0x2D, 0x30...0x39:
            try scanNumber()
        default:
            throw JSONScanFailure.invalid
        }
    }

    private mutating func scanObject(depth: Int) throws {
        try consume(0x7B)
        try skipWhitespace()
        if consumeIfPresent(0x7D) { return }
        var keys = Set<String>()
        while true {
            guard memberCount < maximumMembers else { throw JSONScanFailure.invalid }
            let key = try scanString()
            guard keys.insert(key.lowercased()).inserted else { throw JSONScanFailure.invalid }
            memberCount += 1
            try skipWhitespace()
            try consume(0x3A)
            try skipWhitespace()
            try scanValue(depth: depth)
            try skipWhitespace()
            if consumeIfPresent(0x7D) { return }
            try consume(0x2C)
            try skipWhitespace()
        }
    }

    private mutating func scanArray(depth: Int) throws {
        try consume(0x5B)
        try skipWhitespace()
        if consumeIfPresent(0x5D) { return }
        var count = 0
        while true {
            guard count < maximumMembers else { throw JSONScanFailure.invalid }
            try scanValue(depth: depth)
            count += 1
            try skipWhitespace()
            if consumeIfPresent(0x5D) { return }
            try consume(0x2C)
            try skipWhitespace()
        }
    }

    private mutating func scanString() throws -> String {
        let start = index
        try consume(0x22)
        var terminated = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 0x22 {
                terminated = true
                break
            }
            if byte < 0x20 { throw JSONScanFailure.invalid }
            if byte == 0x5C {
                guard index < bytes.count else { throw JSONScanFailure.invalid }
                let escaped = bytes[index]
                index += 1
                if escaped == 0x75 {
                    guard index + 4 <= bytes.count else { throw JSONScanFailure.invalid }
                    for digit in bytes[index..<(index + 4)] where !isHex(digit) {
                        throw JSONScanFailure.invalid
                    }
                    index += 4
                } else if ![0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74].contains(escaped) {
                    throw JSONScanFailure.invalid
                }
            }
        }
        guard terminated else { throw JSONScanFailure.invalid }
        let token = Data(bytes[start..<index])
        do {
            return try JSONDecoder().decode(String.self, from: token)
        } catch {
            throw JSONScanFailure.invalid
        }
    }

    private mutating func scanNumber() throws {
        if consumeIfPresent(0x2D) {}
        guard index < bytes.count else { throw JSONScanFailure.invalid }
        if consumeIfPresent(0x30) {
            if index < bytes.count, isDigit(bytes[index]) { throw JSONScanFailure.invalid }
        } else {
            guard index < bytes.count, (0x31...0x39).contains(bytes[index]) else { throw JSONScanFailure.invalid }
            while index < bytes.count, isDigit(bytes[index]) { index += 1 }
        }
        if consumeIfPresent(0x2E) {
            guard index < bytes.count, isDigit(bytes[index]) else { throw JSONScanFailure.invalid }
            while index < bytes.count, isDigit(bytes[index]) { index += 1 }
        }
        if index < bytes.count, (bytes[index] == 0x65 || bytes[index] == 0x45) {
            index += 1
            if index < bytes.count, (bytes[index] == 0x2B || bytes[index] == 0x2D) { index += 1 }
            guard index < bytes.count, isDigit(bytes[index]) else { throw JSONScanFailure.invalid }
            while index < bytes.count, isDigit(bytes[index]) { index += 1 }
        }
    }

    private mutating func scanLiteral(_ literal: [UInt8]) throws {
        guard index + literal.count <= bytes.count,
              Array(bytes[index..<(index + literal.count)]) == literal else {
            throw JSONScanFailure.invalid
        }
        index += literal.count
    }

    private mutating func skipWhitespace() throws {
        while index < bytes.count,
              [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
            index += 1
        }
    }

    private mutating func consume(_ expected: UInt8) throws {
        guard consumeIfPresent(expected) else { throw JSONScanFailure.invalid }
    }

    private mutating func consumeIfPresent(_ expected: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == expected else { return false }
        index += 1
        return true
    }

    private func isDigit(_ value: UInt8) -> Bool { (0x30...0x39).contains(value) }
    private func isHex(_ value: UInt8) -> Bool {
        isDigit(value) || (0x41...0x46).contains(value) || (0x61...0x66).contains(value)
    }
}

private enum JSONScanFailure: Error {
    case invalid
}

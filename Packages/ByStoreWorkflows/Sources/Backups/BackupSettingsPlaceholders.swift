import ByStoreDomain

/// The inherited source buttons have no M12 operation or storage authority.
/// The settings presenter may display either entry as unavailable.
public enum BackupSettingsPlaceholders {
    public enum SourceAction: String, CaseIterable, Sendable {
        case importSources
        case exportSources

        public var isAvailable: Bool { false }

        /// A tap has no successful outcome. The context supplies private
        /// correlation for the existing redacted failure representation.
        public func request(in context: FrozenContext) throws -> Never {
            let cancelled = Task.isCancelled
            throw Failure(classification: .init(domain: cancelled ? .cancellation : .application,
                code: cancelled ? .cancelled : .unavailable, phase: .validating, retry: .never,
                effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
                operationID: context.operationID, scope: context.scope)
        }
    }
}

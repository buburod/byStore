import ByStoreDomain

public extension LoggingAndRotation.Source {
    /// Both preflight paths use the single M02 preference SET-151 (Step_preflightChecks).
    static var pipelinePreflight: Self { .operation(.preflightChecks) }
    static var standalonePreflight: Self { .operation(.preflightChecks) }

    /// Chooses diagnostic detail from the frozen M18 projection without changing redaction.
    func allowsVerboseLogging(using configuration: M18GlobalConfiguration) -> Bool {
        switch self {
        case .application: configuration.isSideStoreVerboseLoggingEnabled
        case .operation(let step): configuration.operationLogging.isOperationLoggingEnabled(for: step)
        case .sideSign: configuration.isAltSignVerboseLoggingEnabled
        case .minimuxer: configuration.isMinimuxerVerboseLoggingEnabled
        case .widget: configuration.isAltWidgetVerboseLoggingEnabled
        }
    }
}

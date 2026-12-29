import ByStoreDomain
import Foundation

/// M09 checks source flavor before admission or a refresh merge. The pinned marketplace flavor
/// is available for compatibility inspection only; the byStore owner admits the ordinary flavor.
public enum ConditionalSourceFlavorValidation {
    public enum Flavor: Sendable { case ordinary, marketplaceReference }

    public static func report(_ feed: DecodedCatalogSource, flavor: Flavor,
                              clock: any MonotonicClock) throws -> SourceValidationReport {
        try check(feed.context, clock)
        var issues = feed.validation.issues
        func add(_ code: SourceValidationCode) {
            let item = SourceValidationIssue(code: code, severity: .blocking)
            if !issues.contains(item) { issues.append(item) }
        }

        for app in feed.apps {
            try check(feed.context, clock)
            if app.privacy.contains(where: { $0.explanation == nil }) { add(.missingRequiredField) }
            if app.screenshots.contains(where: { $0.device == .ipad && ($0.width == nil || $0.height == nil) }) {
                add(.invalidSize)
            }
            switch flavor {
            case .ordinary:
                if app.marketplaceID != nil { add(.unsupportedPlatform) }
            case .marketplaceReference:
                if app.marketplaceID == nil { add(.missingRequiredField) }
            }
        }
        try check(feed.context, clock)
        return try SourceValidationReport(issues: issues)
    }

    static func decodeForAdmission(_ data: Data, input: SourceInput, policy: FetchPolicy,
                                   clock: any MonotonicClock) throws -> DecodedCatalogSource {
        let feed = try LegacyAndModernSourceFormats.decode(data, input: input, policy: policy, clock: clock)
        let validation = try report(feed, flavor: .ordinary, clock: clock)
        guard validation.isAdmissible else { throw failure(.invalidInput, feed.context) }
        return feed
    }

    private static func check(_ context: CatalogRequestContext, _ clock: any MonotonicClock) throws {
        if Task.isCancelled { throw failure(.cancelled, context) }
        if context.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, context) }
    }

    private static func failure(_ code: FailureCode, _ context: CatalogRequestContext) -> Failure {
        let interrupted = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: interrupted ? .cancellation : .application, code: code, phase: .validating,
            retry: interrupted ? .newAttempt : .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: interrupted ? .startNewAttempt : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}

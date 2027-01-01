import Foundation

private enum CatalogContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        context: CatalogRequestContext? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: context?.operation.operationID,
            attemptID: context?.operation.attemptID,
            scope: context?.scope
        )
    }

    static func invalid(_ context: CatalogRequestContext? = nil) -> Failure {
        make(.invalidInput, context: context)
    }

    static func stale(_ context: CatalogRequestContext? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func expired(_ context: CatalogRequestContext? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func cancelled(_ context: CatalogRequestContext? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func rejected(_ context: CatalogRequestContext? = nil) -> Failure {
        make(
            .userRejected,
            domain: .authorization,
            context: context
        )
    }
}

private func catalogTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    guard !value.isEmpty,
          value.utf8.count <= maximumUTF8Count,
          !value.unicodeScalars.contains(where: { scalar in
              CharacterSet.controlCharacters.contains(scalar)
                  && scalar != "\n" && scalar != "\r" && scalar != "\t"
          }) else {
        return false
    }
    return true
}

private func catalogIdentifierIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func catalogBundleIdentifierIsValid(_ value: String) -> Bool {
    let components = value.split(separator: ".", omittingEmptySubsequences: false)
    guard catalogTextIsValid(value, maximumUTF8Count: 255), components.count >= 2 else { return false }
    return components.allSatisfy { component in
        !component.isEmpty && component.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95
        }
    }
}

private func catalogLinkIsValid(_ url: URL) -> Bool {
    guard url.absoluteString.utf8.count <= SourceURLIdentity.maximumURLUTF8Count,
          url.baseURL == nil,
          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          url.host != nil,
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          components.user == nil,
          components.password == nil else {
        return false
    }
    if let port = components.port, !(1...65_535).contains(port) { return false }
    return true
}

private func catalogOrigin(_ url: URL) -> String? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let schemeValue = components.scheme?.lowercased(),
          let host = components.host?.lowercased(),
          !host.isEmpty,
          components.user == nil,
          components.password == nil,
          components.fragment == nil else { return nil }
    let defaultPort = (schemeValue == "https" && components.port == 443)
        || (schemeValue == "http" && components.port == 80)
    return "\(schemeValue)://\(host)" + (components.port.map { defaultPort ? "" : ":\($0)" } ?? "")
}

private func catalogNormalizedPercentEscapes(_ component: String) -> String? {
    let bytes = Array(component.utf8)
    var output: [UInt8] = []
    output.reserveCapacity(bytes.count)
    var index = 0

    func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    func isUnreserved(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
            || byte == 45 || byte == 46 || byte == 95 || byte == 126
    }

    let upperHex = Array("0123456789ABCDEF".utf8)
    while index < bytes.count {
        guard bytes[index] == 37 else {
            output.append(bytes[index])
            index += 1
            continue
        }
        guard index + 2 < bytes.count,
              let high = hexValue(bytes[index + 1]),
              let low = hexValue(bytes[index + 2]) else {
            return nil
        }
        let decoded = (high << 4) | low
        if isUnreserved(decoded) {
            output.append(decoded)
        } else {
            output.append(37)
            output.append(upperHex[Int(high)])
            output.append(upperHex[Int(low)])
        }
        index += 3
    }
    return String(bytes: output, encoding: .utf8)
}

/// RFC 3986 section 5.2.4 dot-segment removal, applied after unreserved escapes are decoded.
private func catalogRemovingDotSegments(_ path: String) -> String {
    var input = path
    var output = ""

    func removeLastSegment(from value: inout String) {
        guard let slash = value.lastIndex(of: "/") else {
            value = ""
            return
        }
        value = String(value[..<slash])
    }

    while !input.isEmpty {
        if input.hasPrefix("../") {
            input.removeFirst(3)
        } else if input.hasPrefix("./") {
            input.removeFirst(2)
        } else if input.hasPrefix("/./") {
            input.replaceSubrange(input.startIndex..<input.index(input.startIndex, offsetBy: 3), with: "/")
        } else if input == "/." {
            input = "/"
        } else if input.hasPrefix("/../") {
            input.replaceSubrange(input.startIndex..<input.index(input.startIndex, offsetBy: 4), with: "/")
            removeLastSegment(from: &output)
        } else if input == "/.." {
            input = "/"
            removeLastSegment(from: &output)
        } else if input == "." || input == ".." {
            input = ""
        } else {
            let searchStart = input.hasPrefix("/") ? input.index(after: input.startIndex) : input.startIndex
            if let slash = input[searchStart...].firstIndex(of: "/") {
                output.append(contentsOf: input[..<slash])
                input = String(input[slash...])
            } else {
                output.append(contentsOf: input)
                input = ""
            }
        }
    }
    return output
}

private func catalogASCIIHostIsValid(_ host: String) -> Bool {
    guard !host.isEmpty, host.utf8.count <= 253, host.utf8.allSatisfy({ $0 < 128 }) else { return false }
    let lower = host.lowercased()
    if lower.contains(":") {
        let address = lower.hasPrefix("[") && lower.hasSuffix("]")
            ? lower.dropFirst().dropLast()[...]
            : lower[...]
        return !address.isEmpty && !address.contains("%")
            && address.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }

    let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
    let validatedLabels = labels.last == "" ? labels.dropLast() : labels[...]
    guard !validatedLabels.isEmpty else { return false }
    return validatedLabels.allSatisfy { label in
        guard !label.isEmpty, label.utf8.count <= 63,
              let first = label.utf8.first, let last = label.utf8.last,
              first != 45, last != 45 else { return false }
        return label.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }
}

/// The deterministic source-fetch identity defined by CON-M09 and ADR-024.
/// `URL.host` supplies Foundation's canonical ASCII host form; the supported OS matrix must
/// continue to qualify the accepted UTS #46 nontransitional / STD3 examples.
public struct SourceURLIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentNormalizerRevision: UInt16 = 1
    public static let idnaProfile = "UTS46-nontransitional-STD3"
    public static let maximumURLUTF8Count = 4_096

    /// This value can contain a secret query. It is intentionally not Codable and is never
    /// included in descriptions or errors.
    public let normalizedURL: NormalizedSourceURL
    public let normalizerRevision: UInt16

    public var requestURL: URL? { URL(string: normalizedURL.rawValue) }
    public var hasQuery: Bool { URLComponents(string: normalizedURL.rawValue)?.percentEncodedQuery != nil }

    public init(normalizing input: URL) throws {
        let raw = input.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: raw) else { throw CatalogContractFailure.invalid() }
        let components = URLComponents(url: parsed, resolvingAgainstBaseURL: false)
        let normalizedQuery: String?
        if let encodedQuery = components?.percentEncodedQuery {
            guard let value = catalogNormalizedPercentEscapes(encodedQuery) else {
                throw CatalogContractFailure.invalid()
            }
            normalizedQuery = value
        } else {
            normalizedQuery = nil
        }
        guard raw.utf8.count <= Self.maximumURLUTF8Count,
              parsed.baseURL == nil,
              let components,
              let schemeValue = components.scheme,
              let hostValue = parsed.host,
              components.user == nil,
              components.password == nil,
              let path = catalogNormalizedPercentEscapes(components.percentEncodedPath) else {
            throw CatalogContractFailure.invalid()
        }

        let scheme = schemeValue.lowercased()
        guard scheme == "http" || scheme == "https" else { throw CatalogContractFailure.invalid() }
        let host = hostValue.lowercased()
        guard catalogASCIIHostIsValid(host) else { throw CatalogContractFailure.invalid() }

        let port = components.port
        if let port, !(1...65_535).contains(port) { throw CatalogContractFailure.invalid() }
        let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
        let authorityHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let authority = scheme + "://" + authorityHost + (port.map { isDefaultPort ? "" : ":\($0)" } ?? "")
        let canonicalPath = catalogRemovingDotSegments(path.isEmpty ? "/" : path)
        let canonicalQuery = normalizedQuery.map { "?\($0)" } ?? ""
        let canonical = authority + (canonicalPath.isEmpty ? "/" : canonicalPath) + canonicalQuery
        guard canonical.utf8.count <= Self.maximumURLUTF8Count,
              let canonicalURL = URL(string: canonical),
              canonicalURL.baseURL == nil else {
            throw CatalogContractFailure.invalid()
        }

        normalizedURL = NormalizedSourceURL(rawValue: canonical)
        normalizerRevision = Self.currentNormalizerRevision
    }

    /// Rehydrates an identity already accepted under a recorded normalizer revision. It validates
    /// the URI structure without reinterpreting it under today's mapping table.
    public init(acceptedNormalizedURL: NormalizedSourceURL, normalizerRevision: UInt16) throws {
        let raw = acceptedNormalizedURL.rawValue
        guard normalizerRevision > 0,
              raw.utf8.count <= Self.maximumURLUTF8Count,
              let url = URL(string: raw),
              url.baseURL == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let hostValue = url.host,
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              let path = catalogNormalizedPercentEscapes(components.percentEncodedPath),
              (components.port.map { (1...65_535).contains($0) } ?? true) else {
            throw CatalogContractFailure.invalid()
        }
        let host = hostValue.lowercased()
        guard catalogASCIIHostIsValid(host) else { throw CatalogContractFailure.invalid() }
        let isDefaultPort = (scheme == "http" && components.port == 80)
            || (scheme == "https" && components.port == 443)
        let authorityHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let canonicalPath = catalogRemovingDotSegments(path.isEmpty ? "/" : path)
        let canonicalQuery: String
        if let encodedQuery = components.percentEncodedQuery {
            guard let normalizedQuery = catalogNormalizedPercentEscapes(encodedQuery) else {
                throw CatalogContractFailure.invalid()
            }
            canonicalQuery = "?\(normalizedQuery)"
        } else {
            canonicalQuery = ""
        }
        let canonical = "\(scheme)://\(authorityHost)"
            + (components.port.map { isDefaultPort ? "" : ":\($0)" } ?? "")
            + (canonicalPath.isEmpty ? "/" : canonicalPath)
            + canonicalQuery
        guard canonical == raw else { throw CatalogContractFailure.invalid() }
        self.normalizedURL = acceptedNormalizedURL
        self.normalizerRevision = normalizerRevision
    }

    public static func normalize(_ input: URL) throws -> Self {
        try Self(normalizing: input)
    }

    public func identityKey(for installationID: InstallationID) -> SourceIdentityKey {
        SourceIdentityKey(installationID: installationID, normalizedURL: normalizedURL)
    }

    public var description: String { "SourceURLIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded alias history for URL-normalizer upgrades. Migrations append the old identity;
/// they never silently merge two sources that collide under a newer mapping table.
public struct SourceURLAliasSet: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumAliases = 16

    public let current: SourceURLIdentity
    public let acceptedAliases: [SourceURLIdentity]

    public init(current: SourceURLIdentity, acceptedAliases: [SourceURLIdentity] = []) throws {
        let identities = [current] + acceptedAliases
        let normalizedStrings = identities.map(\.normalizedURL.rawValue)
        guard acceptedAliases.count <= Self.maximumAliases,
              Set(normalizedStrings).count == normalizedStrings.count,
              acceptedAliases.allSatisfy({ $0.normalizerRevision < current.normalizerRevision }) else {
            throw CatalogContractFailure.invalid()
        }
        self.current = current
        self.acceptedAliases = acceptedAliases
    }

    public func accepts(_ identity: SourceURLIdentity) -> Bool {
        current.normalizedURL == identity.normalizedURL || acceptedAliases.contains {
            $0.normalizedURL == identity.normalizedURL
        }
    }

    public func migrating(to next: SourceURLIdentity) throws -> Self {
        guard next.normalizerRevision > current.normalizerRevision else {
            throw CatalogContractFailure.invalid()
        }
        var aliases = acceptedAliases.filter { $0.normalizedURL != next.normalizedURL }
        if current.normalizedURL != next.normalizedURL {
            aliases.append(current)
        }
        return try Self(current: next, acceptedAliases: aliases)
    }

    public var description: String { "SourceURLAliasSet(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen execution identity for a catalog boundary. Source generation is explicit because it is
/// not one of the account/device generations in `ContextGenerations`.
public struct CatalogRequestContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let sourceGeneration: SourceGeneration
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        sourceGeneration: SourceGeneration,
        deadline: MonotonicDeadline
    ) {
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.sourceGeneration = sourceGeneration
        self.deadline = deadline
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentSourceGeneration: SourceGeneration,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw CatalogContractFailure.cancelled(self) }
        guard !deadline.isExpired(at: now) else { throw CatalogContractFailure.expired(self) }
        guard scope == currentScope,
              generations == currentGenerations,
              sourceGeneration == currentSourceGeneration else {
            throw CatalogContractFailure.stale(self)
        }
    }

    public var description: String { "CatalogRequestContext(<redacted>)" }
    public var debugDescription: String { description }
}

/// An untrusted request to preview a source. URL content is never emitted in descriptions.
public struct SourceInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL
    public let context: CatalogRequestContext

    public init(url: URL, context: CatalogRequestContext) {
        self.url = url
        self.context = context
    }

    public var description: String { "SourceInput(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SourceGroupID: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard catalogIdentifierIsValid(rawValue, maximumUTF8Count: 255) else {
            throw CatalogContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "SourceGroupID(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SourceRedirectEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let from: SourceURLIdentity
    public let to: SourceURLIdentity
    public let statusCode: UInt16

    public init(from: SourceURLIdentity, to: SourceURLIdentity, statusCode: UInt16) throws {
        guard (300...399).contains(statusCode) else { throw CatalogContractFailure.invalid() }
        self.from = from
        self.to = to
        self.statusCode = statusCode
    }

    public var description: String { "SourceRedirectEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SourceValidationSeverity: String, CaseIterable, Hashable, Sendable {
    case warning
    case blocking
}

/// Stable validation codes avoid retaining upstream parser errors or untrusted strings.
public enum SourceValidationCode: String, CaseIterable, Hashable, Sendable {
    case unsupportedSchema
    case missingRequiredField
    case malformedIdentifier
    case duplicateIdentifier
    case invalidURL
    case invalidDigest
    case invalidSize
    case invalidOperatingSystemRange
    case blockedSource
    case unsupportedPlatform
    case unknownOptionalField
    case contentLimitExceeded
}

public struct SourceValidationIssue: Hashable, Sendable {
    public let code: SourceValidationCode
    public let severity: SourceValidationSeverity

    public init(code: SourceValidationCode, severity: SourceValidationSeverity) {
        self.code = code
        self.severity = severity
    }
}

public struct SourceValidationReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumIssues = 256

    public let issues: [SourceValidationIssue]
    public let isAdmissible: Bool

    public init(issues: [SourceValidationIssue]) throws {
        guard issues.count <= Self.maximumIssues,
              Set(issues).count == issues.count else {
            throw CatalogContractFailure.invalid()
        }
        self.issues = issues
        isAdmissible = !issues.contains { $0.severity == .blocking }
    }

    public var description: String { "SourceValidationReport(issues: \(issues.count), admissible: \(isAdmissible))" }
    public var debugDescription: String { description }
}

/// Immutable preview result. Its digest is supplied by the validating producer; this Domain value
/// does not compute or authenticate feed bytes.
public struct SourceCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRedirects = 5

    public let id: UUID
    public let revision: SHA256Digest
    public let requestIdentity: SourceURLIdentity
    public let finalIdentity: SourceURLIdentity
    public let redirects: [SourceRedirectEvidence]
    public let schemaDigest: SHA256Digest
    public let declaredGroupID: SourceGroupID?
    public let validation: SourceValidationReport
    public let context: CatalogRequestContext

    public init(
        id: UUID,
        revision: SHA256Digest,
        requestIdentity: SourceURLIdentity,
        finalIdentity: SourceURLIdentity,
        redirects: [SourceRedirectEvidence],
        schemaDigest: SHA256Digest,
        declaredGroupID: SourceGroupID?,
        validation: SourceValidationReport,
        context: CatalogRequestContext
    ) throws {
        guard redirects.count <= Self.maximumRedirects,
              redirects.first?.from == nil || redirects.first?.from == requestIdentity,
              redirects.last?.to == nil || redirects.last?.to == finalIdentity else {
            throw CatalogContractFailure.invalid(context)
        }
        if redirects.count > 1 {
            for index in 1..<redirects.count where redirects[index - 1].to != redirects[index].from {
                throw CatalogContractFailure.invalid(context)
            }
        }
        guard redirects.isEmpty ? requestIdentity == finalIdentity : true else {
            throw CatalogContractFailure.invalid(context)
        }

        self.id = id
        self.revision = revision
        self.requestIdentity = requestIdentity
        self.finalIdentity = finalIdentity
        self.redirects = redirects
        self.schemaDigest = schemaDigest
        self.declaredGroupID = declaredGroupID
        self.validation = validation
        self.context = context
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentSourceGeneration: SourceGeneration,
        at now: MonotonicInstant
    ) throws {
        try context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentSourceGeneration: currentSourceGeneration,
            at: now
        )
        guard validation.isAdmissible else { throw CatalogContractFailure.invalid(context) }
    }

    public var description: String { "SourceCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SourceTrustChoice: String, CaseIterable, Hashable, Sendable {
    /// Allows source metadata and release links to be shown; it does not authenticate a publisher.
    case metadataAndReleaseSelection
    /// Allows metadata display but requires a later explicit decision before selecting a release.
    case metadataOnly
    case blocked
}

/// User consent is bound to one immutable candidate revision and one frozen operation attempt.
public struct SourceConsent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let decisionID: DecisionID
    public let candidateID: UUID
    public let candidateRevision: SHA256Digest
    public let trustChoice: SourceTrustChoice
    public let context: CatalogRequestContext
    public let expiresAt: MonotonicDeadline

    public init(
        decisionID: DecisionID,
        candidate: SourceCandidate,
        trustChoice: SourceTrustChoice,
        context: CatalogRequestContext,
        expiresAt: MonotonicDeadline
    ) throws {
        guard candidate.context == context,
              expiresAt.instant <= context.deadline.instant else {
            throw CatalogContractFailure.invalid(context)
        }
        self.decisionID = decisionID
        candidateID = candidate.id
        candidateRevision = candidate.revision
        self.trustChoice = trustChoice
        self.context = context
        self.expiresAt = expiresAt
    }

    public func validate(
        for candidate: SourceCandidate,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentSourceGeneration: SourceGeneration,
        at now: MonotonicInstant
    ) throws {
        try context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentSourceGeneration: currentSourceGeneration,
            at: now
        )
        guard !expiresAt.isExpired(at: now) else { throw CatalogContractFailure.expired(context) }
        guard candidate.id == candidateID,
              candidate.revision == candidateRevision,
              candidate.context == context else { throw CatalogContractFailure.stale(context) }
        guard candidate.validation.isAdmissible else { throw CatalogContractFailure.invalid(context) }
        guard trustChoice != .blocked else { throw CatalogContractFailure.rejected(context) }
    }

    public var description: String { "SourceConsent(<redacted>)" }
    public var debugDescription: String { description }
}

/// A monotonically increasing source-corpus revision and its validated canonical digest.
public struct CatalogRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceID: SourceID
    public let revision: UInt64
    public let sourceGeneration: SourceGeneration
    public let corpusDigest: SHA256Digest

    public init(
        sourceID: SourceID,
        revision: UInt64,
        sourceGeneration: SourceGeneration,
        corpusDigest: SHA256Digest
    ) {
        self.sourceID = sourceID
        self.revision = revision
        self.sourceGeneration = sourceGeneration
        self.corpusDigest = corpusDigest
    }

    public var description: String { "CatalogRevision(source: <redacted>, revision: \(revision))" }
    public var debugDescription: String { description }
}

public enum CatalogFreshness: String, CaseIterable, Hashable, Sendable {
    case current
    case stale
    case unavailable
}

/// Read observation that keeps the prior validated revision visible after a failed refresh.
public struct CatalogObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceID: SourceID
    public let lastGoodRevision: CatalogRevision?
    public let freshness: CatalogFreshness
    public let lastFailure: Failure?

    public init(
        sourceID: SourceID,
        lastGoodRevision: CatalogRevision?,
        freshness: CatalogFreshness,
        lastFailure: Failure?
    ) throws {
        guard lastGoodRevision?.sourceID == nil || lastGoodRevision?.sourceID == sourceID else {
            throw CatalogContractFailure.invalid()
        }
        switch freshness {
        case .current:
            guard lastGoodRevision != nil, lastFailure == nil else { throw CatalogContractFailure.invalid() }
        case .stale:
            guard lastGoodRevision != nil, lastFailure != nil else { throw CatalogContractFailure.invalid() }
        case .unavailable:
            guard lastGoodRevision == nil, lastFailure != nil else { throw CatalogContractFailure.invalid() }
        }
        self.sourceID = sourceID
        self.lastGoodRevision = lastGoodRevision
        self.freshness = freshness
        self.lastFailure = lastFailure
    }

    public var description: String { "CatalogObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Numeric OS version used only for compatibility comparisons, never for release ordering.
public struct CatalogOSVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
    public static let maximumComponents = 4
    public let components: [UInt32]

    public init(_ value: String) throws {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= Self.maximumComponents else { throw CatalogContractFailure.invalid() }
        var parsed: [UInt32] = []
        for part in parts {
            guard !part.isEmpty,
                  part.utf8.allSatisfy({ (48...57).contains($0) }),
                  !(part.count > 1 && part.first == "0"),
                  let component = UInt32(part) else { throw CatalogContractFailure.invalid() }
            parsed.append(component)
        }
        while parsed.count > 1 && parsed.last == 0 { parsed.removeLast() }
        components = parsed
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public var description: String { components.map(String.init).joined(separator: ".") }
}

public struct CatalogOSRange: Hashable, Sendable {
    public let minimum: CatalogOSVersion?
    public let maximum: CatalogOSVersion?

    public init(minimum: CatalogOSVersion? = nil, maximum: CatalogOSVersion? = nil) throws {
        if let minimum, let maximum, minimum > maximum {
            throw CatalogContractFailure.invalid()
        }
        self.minimum = minimum
        self.maximum = maximum
    }

    public func contains(_ value: CatalogOSVersion) -> Bool {
        (minimum.map { value >= $0 } ?? true) && (maximum.map { value <= $0 } ?? true)
    }
}

/// Bounded untrusted feed text. Callers must sanitize Markdown/HTML again at the rendering boundary.
public struct CatalogText: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumUTF8Count = 16_384
    public let value: String

    public init(_ value: String, maximumUTF8Count: Int = 16_384) throws {
        guard maximumUTF8Count > 0,
              maximumUTF8Count <= Self.maximumUTF8Count,
              catalogTextIsValid(value, maximumUTF8Count: maximumUTF8Count) else {
            throw CatalogContractFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "CatalogText(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CatalogPermission: Hashable, Sendable {
    public let identifier: CatalogText
    public let explanation: CatalogText?

    public init(identifier: CatalogText, explanation: CatalogText? = nil) throws {
        guard catalogIdentifierIsValid(identifier.value, maximumUTF8Count: 512) else {
            throw CatalogContractFailure.invalid()
        }
        self.identifier = identifier
        self.explanation = explanation
    }
}

public struct CatalogArtwork: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL
    public let accessibilityLabel: CatalogText?

    public init(url: URL, accessibilityLabel: CatalogText? = nil) throws {
        guard catalogLinkIsValid(url) else {
            throw CatalogContractFailure.invalid()
        }
        self.url = url
        self.accessibilityLabel = accessibilityLabel
    }

    public var description: String { "CatalogArtwork(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CatalogNewsItem: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identifier: CatalogText
    public let title: CatalogText
    public let body: CatalogText
    public let publishedAt: Date?
    public let link: URL?

    public init(identifier: CatalogText, title: CatalogText, body: CatalogText, publishedAt: Date? = nil, link: URL? = nil) throws {
        guard catalogIdentifierIsValid(identifier.value, maximumUTF8Count: 256) else {
            throw CatalogContractFailure.invalid()
        }
        if let link {
            guard catalogLinkIsValid(link) else {
                throw CatalogContractFailure.invalid()
            }
        }
        self.identifier = identifier
        self.title = title
        self.body = body
        self.publishedAt = publishedAt
        self.link = link
    }

    public var description: String { "CatalogNewsItem(<redacted>)" }
    public var debugDescription: String { description }
}

/// One source story. A publisher's optional bundle identifier refers only to the same source.
public struct CatalogSourceNews: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let item: CatalogNewsItem
    public let appBundleID: OriginalBundleID?
    public let artwork: CatalogArtwork?
    public let requestsNotification: Bool

    public init(item: CatalogNewsItem, appBundleID: OriginalBundleID?, artwork: CatalogArtwork?,
                requestsNotification: Bool) throws {
        guard appBundleID.map({ catalogBundleIdentifierIsValid($0.rawValue) }) ?? true,
              item.publishedAt?.timeIntervalSinceReferenceDate.isFinite != false else {
            throw CatalogContractFailure.invalid()
        }
        self.item = item
        self.appBundleID = appBundleID
        self.artwork = artwork
        self.requestsNotification = requestsNotification
    }

    public var description: String { "CatalogSourceNews(<redacted>)" }
    public var debugDescription: String { description }
}

/// The legacy source fields are private catalog metadata. The token field is represented
/// only by its presence. No credential or source-authentication capability is retained here.
public struct CatalogSourceAuthenticationHeritage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Availability: Hashable, Sendable { case unavailable }

    public let supportURL: URL?
    public let legacyTokenFieldPresent: Bool
    public let skipPatreonDownloads: String?
    public var availability: Availability { .unavailable }

    public init(supportURL: URL?, legacyTokenFieldPresent: Bool, skipPatreonDownloads: String?) throws {
        if let supportURL, !catalogLinkIsValid(supportURL) { throw CatalogContractFailure.invalid() }
        if let skipPatreonDownloads, !skipPatreonDownloads.isEmpty {
            _ = try CatalogText(skipPatreonDownloads)
        }
        self.supportURL = supportURL
        self.legacyTokenFieldPresent = legacyTokenFieldPresent
        self.skipPatreonDownloads = skipPatreonDownloads
    }

    public var description: String { "CatalogSourceAuthenticationHeritage(unavailable, <redacted>)" }
    public var debugDescription: String { description }
}

public struct CatalogPledgeMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Enforcement: Hashable, Sendable { case inert }

    /// Historical feed claims retain their original types, including explicit false and absence.
    public struct LegacyClaim: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let isRequired: Bool?
        public let isPledged: Bool?
        public let isHidden: Bool?
        public let prefersCustomPledge: Bool?
        public let amount: Decimal?
        public let currency: String?

        public init(isRequired: Bool?, isPledged: Bool?, isHidden: Bool?, prefersCustomPledge: Bool?,
                    amount: Decimal?, currency: String?) throws {
            guard amount?.isNaN != true else { throw CatalogContractFailure.invalid() }
            if let currency, !currency.isEmpty { _ = try CatalogText(currency) }
            self.isRequired = isRequired
            self.isPledged = isPledged
            self.isHidden = isHidden
            self.prefersCustomPledge = prefersCustomPledge
            self.amount = amount
            self.currency = currency
        }

        public var description: String { "CatalogPledgeMetadata.LegacyClaim(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let isRequired: Bool
    public let link: URL?
    public let legacyClaim: LegacyClaim?
    public var enforcement: Enforcement { .inert }

    public init(isRequired: Bool = false, link: URL? = nil, legacyClaim: LegacyClaim? = nil) throws {
        if let link {
            guard catalogLinkIsValid(link) else {
                throw CatalogContractFailure.invalid()
            }
        }
        self.isRequired = isRequired
        self.link = link
        self.legacyClaim = legacyClaim
    }

    public var description: String { "CatalogPledgeMetadata(inert, <redacted>)" }
    public var debugDescription: String { description }
}

public struct CatalogMarketplaceMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let isMarketplace: Bool
    public let link: URL?

    public init(isMarketplace: Bool = false, link: URL? = nil) throws {
        if let link {
            guard catalogLinkIsValid(link) else {
                throw CatalogContractFailure.invalid()
            }
        }
        self.isMarketplace = isMarketplace
        self.link = link
    }

    public var description: String { "CatalogMarketplaceMetadata(<redacted>)" }
    public var debugDescription: String { description }
}

/// Source-scoped app metadata. Pledge and marketplace flags are represented as feed claims only;
/// neither creates an authentication or distribution capability.
public struct SourceApplication: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumPermissions = 128
    public static let maximumScreenshots = 32
    public static let maximumNewsItems = 256

    public let id: SourceAppID
    public let key: SourceApplicationKey
    public let revision: CatalogRevision
    public let name: CatalogText
    public let developer: CatalogText?
    public let subtitle: CatalogText?
    public let localizedDescription: CatalogText?
    public let category: CatalogText?
    public let icon: CatalogArtwork?
    public let websiteURL: URL?
    public let permissions: [CatalogPermission]
    public let screenshots: [CatalogArtwork]
    public let news: [CatalogNewsItem]
    public let operatingSystems: CatalogOSRange
    public let pledge: CatalogPledgeMetadata
    public let marketplace: CatalogMarketplaceMetadata

    public init(
        id: SourceAppID,
        key: SourceApplicationKey,
        revision: CatalogRevision,
        name: CatalogText,
        developer: CatalogText? = nil,
        subtitle: CatalogText? = nil,
        localizedDescription: CatalogText? = nil,
        category: CatalogText? = nil,
        icon: CatalogArtwork? = nil,
        websiteURL: URL? = nil,
        permissions: [CatalogPermission] = [],
        screenshots: [CatalogArtwork] = [],
        news: [CatalogNewsItem] = [],
        operatingSystems: CatalogOSRange? = nil,
        pledge: CatalogPledgeMetadata? = nil,
        marketplace: CatalogMarketplaceMetadata? = nil
    ) throws {
        guard revision.sourceID == key.sourceID,
              catalogBundleIdentifierIsValid(key.originalBundleID.rawValue),
              permissions.count <= Self.maximumPermissions,
              screenshots.count <= Self.maximumScreenshots,
              news.count <= Self.maximumNewsItems,
              Set(permissions.map(\.identifier.value)).count == permissions.count,
              Set(news.map(\.identifier.value)).count == news.count,
              Self.aggregateMetadataByteCount(
                  name: name,
                  developer: developer,
                  subtitle: subtitle,
                  localizedDescription: localizedDescription,
                  category: category,
                  icon: icon,
                  permissions: permissions,
                  news: news,
                  pledgeCurrency: pledge?.legacyClaim?.currency
              ) <= 8 * 1_024 * 1_024 else {
            throw CatalogContractFailure.invalid()
        }
        if let websiteURL, !catalogLinkIsValid(websiteURL) {
            throw CatalogContractFailure.invalid()
        }
        self.id = id
        self.key = key
        self.revision = revision
        self.name = name
        self.developer = developer
        self.subtitle = subtitle
        self.localizedDescription = localizedDescription
        self.category = category
        self.icon = icon
        self.websiteURL = websiteURL
        self.permissions = permissions
        self.screenshots = screenshots
        self.news = news
        self.operatingSystems = try operatingSystems ?? CatalogOSRange()
        self.pledge = try pledge ?? CatalogPledgeMetadata()
        self.marketplace = try marketplace ?? CatalogMarketplaceMetadata()
    }

    private static func aggregateMetadataByteCount(
        name: CatalogText,
        developer: CatalogText?,
        subtitle: CatalogText?,
        localizedDescription: CatalogText?,
        category: CatalogText?,
        icon: CatalogArtwork?,
        permissions: [CatalogPermission],
        news: [CatalogNewsItem],
        pledgeCurrency: String?
    ) -> Int {
        var count = name.value.utf8.count
        count += developer?.value.utf8.count ?? 0
        count += subtitle?.value.utf8.count ?? 0
        count += localizedDescription?.value.utf8.count ?? 0
        count += category?.value.utf8.count ?? 0
        count += pledgeCurrency?.utf8.count ?? 0
        count += icon?.url.absoluteString.utf8.count ?? 0
        count += icon?.accessibilityLabel?.value.utf8.count ?? 0
        count += permissions.reduce(0) { $0 + $1.identifier.value.utf8.count + ($1.explanation?.value.utf8.count ?? 0) }
        count += news.reduce(0) { $0 + $1.identifier.value.utf8.count + $1.title.value.utf8.count + $1.body.value.utf8.count }
        return count
    }

    public var description: String { "SourceApplication(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ReleaseQuery: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumResults: UInt16 = 200

    public let sourceApplication: SourceApplicationKey
    public let channel: ReleaseTrackID?
    public let targetOS: CatalogOSVersion
    public let platform: ReleasePlatformID
    public let catalogRevision: CatalogRevision
    public let context: CatalogRequestContext
    public let limit: UInt16

    public init(
        sourceApplication: SourceApplicationKey,
        channel: ReleaseTrackID? = nil,
        targetOS: CatalogOSVersion,
        platform: ReleasePlatformID,
        catalogRevision: CatalogRevision,
        context: CatalogRequestContext,
        limit: UInt16 = Self.maximumResults
    ) throws {
        guard (1...Self.maximumResults).contains(limit) else {
            throw CatalogContractFailure.invalid(context)
        }
        try Self.validateApplicationScope(sourceApplication, revision: catalogRevision, context: context)
        self.sourceApplication = sourceApplication
        self.channel = channel
        self.targetOS = targetOS
        self.platform = platform
        self.catalogRevision = catalogRevision
        self.context = context
        self.limit = limit
    }

    fileprivate static func validateApplicationScope(
        _ application: SourceApplicationKey,
        revision: CatalogRevision,
        context: CatalogRequestContext
    ) throws {
        guard catalogBundleIdentifierIsValid(application.originalBundleID.rawValue),
              application.sourceID == revision.sourceID,
              context.scope.sourceID == application.sourceID,
              context.scope.appID == .catalog(application) else {
            throw CatalogContractFailure.invalid(context)
        }
        guard context.sourceGeneration == revision.sourceGeneration else {
            throw CatalogContractFailure.stale(context)
        }
    }

    public var description: String { "ReleaseQuery(<redacted>)" }
    public var debugDescription: String { description }
}

/// Selection context consumed by `select`; it binds the release to the caller's operation and
/// attempt before M08 receives an `AcquisitionSpec`.
public struct TargetCompatibility: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceApplication: SourceApplicationKey
    public let operatingSystem: CatalogOSVersion
    public let platform: ReleasePlatformID
    public let catalogRevision: CatalogRevision
    public let context: CatalogRequestContext
    public let download: DownloadIdentity
    public let httpOriginConsent: HTTPOriginConsent?
    /// M11's explicit destination, separate from M09's source query authority.
    /// No source ID enters the installed/provisioning owner scope.
    public let installationScope: Scope?
    public var acquisitionScope: Scope { installationScope ?? context.scope }

    public init(
        sourceApplication: SourceApplicationKey,
        operatingSystem: CatalogOSVersion,
        platform: ReleasePlatformID,
        catalogRevision: CatalogRevision,
        context: CatalogRequestContext,
        download: DownloadIdentity,
        httpOriginConsent: HTTPOriginConsent? = nil,
        installationScope: Scope? = nil
    ) throws {
        try ReleaseQuery.validateApplicationScope(sourceApplication, revision: catalogRevision, context: context)
        if let destination = installationScope {
            guard case .installed(let slot) = destination.appID,
                  destination.installationID == context.scope.installationID,
                  destination.accountID == context.scope.accountID, destination.teamID == context.scope.teamID,
                  destination.deviceID == context.scope.deviceID, slot.deviceID == destination.deviceID,
                  destination.sourceID == nil, context.generations.device != nil else {
                throw CatalogContractFailure.invalid(context)
            }
        }
        if let consent = httpOriginConsent {
            guard consent.scope == (installationScope ?? context.scope), consent.generations == context.generations else {
                throw CatalogContractFailure.invalid(context)
            }
        }
        self.installationScope = installationScope
        self.sourceApplication = sourceApplication
        self.operatingSystem = operatingSystem
        self.platform = platform
        self.catalogRevision = catalogRevision
        self.context = context
        self.download = download
        self.httpOriginConsent = httpOriginConsent
    }

    public func validate(at now: MonotonicInstant) throws {
        try context.validate(
            currentScope: context.scope,
            currentGenerations: context.generations,
            currentSourceGeneration: catalogRevision.sourceGeneration,
            at: now
        )
    }

    public var description: String { "TargetCompatibility(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable feed release snapshot. Missing content digests remain explicitly unauthenticated.
public struct ReleaseDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: ReleaseID
    public let sourceAppID: SourceAppID
    public let key: SourceReleaseKey
    public let catalogRevision: CatalogRevision
    public let artifactURL: URL
    public let contentDigest: ArtifactContentDigest?
    public let expectedByteCount: UInt64?
    public let operatingSystems: CatalogOSRange
    public let feedOrder: UInt32
    public let publishedAt: Date?
    public let notes: CatalogText?

    public init(
        id: ReleaseID,
        sourceAppID: SourceAppID,
        sourceApplication: SourceApplicationKey,
        track: ReleaseTrackID,
        version: ReleaseVersion,
        build: ReleaseBuild?,
        platform: ReleasePlatformID,
        descriptorDigest: ArtifactDescriptorDigest,
        catalogRevision: CatalogRevision,
        artifactURL: URL,
        contentDigest: ArtifactContentDigest?,
        expectedByteCount: UInt64?,
        operatingSystems: CatalogOSRange,
        feedOrder: UInt32,
        publishedAt: Date? = nil,
        notes: CatalogText? = nil
    ) throws {
        guard sourceApplication.sourceID == catalogRevision.sourceID,
              catalogBundleIdentifierIsValid(sourceApplication.originalBundleID.rawValue),
              catalogIdentifierIsValid(track.rawValue, maximumUTF8Count: 128),
              catalogIdentifierIsValid(version.rawValue, maximumUTF8Count: 256),
              build.map({ catalogIdentifierIsValid($0.rawValue, maximumUTF8Count: 128) }) ?? true,
              catalogIdentifierIsValid(platform.rawValue, maximumUTF8Count: 64),
              expectedByteCount.map({ $0 > 0 && $0 <= ArchivePolicy.maximumCompressedInputBytes }) ?? true,
              catalogLinkIsValid(artifactURL) else {
            throw CatalogContractFailure.invalid()
        }
        key = SourceReleaseKey(
            sourceApplication: sourceApplication,
            trackID: track,
            version: version,
            build: build,
            platform: platform,
            artifactDescriptorDigest: descriptorDigest
        )
        self.id = id
        self.sourceAppID = sourceAppID
        self.catalogRevision = catalogRevision
        self.artifactURL = artifactURL
        self.contentDigest = contentDigest
        self.expectedByteCount = expectedByteCount
        self.operatingSystems = operatingSystems
        self.feedOrder = feedOrder
        self.publishedAt = publishedAt
        self.notes = notes
    }

    public static func precedesInFeed(_ first: Self, _ second: Self) -> Bool {
        (first.feedOrder, first.id.rawValue.uuidString) < (second.feedOrder, second.id.rawValue.uuidString)
    }

    public func select(for target: TargetCompatibility, at now: MonotonicInstant) throws -> AcquisitionSpec {
        try target.validate(at: now)
        guard key.sourceApplication == target.sourceApplication,
              key.platform == target.platform,
              catalogRevision == target.catalogRevision,
              catalogRevision.sourceGeneration == target.context.sourceGeneration,
              operatingSystems.contains(target.operatingSystem) else {
            throw CatalogContractFailure.stale(target.context)
        }
        if artifactURL.scheme?.lowercased() == "http" {
            guard let consent = target.httpOriginConsent,
                  let origin = catalogOrigin(artifactURL),
                  consent.origin == origin else {
                throw CatalogContractFailure.rejected(target.context)
            }
        }
        return try AcquisitionSpec(
            download: target.download,
            operation: target.context.operation,
            scope: target.acquisitionScope,
            generations: target.context.generations,
            source: .remote(artifactURL),
            expectedDigest: contentDigest,
            expectedByteCount: expectedByteCount,
            releaseID: id,
            deadline: target.context.deadline
        )
    }

    public var description: String { "ReleaseDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

public struct FetchPolicy: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRedirects: UInt8 = 5
    public static let maximumResponseBytes: UInt64 = 16 * 1_024 * 1_024

    public let context: CatalogRequestContext
    public let expectedRevision: UInt64
    public let redirectLimit: UInt8
    public let responseByteLimit: UInt64
    public let responseCachingDisabled: Bool

    public init(
        context: CatalogRequestContext,
        expectedRevision: UInt64,
        redirectLimit: UInt8 = Self.maximumRedirects,
        responseByteLimit: UInt64 = Self.maximumResponseBytes,
        responseCachingDisabled: Bool = false
    ) throws {
        guard redirectLimit <= Self.maximumRedirects,
              (1...Self.maximumResponseBytes).contains(responseByteLimit) else {
            throw CatalogContractFailure.invalid(context)
        }
        self.context = context
        self.expectedRevision = expectedRevision
        self.redirectLimit = redirectLimit
        self.responseByteLimit = responseByteLimit
        self.responseCachingDisabled = responseCachingDisabled
    }

    public func validate(sourceID: SourceID, at now: MonotonicInstant) throws {
        guard context.scope.sourceID == sourceID else { throw CatalogContractFailure.stale(context) }
        try context.validate(
            currentScope: context.scope,
            currentGenerations: context.generations,
            currentSourceGeneration: context.sourceGeneration,
            at: now
        )
    }

    public var description: String { "FetchPolicy(<redacted>)" }
    public var debugDescription: String { description }
}

/// Receipt for catalog detachment only. It never represents uninstall, leased-byte deletion,
/// or deletion of installed-app metadata.
public struct SourceRemovalReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceID: SourceID
    public let previousRevision: UInt64
    public let removalRevision: UInt64
    public let retainedInstalledAssociations: UInt64
    public let retainedLeases: UInt64
    public let releasedUnleasedCacheEntries: UInt64
    public let sourceTombstonePreserved: Bool

    public init(
        sourceID: SourceID,
        previousRevision: UInt64,
        removalRevision: UInt64,
        retainedInstalledAssociations: UInt64,
        retainedLeases: UInt64,
        releasedUnleasedCacheEntries: UInt64,
        sourceTombstonePreserved: Bool
    ) throws {
        guard removalRevision > previousRevision, sourceTombstonePreserved else {
            throw CatalogContractFailure.invalid()
        }
        self.sourceID = sourceID
        self.previousRevision = previousRevision
        self.removalRevision = removalRevision
        self.retainedInstalledAssociations = retainedInstalledAssociations
        self.retainedLeases = retainedLeases
        self.releasedUnleasedCacheEntries = releasedUnleasedCacheEntries
        self.sourceTombstonePreserved = sourceTombstonePreserved
    }

    public var description: String { "SourceRemovalReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// M09 owns the source registry, feed validation/merge, catalog revisions and release snapshots.
/// Implementations belong outside Domain; this contract performs no networking or persistence.
public protocol CatalogPort: Sendable {
    func normalize(_ input: URL) throws -> SourceURLIdentity
    func preview(_ input: SourceInput) async throws -> SourceCandidate
    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID
    func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision
    /// Returns at most `query.limit` items in stable feed order, all from its frozen revision.
    func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor]
    func select(_ release: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec
    func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt
}

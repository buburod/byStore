import Foundation
import Darwin

/// A complete ordinary export. Only M04's registry encoder can construct this value.
public struct ProviderRegistryJSON: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: Data

    fileprivate init(bytes: Data) { self.bytes = bytes }

    public var description: String { "ProviderRegistryJSON(<redacted>)" }
    public var debugDescription: String { description }
}

/// The encrypted handoff uses the existing owner-bound protected export contract. Ordinary JSON
/// never requires this port. Its input is restricted to the same allowlisted registry fields.
@_spi(ProviderRegistryTransfer) public protocol ProtectedProviderRegistryTransfer: Sendable {
    func prepareRegistryExport(
        _ payload: ProtectedProviderRegistryJSON, snapshotID: ConfigSnapshotID,
        context: FrozenContext, operation: OperationIdentity, protection: ExportProtection, deadline: MonotonicDeadline
    ) async throws -> ExportLease
}

@_spi(ProviderRegistryTransfer) public protocol RetainedProviderRegistryReader: Sendable {
    func readRetainedOriginal(_ reference: ConfigurationRetainedReference, deadline: MonotonicDeadline) async throws -> Data
}

@_spi(ProviderRegistryTransfer) public struct ProtectedProviderRegistryJSON: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let bytes: Data

    fileprivate init(bytes: Data) { self.bytes = bytes }

    public var description: String { "ProtectedProviderRegistryJSON(<redacted>)" }
    public var debugDescription: String { description }
}

public extension ProviderSettings {
    /// Emits all rows in saved order. SideStore reads name/address and ignores the visibility
    /// extension. An unsupported or private row prevents the entire ordinary export.
    static func ordinaryRegistryExport(_ registry: ProviderRegistrySnapshot) throws -> ProviderRegistryJSON {
        let (bytes, requiresProtection) = try registryExportPayload(registry)
        guard !requiresProtection else { throw registryExportFailure(.userRejected) }
        return ProviderRegistryJSON(bytes: bytes)
    }

    @_spi(ProviderRegistryTransfer) static func protectedRegistryExport(
        _ registry: ProviderRegistrySnapshot
    ) throws -> ProtectedProviderRegistryJSON {
        let (bytes, _) = try registryExportPayload(registry)
        return ProtectedProviderRegistryJSON(bytes: bytes)
    }

    private static func registryExportPayload(_ registry: ProviderRegistrySnapshot) throws -> (Data, Bool) {
        var requiresProtection = false
        var rows: [RegistryTransferRow] = []
        rows.reserveCapacity(registry.entries.count)
        for entry in registry.entries {
            if try RegistryExportClassification.requiresProtection(entry) { requiresProtection = true }
            rows.append(RegistryTransferRow(name: entry.name, address: entry.endpoint.canonicalASCII, isHidden: entry.isHidden))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(RegistryTransferEnvelope(servers: rows))
        guard bytes.count <= ConfigurationArtifactReadRequest.maximumCandidateBytes else {
            throw registryExportFailure(.invalidInput)
        }
        return (bytes, requiresProtection)
    }
}

private struct RegistryTransferEnvelope: Encodable {
    let servers: [RegistryTransferRow]
}

private struct RegistryTransferRow: Encodable {
    let name: String
    let address: String
    let isHidden: Bool
}

private enum RegistryExportClassification {
    private static let authenticationFieldNames: Set<String> = [
        "accesskey", "accesssecret", "accesstoken", "adi", "adiblob", "apikey", "auth", "authentication",
        "authorization", "authtoken", "bearer", "clientsecret", "cookie", "credential", "credentials",
        "key", "mac", "password", "passwd", "pwd", "refreshtoken", "secret", "session", "sessionid",
        "sig", "signature", "token", "xamzcredential", "xamzsecuritytoken", "xamzsignature"
    ]
    private static let publicQueryNames: Set<String> = ["format", "lang", "locale", "region", "v", "version"]
    private static let privateHostSuffixes: Set<String> = [
        "corp", "home", "internal", "intranet", "lan", "local", "localhost", "onion", "private"
    ]

    static func requiresProtection(_ entry: ProviderRegistryEntry) throws -> Bool {
        guard let url = URLComponents(string: entry.endpoint.canonicalASCII), let host = url.host,
              let path = url.percentEncodedPath.removingPercentEncoding,
              url.percentEncodedQuery == nil || url.queryItems != nil
        else { throw registryExportFailure(.invalidInput) }

        let segments = path.split(separator: "/")
        let nameParts = entry.name.split(whereSeparator: { $0 == ":" || $0 == "=" })
        let query = url.queryItems ?? []
        guard !nameParts.dropLast().contains(where: { isAuthenticationField(String($0)) }),
              !containsCredentialShape(entry.name),
              !segments.dropLast().contains(where: { isAuthenticationField(String($0)) }),
              !segments.contains(where: {
                  containsCredentialShape(String($0)) || $0.split(separator: "=", maxSplits: 1).dropLast()
                      .contains { isAuthenticationField(String($0)) }
              }),
              !query.contains(where: {
                  isAuthenticationField($0.name) || containsCredentialShape($0.value ?? "")
              })
        else { throw registryExportFailure(.invalidInput) }

        return !isRoutableHost(host)
            || segments.contains(where: { $0.utf8.count > 48 || $0.contains("=") })
            || query.contains(where: {
                !publicQueryNames.contains($0.name.lowercased()) || !isPublicParameter($0.value ?? "")
            })
    }

    private static func isAuthenticationField(_ name: String) -> Bool {
        let normalized = String(name.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
        return authenticationFieldNames.contains(normalized)
            || normalized.hasSuffix("token") || normalized.hasSuffix("password") || normalized.hasSuffix("apikey")
            || normalized.hasPrefix("xapplei")
    }

    private static func containsCredentialShape(_ value: String) -> Bool {
        let folded = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded.hasPrefix("bearer ") || folded.hasPrefix("basic ") || folded.hasPrefix("eyj")
            && folded.split(separator: ".").count == 3
    }

    private static func isPublicParameter(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 16 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private static func isRoutableHost(_ host: String) -> Bool {
        let unbracketed = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        if inet_pton(AF_INET, unbracketed, &v4) == 1 {
            let address = UInt32(bigEndian: v4.s_addr)
            let first = address >> 24
            let second = address >> 16 & 255
            let third = address >> 8 & 255
            return ![0, 10, 127].contains(first) && first < 224
                && !(first == 100 && (64...127).contains(second))
                && !(first == 169 && second == 254)
                && !(first == 172 && (16...31).contains(second))
                && !(first == 192 && (second == 168 || second == 0 && (third == 0 || third == 2)))
                && !(first == 198 && (second == 18 || second == 19 || second == 51 && third == 100))
                && !(first == 203 && second == 0 && third == 113)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, unbracketed, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { bytes in
                // Only global-unicast literals, excluding documentation and local-use tunnels.
                bytes[0] & 0xE0 == 0x20 && !(bytes[0] == 0x20 && bytes[1] == 0x01
                    && (bytes[2] == 0 && bytes[3] < 2 || bytes[2] == 0x0d && bytes[3] == 0xb8))
                    && !(bytes[0] == 0x20 && bytes[1] == 0x02)
            }
        }
        let labels = unbracketed.lowercased().split(separator: ".")
        return labels.count >= 2 && labels.last.map { !privateHostSuffixes.contains(String($0)) } == true
    }
}

private func registryExportFailure(_ code: FailureCode) -> Failure {
    Failure(classification: FailureClassification(
        domain: .configuration, code: code, phase: .validating,
        retry: .userAction, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability
    ))
}

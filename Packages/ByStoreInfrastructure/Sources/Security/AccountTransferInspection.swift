@_spi(AccountTransfer) import ByStoreDomain
import CryptoKit
import Foundation

/// The protected input adapter resolves the exact file and passphrase during this borrow.
protocol ProtectedAccountTransferSourceAccess: Sendable {
    func withProtectedAccountTransfer(
        _ input: ProtectedTransferInput, using body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void
    ) throws
}

struct AccountTransferInspection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let input: ProtectedTransferInput
    let format: AccountTransferFormat
    let digest: ByStoreDomain.SHA256Digest
    let byteCount: UInt64
    let email: AccountEmailLocator
    let contents: AccountTransferContents

    static func inspect(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        source: any ProtectedAccountTransferSourceAccess, clock: any MonotonicClock
    ) throws -> AccountTransferInspection {
        try input.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        let limit = BSTXCodec.Kind.account.maximumCiphertextBytes
        let maximum = format == .bstxV1 ? limit + BSTXCodec.headerBytes + BSTXCodec.tagBytes : limit
        let context = BSTXCodec.Context(operation: input.operation, scope: input.scope, deadline: input.deadline, clock: clock)
        var result: AccountTransferInspection?
        try source.withProtectedAccountTransfer(input) { container, passphrase in
            guard result == nil, (1...maximum).contains(container.count),
                  (1...BSTXCodec.maximumPasswordBytes).contains(passphrase.count) else {
                throw AccountRepositoryFailure.make(.invalidInput, operation: input.operation, scope: input.scope)
            }
            let envelope = Data(container)
            var password = Data(passphrase)
            defer { password.resetBytes(in: password.startIndex..<password.endIndex) }
            let email: AccountEmailLocator
            let contents: AccountTransferContents
            switch format {
            case .bstxV1:
                guard case .account(let payload) = try BSTXCodec.openPayload(
                    envelope, expectedKind: .account, passwordUTF8: password, context: context
                ) else { throw AccountRepositoryFailure.make(.invalidInput, operation: input.operation, scope: input.scope) }
                email = payload.email
                contents = .init(includesProviderState: payload.providerState != nil,
                                 includesSigningIdentity: payload.identity != nil, includesCredential: payload.applePassword != nil)
            case .legacySideconf:
                let payload = try BSTXCodec.openLegacyAccount(envelope, passwordUTF8: password, context: context)
                email = payload.email
                contents = .init(includesProviderState: true, includesSigningIdentity: true,
                                 includesCredential: payload.applePassword != nil)
            }
            try input.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
            result = try AccountTransferInspection(input: input, format: format,
                digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: envelope))),
                byteCount: UInt64(envelope.count), email: email, contents: contents)
        }
        guard let result else { throw AccountRepositoryFailure.make(.unavailable, operation: input.operation, scope: input.scope) }
        return result
    }

    var description: String { "AccountTransferInspection(<redacted>)" }
    var debugDescription: String { description }
}

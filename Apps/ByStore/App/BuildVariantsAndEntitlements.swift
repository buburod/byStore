import Foundation

/// Immutable, unsigned product inputs resolved from a processed product plist.
/// This value describes declarations; it is not a signing or grant authority.
public struct BuildVariantsAndEntitlements: Equatable, Sendable {
    public enum ProductRole: String, Equatable, Sendable {
        case application
        case backupHelper = "backup-helper"
        case widget

        /// The product identities declared by the current, separate target xcconfigs.
        public var bundleIdentifier: String {
            switch self {
            case .application: "com.example.bystore.local"
            case .backupHelper: "com.example.bystore.local.helper"
            case .widget: "com.example.bystore.local.widgets"
            }
        }
    }

    public enum Variant: String, Equatable, Sendable {
        case debug
        case release
    }

    public enum DistributionChannel: Equatable, Sendable {
        case unselected
    }

    public enum SignedGrantStatus: Equatable, Sendable {
        case notEstablished
    }

    public enum ValidationError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
        case missingProductRole
        case invalidProductRole
        case missingBundleIdentifier
        case invalidBundleIdentifier
        case bundleIdentifierDoesNotMatchProductRole
        case missingVariant
        case invalidVariant
        case invalidChannelInput
        case unsupportedChannel
        case unauthorizedEntitlementDeclaration

        public var description: String {
            switch self {
            case .missingProductRole: "A product role is required."
            case .invalidProductRole: "The product role is unsupported."
            case .missingBundleIdentifier: "A bundle identifier is required."
            case .invalidBundleIdentifier: "The bundle identifier is invalid."
            case .bundleIdentifierDoesNotMatchProductRole: "The bundle identifier does not match the product role."
            case .missingVariant: "A build variant is required."
            case .invalidVariant: "The build variant is unsupported."
            case .invalidChannelInput: "The channel input is invalid."
            case .unsupportedChannel: "No distribution channel is currently accepted."
            case .unauthorizedEntitlementDeclaration: "The product declares an unapproved entitlement."
            }
        }

        public var errorDescription: String? { description }
    }

    public let productRole: ProductRole
    public let bundleIdentifier: String
    public let variant: Variant
    public let distributionChannel: DistributionChannel
    public let declaredEntitlementKeys: [String]
    public let signedGrantStatus: SignedGrantStatus

    private init(
        productRole: ProductRole,
        bundleIdentifier: String,
        variant: Variant,
        declaredEntitlementKeys: [String]
    ) {
        self.productRole = productRole
        self.bundleIdentifier = bundleIdentifier
        self.variant = variant
        distributionChannel = .unselected
        self.declaredEntitlementKeys = declaredEntitlementKeys
        signedGrantStatus = .notEstablished
    }

    /// Resolves immutable product inputs without granting signing or runtime authority.
    /// Any configured non-empty channel is rejected until a separate accepted identity decision exists.
    public static func resolve(
        infoDictionary: [String: Any],
        channelInput: String? = nil,
        entitlementKeys: [String] = []
    ) throws -> Self {
        guard let roleValue = infoDictionary["ByStoreProductRole"] as? String else {
            throw ValidationError.missingProductRole
        }
        guard let role = ProductRole(rawValue: roleValue) else {
            throw ValidationError.invalidProductRole
        }

        guard let bundleIdentifier = infoDictionary["CFBundleIdentifier"] as? String else {
            throw ValidationError.missingBundleIdentifier
        }
        guard Self.isValidBundleIdentifier(bundleIdentifier) else {
            throw ValidationError.invalidBundleIdentifier
        }
        guard bundleIdentifier == role.bundleIdentifier else {
            throw ValidationError.bundleIdentifierDoesNotMatchProductRole
        }

        guard let variantValue = infoDictionary["ByStoreBuildVariant"] as? String else {
            throw ValidationError.missingVariant
        }
        guard let variant = Variant(rawValue: variantValue) else {
            throw ValidationError.invalidVariant
        }

        let plistChannel: String?
        if let rawChannel = infoDictionary["ByStoreBuildChannel"] {
            guard let stringChannel = rawChannel as? String else {
                throw ValidationError.invalidChannelInput
            }
            plistChannel = stringChannel
        } else {
            plistChannel = nil
        }

        if let channelInput, !channelInput.isEmpty {
            throw ValidationError.unsupportedChannel
        }
        if let plistChannel, !plistChannel.isEmpty {
            throw ValidationError.unsupportedChannel
        }
        guard entitlementKeys.isEmpty else {
            throw ValidationError.unauthorizedEntitlementDeclaration
        }

        return Self(
            productRole: role,
            bundleIdentifier: bundleIdentifier,
            variant: variant,
            declaredEntitlementKeys: [],
        )
    }

    private static func isValidBundleIdentifier(_ value: String) -> Bool {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2 else { return false }
        return components.allSatisfy { component in
            !component.isEmpty && component.unicodeScalars.allSatisfy { scalar in
                CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
                    .contains(scalar)
            }
        }
    }
}

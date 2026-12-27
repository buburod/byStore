import Foundation

extension M08PropertyListOverride {
    /// These keys change target identity, executable selection, platform or signing metadata.
    /// Their owning plan must handle them independently of a generic property-list editor.
    var hasReservedCustomizationKeys: Bool {
        values.keys.contains { key in
            let name = key.lowercased()
            return Self.reservedCustomizationKeys.contains(name)
                || name.hasPrefix("com.apple.developer.") || name.hasPrefix("com.apple.security.")
        }
    }

    private static let reservedCustomizationKeys: Set<String> = [
        "cfbundleidentifier", "cfbundleexecutable", "cfbundlepackagetype", "cfbundlesupportedplatforms",
        "dtplatformname", "application-identifier", "keychain-access-groups", "get-task-allow",
        "entitlements", "provisioningprofile"
    ]

    /// Encode the typed values for the artifact adapter. The existing override initializer
    /// already enforces structural and semantic bounds before this conversion.
    @_spi(BoundedInput)
    public func serializedCustomizationValues() throws -> Data {
        guard !hasReservedCustomizationKeys else { throw ArtifactContractFailure.invalid() }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(values.mapValues(EncodedCustomizationValue.init))
        guard UInt64(data.count) <= M08Settings.maximumPropertyListSerializedBytes else {
            throw ArtifactContractFailure.invalid()
        }
        return data
    }
}

private struct EncodedCustomizationValue: Encodable {
    let value: M08PropertyListValue

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case .string(let item): try container.encode(item)
        case .boolean(let item): try container.encode(item)
        case .integer(let item): try container.encode(item)
        case .real(let item): try container.encode(item)
        case .date(let item): try container.encode(item)
        case .data(let item): try container.encode(item)
        case .array(let items): try container.encode(items.map(Self.init))
        case .dictionary(let items): try container.encode(items.mapValues(Self.init))
        }
    }
}

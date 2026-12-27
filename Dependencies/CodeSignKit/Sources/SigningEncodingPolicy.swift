import Foundation

public enum SigningEncodingError: Error, Equatable, Sendable {
    case invalidValue
    case exceedsBudget
    case duplicateTarget
    case duplicateEntitlement
    case approvalMismatch
}

/// The value subset crossing the frozen M07 entitlement contract.
public enum SigningEntitlementValue: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case boolean(Bool)
    case integer(Int64)
    case string(String)
    case strings([String])

    public var description: String { "SigningEntitlementValue(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SigningEntitlement: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: String
    public let value: SigningEntitlementValue

    public init(key: String, value: SigningEntitlementValue) {
        self.key = key
        self.value = value
    }

    public var description: String { "SigningEntitlement(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SigningEncodingTarget: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let path: String
    public let bundleIdentifier: String
    public let teamIdentifier: String
    public let entitlements: [SigningEntitlement]

    public init(path: String, bundleIdentifier: String, teamIdentifier: String, entitlements: [SigningEntitlement]) {
        self.path = path
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.entitlements = entitlements
    }

    public var description: String { "SigningEncodingTarget(<redacted>)" }
    public var debugDescription: String { description }
}

public struct EncodedSigningTarget: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let path: String
    public let xmlEntitlements: Data
    public let derEntitlements: Data
    public let requirements: Data

    fileprivate init(path: String, xmlEntitlements: Data, derEntitlements: Data, requirements: Data) {
        self.path = path
        self.xmlEntitlements = xmlEntitlements
        self.derEntitlements = derEntitlements
        self.requirements = requirements
    }

    public var description: String { "EncodedSigningTarget(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SigningEncodingPolicy {
    /// The caller supplies M07's exact approved targets, already validated against current
    /// profiles and the frozen signing plan. This comparison checks the binding at the encoding
    /// boundary. It neither validates certificates nor grants any requested entitlement.
    public static func encode(
        requested: [SigningEncodingTarget], approved: [SigningEncodingTarget],
        checkpoint: () throws -> Void = {}
    ) throws -> [EncodedSigningTarget] {
        try checkMachO(checkpoint)
        // M07 caps a plan at 65 targets; both sides of the comparison have the same limits.
        guard requested.count <= 65, approved.count <= 65 else { throw SigningEncodingError.exceedsBudget }
        guard !requested.isEmpty, requested.count == approved.count else { throw SigningEncodingError.approvalMismatch }
        let requests = try index(requested, checkpoint: checkpoint)
        let approvals = try index(approved, checkpoint: checkpoint)
        guard requests.keys == approvals.keys else { throw SigningEncodingError.approvalMismatch }
        var result: [EncodedSigningTarget] = []
        for path in approvals.keys.sorted() {
            try checkMachO(checkpoint)
            guard let request = requests[path], let approval = approvals[path], request == approval else {
                throw SigningEncodingError.approvalMismatch
            }
            result.append(try approval.encode(path: path, checkpoint: checkpoint))
        }
        try checkMachO(checkpoint)
        return result
    }

    private static func index(
        _ targets: [SigningEncodingTarget], checkpoint: () throws -> Void
    ) throws -> [String: CanonicalTarget] {
        var index: [String: CanonicalTarget] = [:]
        for target in targets {
            try checkMachO(checkpoint)
            // These are M07's path labels, never filesystem paths used by this encoder.
            guard (1...512).contains(target.path.utf8.count),
                  !target.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  (1...255).contains(target.bundleIdentifier.utf8.count),
                  validBundleID(target.bundleIdentifier),
                  (1...128).contains(target.teamIdentifier.utf8.count),
                  target.teamIdentifier.utf8.allSatisfy({ identifierByte($0) || $0 == 46 || $0 == 58 }) else {
                throw SigningEncodingError.invalidValue
            }
            guard index[target.path] == nil else { throw SigningEncodingError.duplicateTarget }
            guard target.entitlements.count <= 128 else { throw SigningEncodingError.exceedsBudget }
            var entries: [String: SigningEntitlementValue] = [:]
            var left = 65_536
            for entry in target.entitlements {
                try checkMachO(checkpoint)
                let keyBytes = entry.key.utf8
                guard (1...255).contains(keyBytes.count),
                      keyBytes.allSatisfy({ identifierByte($0) || $0 == 46 }) else {
                    throw SigningEncodingError.invalidValue
                }
                guard entries[entry.key] == nil else { throw SigningEncodingError.duplicateEntitlement }
                try consume(keyBytes.count, remaining: &left)
                try entry.value.measure(remaining: &left)
                entries[entry.key] = entry.value
            }
            index[target.path] = CanonicalTarget(bundleIdentifier: target.bundleIdentifier,
                                                teamIdentifier: target.teamIdentifier, entitlements: entries)
        }
        return index
    }
}

private struct CanonicalTarget: Equatable {
    let bundleIdentifier: String
    let teamIdentifier: String
    let entitlements: [String: SigningEntitlementValue]

    func encode(path: String, checkpoint: () throws -> Void) throws -> EncodedSigningTarget {
        var derPairs = Data()
        var plist: [String: Any] = [:]
        for key in entitlements.keys.sorted() {
            try checkMachO(checkpoint)
            guard let value = entitlements[key] else { throw SigningEncodingError.invalidValue }
            derPairs.append(tlv(0x30, tlv(0x0c, Data(key.utf8)) + value.der))
            plist[key] = value.plistValue
        }
        // The iOS 15+ entitlement representation uses application tag 16, version 1 and
        // a context-specific dictionary. The universal primitives obey X.690 DER.
        let der = tlv(0x70, derInteger(1) + tlv(0xb0, derPairs))
        let xml: Data
        do {
            xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        } catch {
            throw SigningEncodingError.invalidValue
        }
        return EncodedSigningTarget(path: path, xmlEntitlements: xml, derEntitlements: der,
                                    requirements: designatedRequirement(bundleIdentifier, team: teamIdentifier))
    }
}

private extension SigningEntitlementValue {
    func measure(remaining: inout Int) throws {
        switch self {
        case .boolean: try consume(1, remaining: &remaining)
        case .integer: try consume(8, remaining: &remaining)
        case .string(let value): try measureText(value, limit: 4_096, remaining: &remaining)
        case .strings(let list):
            guard list.count <= 256 else { throw SigningEncodingError.exceedsBudget }
            for value in list { try measureText(value, limit: 1_024, remaining: &remaining) }
        }
    }

    var der: Data {
        switch self {
        case .boolean(let value): tlv(0x01, Data([value ? 0xff : 0x00]))
        case .integer(let value): derInteger(value)
        case .string(let value): tlv(0x0c, Data(value.utf8))
        case .strings(let values):
            tlv(0x30, values.reduce(into: Data()) { $0.append(tlv(0x0c, Data($1.utf8))) })
        }
    }

    var plistValue: Any {
        switch self {
        case .boolean(let value): value
        case .integer(let value): value
        case .string(let value): value
        case .strings(let values): values
        }
    }
}

private func measureText(_ text: String, limit: Int, remaining: inout Int) throws {
    let count = text.utf8.count
    guard count <= limit else { throw SigningEncodingError.exceedsBudget }
    guard count > 0, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
        throw SigningEncodingError.invalidValue
    }
    try consume(count, remaining: &remaining)
}

private func consume(_ count: Int, remaining: inout Int) throws {
    guard count <= remaining else { throw SigningEncodingError.exceedsBudget }
    remaining -= count
}

private func validBundleID(_ value: String) -> Bool {
    let components = value.split(separator: ".", omittingEmptySubsequences: false)
    return components.count >= 2 && components.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy(identifierByte) }
}

private func identifierByte(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
}

private func derInteger(_ value: Int64) -> Data {
    var bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
    while bytes.count > 1 {
        let redundantPositive = bytes[0] == 0 && bytes[1] & 0x80 == 0
        let redundantNegative = bytes[0] == 0xff && bytes[1] & 0x80 != 0
        if !redundantPositive && !redundantNegative { break }
        bytes.removeFirst()
    }
    return tlv(0x02, Data(bytes))
}

private func tlv(_ tag: UInt8, _ content: Data) -> Data {
    var value = Data([tag])
    if content.count < 128 {
        value.append(UInt8(content.count))
    } else {
        var length = content.count
        var octets: [UInt8] = []
        while length > 0 {
            octets.append(UInt8(truncatingIfNeeded: length))
            length >>= 8
        }
        value.append(0x80 | UInt8(octets.count))
        value.append(contentsOf: octets.reversed())
    }
    value.append(content)
    return value
}

private func designatedRequirement(_ identifier: String, team: String) -> Data {
    func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    func counted(_ value: String) -> Data {
        let bytes = Data(value.utf8)
        return word(UInt32(bytes.count)) + bytes + Data(count: (4 - bytes.count % 4) % 4)
    }
    let identityAndAnchor = word(6) + word(2) + counted(identifier) + word(15)
    // The certificate field is on the leaf. The match operator is equality and carries a value.
    let leafTeam = word(11) + word(0) + counted("subject.OU") + word(1) + counted(team)
    let expression = word(6) + identityAndAnchor + leafTeam
    let requirement = word(0xfade_0c00) + word(UInt32(12 + expression.count)) + word(1) + expression
    // Type 3 is the designated requirement and type 1 is the host requirement.
    return word(0xfade_0c01) + word(UInt32(20 + requirement.count)) + word(1) + word(3) + word(20) + requirement
}

import ByStoreDomain
import CoreFoundation
import Foundation

enum SignedPolicyAssertions {
    static func verifyEntitlements(
        xml: Data?, der: Data?, expected: ProvisioningEntitlements
    ) throws -> Bool {
        if xml == nil && der == nil { return expected.entries.isEmpty }
        let limit = ProvisioningEntitlements.maximumEncodedBytes
        guard let xml, let der, xml.count > 8, der.count > 8, xml.count <= limit * 4, der.count <= limit * 2,
              try SignatureBytes(xml).word(0) == 0xfade7171, try SignatureBytes(der).word(0) == 0xfade7172 else {
            return false
        }
        let entries = Dictionary(uniqueKeysWithValues: expected.entries.map { ($0.key, $0.value) })
        let plist = entries.mapValues { value -> Any in
            switch value {
            case .boolean(let flag): flag
            case .integer(let number): number
            case .string(let text): text
            case .strings(let list): list
            }
        }
        // The authorized output has one canonical property list. Exact comparison also
        // rejects duplicate XML dictionary keys and discrepancies between the two forms.
        let canonical = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        guard xml.dropFirst(8).elementsEqual(canonical) else { return false }
        return try readDER(der, expectedKeys: Set(entries.keys)) == entries
    }

    /// The decoded values describe the declared input. They supply no signature authority.
    static func readDEREntitlements(_ der: Data) throws -> ProvisioningEntitlements {
        guard der.count > 8, der.count <= ProvisioningEntitlements.maximumEncodedBytes * 2,
              try SignatureBytes(der).word(0) == 0xfade7172,
              let values = try readDER(der, expectedKeys: nil) else { throw SignedOutputError.malformed }
        return try ProvisioningEntitlements(entries: values.map { try ProvisioningEntitlement(key: $0, value: $1) })
    }

    private static func readDER(_ der: Data, expectedKeys: Set<String>?) throws -> [String: ProvisioningEntitlementValue]? {
        var top = EntitlementTLV(Data(der.dropFirst(8)))
        var envelope = EntitlementTLV(try top.item(0x70))
        guard top.isAtEnd, try envelope.integer() == 1 else { return nil }
        var dictionary = EntitlementTLV(try envelope.item(0xb0))
        guard envelope.isAtEnd else { return nil }
        var observed: [String: ProvisioningEntitlementValue] = [:]
        var previous: String?
        while !dictionary.isAtEnd {
            var pair = EntitlementTLV(try dictionary.item(0x30))
            let key = try pair.string()
            guard observed.count < ProvisioningEntitlements.maximumEntries,
                  previous.map({ $0 < key }) ?? true, expectedKeys?.contains(key) ?? true else { return nil }
            observed[key] = try pair.value()
            guard pair.isAtEnd else { return nil }
            previous = key
        }
        return observed
    }

    /// The supported designated requirement is the exact M07 identity, generic
    /// Apple issuer rule and the team field of the signing leaf.
    static func verifyRequirement(_ data: Data?, identifier: String, team: String) throws -> Bool {
        guard let data, data.count <= 4_096 else { return false }
        let input = try SignatureBytes(data)
        guard try input.word(0) == 0xfade0c01, try input.integer(4) == input.count,
              try input.word(8) == 1, try input.word(12) == 3, try input.word(16) == 20,
              try input.word(20) == 0xfade0c00, try input.integer(24) == input.count - 20,
              try input.word(28) == 1, try input.word(32) == 6, try input.word(36) == 6,
              try input.word(40) == 2 else { return false }
        var cursor = 44
        guard try countedString(input, cursor: &cursor) == identifier,
              try input.word(cursor) == 15, try input.word(cursor + 4) == 11, try input.word(cursor + 8) == 0 else {
            return false
        }
        cursor += 12
        guard try countedString(input, cursor: &cursor) == "subject.OU", try input.word(cursor) == 1 else {
            return false
        }
        cursor += 4
        return try countedString(input, cursor: &cursor) == team && cursor == input.count
    }

    private static func countedString(_ input: SignatureBytes, cursor: inout Int) throws -> String {
        let length = try input.integer(cursor)
        cursor += 4
        guard (1...255).contains(length) else { throw SignedOutputError.malformed }
        let raw = try input.data(input.boundedRange(cursor, length))
        cursor += length
        let padding = (4 - length % 4) % 4
        guard try input.data(input.boundedRange(cursor, padding)).allSatisfy({ $0 == 0 }),
              let string = String(data: raw, encoding: .utf8) else { throw SignedOutputError.malformed }
        cursor += padding
        return string
    }
}

private struct EntitlementTLV {
    private let input: Data
    private var cursor = 0

    init(_ input: Data) { self.input = input }

    var isAtEnd: Bool { cursor == input.count }

    mutating func item(_ tag: UInt8) throws -> Data {
        guard try byte() == tag else { throw SignedOutputError.malformed }
        let first = try byte()
        var length = Int(first)
        if first >= 128 {
            let count = Int(first & 0x7f)
            guard (1...4).contains(count) else { throw SignedOutputError.malformed }
            let initial = try byte()
            guard initial != 0 else { throw SignedOutputError.malformed }
            length = Int(initial)
            for _ in 1..<count { length = (length << 8) | Int(try byte()) }
            guard length >= 128 else { throw SignedOutputError.malformed }
        }
        guard length <= input.count - cursor else { throw SignedOutputError.malformed }
        let content = input.subdata(in: cursor..<(cursor + length))
        cursor += length
        return content
    }

    private mutating func byte() throws -> UInt8 {
        guard cursor < input.count else { throw SignedOutputError.malformed }
        defer { cursor += 1 }
        return input[cursor]
    }

    mutating func integer() throws -> Int64 {
        let number = try item(0x02)
        guard let first = number.first, number.count <= 8 else { throw SignedOutputError.malformed }
        if number.count > 1 {
            guard first != 0 || (number[1] & 0x80) != 0,
                  first != 0xff || (number[1] & 0x80) == 0 else { throw SignedOutputError.malformed }
        }
        let initial: UInt64 = first & 0x80 == 0 ? 0 : .max
        return Int64(bitPattern: number.reduce(initial) { ($0 << 8) | UInt64($1) })
    }

    mutating func string() throws -> String {
        let content = try item(0x0c)
        guard (1...4_096).contains(content.count), let value = String(data: content, encoding: .utf8) else {
            throw SignedOutputError.malformed
        }
        return value
    }

    mutating func value() throws -> ProvisioningEntitlementValue {
        guard cursor < input.count else { throw SignedOutputError.malformed }
        switch input[cursor] {
        case 0x01:
            let flag = try item(0x01)
            if flag == Data([0xff]) { return .boolean(true) }
            if flag == Data([0x00]) { return .boolean(false) }
            throw SignedOutputError.malformed
        case 0x02: return .integer(try integer())
        case 0x0c: return .string(try string())
        case 0x30:
            var entries = EntitlementTLV(try item(0x30))
            var values: [String] = []
            while !entries.isAtEnd {
                guard values.count < 256 else { throw SignedOutputError.malformed }
                values.append(try entries.string())
            }
            return .strings(values)
        default: throw SignedOutputError.malformed
        }
    }
}

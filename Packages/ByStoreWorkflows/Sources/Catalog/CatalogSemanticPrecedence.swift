import Foundation
import SemanticVersion

/// SemanticVersion supplies normal parsing and precedence. The adapter covers valid unsigned
/// numeric identifiers outside Int's range and signed-looking alphanumeric prerelease labels.
struct CatalogSemanticVersion {
    private let parsed: SemanticVersion
    private let wideCore: [CatalogReleaseNumber]?
    private let requiresExactPrereleaseOrder: Bool

    init?(_ version: String) {
        guard version.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        if let value = SemanticVersion(version) {
            parsed = value
            wideCore = nil
        } else {
            let suffixStart = version.firstIndex { $0 == "-" || $0 == "+" } ?? version.endIndex
            let core = version[..<suffixStart]
            let components = (core.hasPrefix("v") ? core.dropFirst() : core)
                .split(separator: ".", omittingEmptySubsequences: false)
            let numbers = components.compactMap(CatalogReleaseNumber.init)
            guard components.count == 3, numbers.count == 3,
                  components.allSatisfy({ $0.count == 1 || $0.first != "0" }),
                  components.contains(where: { Int($0) == nil }),
                  let value = SemanticVersion("0.0.0" + version[suffixStart...]) else { return nil }
            parsed = value
            wideCore = numbers
        }
        requiresExactPrereleaseOrder = parsed.preRelease.split(separator: ".").contains { part in
            (CatalogReleaseNumber(part) == nil) != (Int(part) == nil)
        }
    }

    func compare(to other: Self) -> ComparisonResult {
        if wideCore == nil, other.wideCore == nil,
           !requiresExactPrereleaseOrder, !other.requiresExactPrereleaseOrder {
            return parsed < other.parsed ? .orderedAscending
                : other.parsed < parsed ? .orderedDescending : .orderedSame
        }

        let leftCore = wideCore ?? [parsed.major, parsed.minor, parsed.patch].map(CatalogReleaseNumber.init)
        let rightCore = other.wideCore ?? [other.parsed.major, other.parsed.minor, other.parsed.patch].map(CatalogReleaseNumber.init)
        let coreOrder = catalogComponentOrder(leftCore, rightCore)
        guard coreOrder == .orderedSame else { return coreOrder }
        if parsed.isStable != other.parsed.isStable { return parsed.isStable ? .orderedDescending : .orderedAscending }

        let left = parsed.preRelease.split(separator: ".")
        let right = other.parsed.preRelease.split(separator: ".")
        for (lhs, rhs) in zip(left, right) where lhs != rhs {
            switch (CatalogReleaseNumber(lhs), CatalogReleaseNumber(rhs)) {
            case let (a?, b?):
                return a < b ? .orderedAscending : b < a ? .orderedDescending : .orderedSame
            case (_?, nil): return .orderedAscending
            case (nil, _?): return .orderedDescending
            case (nil, nil): return lhs.utf8.lexicographicallyPrecedes(rhs.utf8) ? .orderedAscending : .orderedDescending
            }
        }
        return left.count < right.count ? .orderedAscending : left.count > right.count ? .orderedDescending : .orderedSame
    }
}

struct CatalogReleaseNumber: Comparable {
    private let digits: String

    init?(_ value: Substring) {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let significant = value.drop(while: { $0 == "0" })
        digits = significant.isEmpty ? "0" : String(significant)
    }

    init(_ value: Int) { digits = String(value) }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.digits.count != rhs.digits.count ? lhs.digits.count < rhs.digits.count : lhs.digits < rhs.digits
    }

    static func buildComponents(_ value: String) -> [Self]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let components = parts.compactMap(Self.init)
        return !parts.isEmpty && components.count == parts.count ? components : nil
    }
}

func catalogComponentOrder(_ lhs: [CatalogReleaseNumber], _ rhs: [CatalogReleaseNumber]) -> ComparisonResult {
    lhs.lexicographicallyPrecedes(rhs) ? .orderedAscending
        : rhs.lexicographicallyPrecedes(lhs) ? .orderedDescending : .orderedSame
}

import Foundation
import ByStoreDomain

/// The two editors use textual XML plists. Decode into the owner's value types while checking
/// duplicate keys and structural bounds, before Foundation could collapse them into a dictionary.
enum BundleEditorDocument {
    static func propertyList(_ text: String, target: BundleTarget) throws -> BundleEditorChange {
        let values = try parse(text, maximumBytes: M08Settings.maximumPropertyListSerializedBytes * 6)
        return .propertyList(try M08PropertyListOverride(bundleIdentifier: target.originalBundleID, values: values))
    }

    static func entitlements(_ text: String, target: BundleTarget) throws -> BundleEditorChange {
        let values = try parse(text, maximumBytes: UInt64(ProvisioningEntitlements.maximumEncodedBytes) * 6)
        guard values.count <= ProvisioningEntitlements.maximumEntries else { throw InstalledPresentationIssue.invalid }
        let entries = try values.sorted { $0.key < $1.key }.map { key, value in
            let entitlement: ProvisioningEntitlementValue
            switch value {
            case .string(let item): entitlement = .string(item)
            case .integer(let item): entitlement = .integer(item)
            case .boolean(let item): entitlement = .boolean(item)
            case .array(let array):
                entitlement = .strings(try array.map {
                    guard case .string(let item) = $0 else { throw InstalledPresentationIssue.invalid }
                    return item
                })
            default: throw InstalledPresentationIssue.invalid
            }
            return try ProvisioningEntitlement(key: key, value: entitlement)
        }
        let entitlements = try ProvisioningEntitlements(entries: entries)
        return .entitlements(try M07EntitlementOverride(bundleIdentifier: target.effectiveBundleID,
                                                       requestedEntitlements: entitlements))
    }

    static func propertyListText(_ values: [String: M08PropertyListValue]) throws -> String {
        try text(for: values, maximumBytes: M08Settings.maximumPropertyListSerializedBytes * 6)
    }

    static func entitlementsText(_ entries: [ProvisioningEntitlement]) throws -> String {
        let values = Dictionary(uniqueKeysWithValues: entries.map { entry in
            let value: M08PropertyListValue
            switch entry.value {
            case .string(let item): value = .string(item)
            case .integer(let item): value = .integer(item)
            case .boolean(let item): value = .boolean(item)
            case .strings(let array): value = .array(array.map(M08PropertyListValue.string))
            }
            return (entry.key, value)
        })
        return try text(for: values, maximumBytes: UInt64(ProvisioningEntitlements.maximumEncodedBytes) * 6)
    }

    private static func text(for values: [String: M08PropertyListValue], maximumBytes: UInt64) throws -> String {
        var document = "<plist version=\"1.0\">"
        try render(.dictionary(values), into: &document)
        document += "\n</plist>"
        // For binary-plist values XML cannot represent, keep the saved override intact.
        guard try parse(document, maximumBytes: maximumBytes) == values else { throw InstalledPresentationIssue.invalid }
        return document
    }

    private static func render(_ value: M08PropertyListValue, into document: inout String, depth: Int = 0) throws {
        let indent = String(repeating: "  ", count: depth + 1)
        document += "\n" + indent
        switch value {
        case .string(let item): document += "<string>\(escaped(item))</string>"
        case .boolean(let item): document += item ? "<true/>" : "<false/>"
        case .integer(let item): document += "<integer>\(item)</integer>"
        case .real(let item): document += "<real>\(item)</real>"
        case .date(let item): document += "<date>\(try editorDate(item))</date>"
        case .data(let item): document += "<data>\(item.base64EncodedString())</data>"
        case .array(let items):
            document += "<array>"
            for item in items { try render(item, into: &document, depth: depth + 1) }
            document += "\n" + indent + "</array>"
        case .dictionary(let items):
            document += "<dict>"
            for (key, item) in items.sorted(by: { $0.key < $1.key }) {
                document += "\n" + indent + "  <key>" + escaped(key) + "</key>"
                try render(item, into: &document, depth: depth + 1)
            }
            document += "\n" + indent + "</dict>"
        }
    }

    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\r", with: "&#13;")
    }

    private static func editorDate(_ value: Date) throws -> String {
        let seconds = value.timeIntervalSinceReferenceDate
        guard seconds.isFinite, abs(seconds) < 315_537_897_600 else { throw InstalledPresentationIssue.invalid }
        let whole = floor(seconds)
        let timestamp = ISO8601DateFormatter().string(from: Date(timeIntervalSinceReferenceDate: whole))
        if seconds == whole { return timestamp }
        // Format the fractional part separately so whole-second formatting never rounds it away.
        let fraction = String(format: "%.17f", locale: Locale(identifier: "en_US_POSIX"), seconds - whole)
        guard fraction.hasPrefix("0.") else { throw InstalledPresentationIssue.invalid }
        return timestamp.dropLast() + fraction.dropFirst() + "Z"
    }

    private static func parse(_ text: String, maximumBytes: UInt64) throws -> [String: M08PropertyListValue] {
        guard UInt64(text.utf8.count) <= maximumBytes, !text.contains("<!") else {
            throw InstalledPresentationIssue.invalid
        }
        let decoder = BundleEditorPlistParser()
        let parser = XMLParser(data: Data(text.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = decoder
        guard parser.parse(), !decoder.invalid, decoder.stack.isEmpty,
              let values = decoder.dictionary else { throw InstalledPresentationIssue.invalid }
        return values
    }
}

private final class BundleEditorPlistParser: NSObject, XMLParserDelegate {
    private enum Element: String {
        case plist, dict, array, key, string, integer, real, date, data
        case trueValue = "true"
        case falseValue = "false"
    }

    fileprivate struct Frame {
        fileprivate let kind: String
        var text = ""
        var key: String?
        var values: [String: M08PropertyListValue] = [:]
        var items: [M08PropertyListValue] = []
    }

    private(set) var stack: [Frame] = []
    private(set) var dictionary: [String: M08PropertyListValue]?
    private(set) var invalid = false
    private var nodes: UInt64 = 0

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        nodes += 1
        guard dictionary == nil, Element(rawValue: name) != nil,
              nodes <= ArchivePolicy.maximumEntries + 1,
              stack.count <= M08Settings.maximumPropertyListNestingDepth,
              attributes.isEmpty || (name == "plist" && attributes == ["version": "1.0"]),
              accepts(name, in: stack.last) else {
            reject(parser)
            return
        }
        stack.append(Frame(kind: name))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !stack.isEmpty else {
            if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reject(parser) }
            return
        }
        stack[stack.count - 1].text.append(string)
    }

    func parser(_ parser: XMLParser, foundIgnorableWhitespace whitespace: String) {
        self.parser(parser, foundCharacters: whitespace)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let frame = stack.popLast(), frame.kind == name else { reject(parser); return }
        if name == "plist" {
            guard isBlank(frame.text), frame.items.count == 1, case .dictionary(let result) = frame.items.first
            else { reject(parser); return }
            dictionary = result
            return
        }
        guard var parent = stack.popLast() else { reject(parser); return }
        if name == "key" {
            guard !frame.text.isEmpty, parent.key == nil, parent.values[frame.text] == nil else {
                reject(parser)
                return
            }
            parent.key = frame.text
        } else {
            guard let value = value(from: frame) else { reject(parser); return }
            if parent.kind == "dict" {
                guard let key = parent.key else { reject(parser); return }
                parent.values[key] = value
                parent.key = nil
            } else {
                parent.items.append(value)
            }
        }
        stack.append(parent)
    }

    private func accepts(_ name: String, in parent: Frame?) -> Bool {
        guard let parent else { return name == "plist" }
        if name == "plist" { return false }
        switch parent.kind {
        case "plist": return parent.items.isEmpty && name == "dict"
        case "dict": return (parent.key == nil) == (name == "key")
        case "array": return name != "key"
        default: return false
        }
    }

    private func value(from frame: Frame) -> M08PropertyListValue? {
        let scalar = frame.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Element(rawValue: frame.kind) {
        case .dict: return frame.key == nil && scalar.isEmpty ? .dictionary(frame.values) : nil
        case .array: return scalar.isEmpty ? .array(frame.items) : nil
        case .string: return .string(frame.text)
        case .trueValue: return scalar.isEmpty ? .boolean(true) : nil
        case .falseValue: return scalar.isEmpty ? .boolean(false) : nil
        case .integer: return Int64(scalar).map(M08PropertyListValue.integer)
        case .real:
            guard let number = Double(scalar), number.isFinite else { return nil }
            return .real(number)
        case .date: return decodeDate(scalar).map(M08PropertyListValue.date)
        case .data:
            let base64 = scalar.filter { !$0.isWhitespace }
            return Data(base64Encoded: base64).map(M08PropertyListValue.data)
        default: return nil
        }
    }

    private func decodeDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        guard let point = text.firstIndex(of: ".") else { return formatter.date(from: text) }
        guard text.hasSuffix("Z") else { return nil }
        let digits = text[text.index(after: point)..<text.index(before: text.endIndex)]
        guard (1...17).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let whole = formatter.date(from: text[..<point] + "Z"),
              let fractional = Double("0." + digits) else { return nil }
        return Date(timeIntervalSinceReferenceDate: whole.timeIntervalSinceReferenceDate + fractional)
    }

    private func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func reject(_ parser: XMLParser) {
        invalid = true
        parser.abortParsing()
    }
}

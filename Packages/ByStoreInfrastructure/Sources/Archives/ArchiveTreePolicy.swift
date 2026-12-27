import ByStoreDomain
import Darwin
import Foundation

struct CheckedArchiveTree {
    let directories: [String]
    let links: [String: String]

    private struct Node {
        let spelling: String
        let kind: ArchiveMemberKind
        let declared: Bool
    }

    init(members: [CheckedZIPMember], links: [String: String], boundary: String?, policy: ArchivePolicy,
         checkpoint: () throws -> Void) throws {
        var index: [String: Node] = [:]
        for member in members {
            try checkpoint()
            let components = member.path.split(separator: "/")
            var prefix = ""
            for (position, component) in components.enumerated() {
                if !prefix.isEmpty { prefix += "/" }
                prefix += component
                let declared = position == components.count - 1
                let kind = declared ? member.kind : .directory
                let key = Self.key(prefix)
                if let existing = index[key] {
                    guard existing.spelling.utf8.elementsEqual(prefix.utf8),
                          existing.kind == .directory, kind == .directory, !(declared && existing.declared) else {
                        throw ZIPPreflightError.invalidPath
                    }
                    if !declared { continue }
                }
                index[key] = Node(spelling: prefix, kind: kind, declared: declared)
                guard UInt64(index.count) <= policy.entryCount else { throw ZIPPreflightError.exceedsPolicy }
            }
        }
        let boundaryParts = boundary.map(Self.parts) ?? []
        if let boundary {
            guard let node = index[Self.key(boundary)], node.kind == .directory,
                  node.spelling.utf8.elementsEqual(boundary.utf8) else { throw ZIPPreflightError.invalidPath }
        }
        var graph: [String: [String]] = [:]
        for node in index.values {
            try checkpoint()
            let parent = String(node.spelling.split(separator: "/").dropLast().joined(separator: "/"))
            graph[parent, default: []].append(node.spelling)
        }
        for (path, target) in links {
            try checkpoint()
            guard let node = index[Self.key(path)], node.kind == .link,
                  Self.parts(path).starts(with: boundaryParts), !target.isEmpty, !target.hasPrefix("/"),
                  !target.contains("\\"), !target.contains(":"),
                  !target.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ZIPPreflightError.invalidPath
            }
            var visiting = Set([path])
            let resolved = try Self.resolve(target, from: Array(Self.parts(path).dropLast()), boundary: boundaryParts,
                links: links, index: index, visiting: &visiting, policy: policy, checkpoint: checkpoint)
            graph[path, default: []].append(resolved.joined(separator: "/"))
        }
        try Self.checkCycles(graph, checkpoint: checkpoint)
        directories = index.values.filter { $0.kind == .directory }.map(\.spelling).sorted {
            let leftDepth = $0.utf8.filter { $0 == 47 }.count
            let rightDepth = $1.utf8.filter { $0 == 47 }.count
            if leftDepth != rightDepth { return leftDepth < rightDepth }
            return $0.utf8.lexicographicallyPrecedes($1.utf8)
        }
        self.links = links
    }

    private static func resolve(_ target: String, from parent: [String], boundary: [String],
                                links: [String: String], index: [String: Node], visiting: inout Set<String>,
                                policy: ArchivePolicy, checkpoint: () throws -> Void) throws -> [String] {
        var path = parent
        let components = target.split(separator: "/", omittingEmptySubsequences: false)
        for (offset, component) in components.enumerated() {
            try checkpoint()
            if component == "." || (component.isEmpty && offset == components.count - 1) { continue }
            if component == ".." {
                guard path.count > boundary.count else { throw ZIPPreflightError.invalidPath }
                path.removeLast()
                continue
            }
            guard !component.isEmpty, component.utf8.count <= NAME_MAX, path.count < policy.pathDepth else {
                throw ZIPPreflightError.invalidPath
            }
            path.append(String(component))
            let candidate = path.joined(separator: "/")
            guard candidate.utf8.count <= policy.pathUTF8Bytes,
                  let node = index[key(candidate)], node.spelling.utf8.elementsEqual(candidate.utf8) else {
                throw ZIPPreflightError.invalidPath
            }
            if node.kind == .link {
                guard let next = links[candidate], visiting.count < policy.pathDepth, visiting.insert(candidate).inserted else {
                    throw ZIPPreflightError.invalidPath
                }
                let resolved = try resolve(next, from: Array(path.dropLast()), boundary: boundary, links: links,
                                           index: index, visiting: &visiting, policy: policy, checkpoint: checkpoint)
                visiting.remove(candidate)
                path = resolved
            }
            guard offset + 1 == components.count || path.isEmpty
                    || index[key(path.joined(separator: "/"))]?.kind == .directory else {
                throw ZIPPreflightError.invalidPath
            }
        }
        return path
    }

    private static func checkCycles(_ graph: [String: [String]], checkpoint: () throws -> Void) throws {
        var visiting = Set<String>()
        var complete = Set<String>()
        var stack: [(path: String, exiting: Bool)] = [("", false)]
        while let (path, exiting) = stack.popLast() {
            try checkpoint()
            if exiting {
                visiting.remove(path)
                complete.insert(path)
            } else if !complete.contains(path) {
                guard visiting.insert(path).inserted else { throw ZIPPreflightError.invalidPath }
                stack.append((path, true))
                stack.append(contentsOf: (graph[path] ?? []).reversed().map { ($0, false) })
            }
        }
    }

    private static func parts(_ value: String) -> [String] {
        value.split(separator: "/").map(String.init)
    }

    private static func key(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

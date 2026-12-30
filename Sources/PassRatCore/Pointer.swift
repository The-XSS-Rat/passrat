import Foundation

/// Where a secret already is on this Mac, as an agent describes it. PassRat reads the value itself, so the agent
/// doesn't have to see it.
public struct Pointer: Codable, Equatable {
    /// The name the secret gets.
    public let name: String
    public let file: String
    /// The name in the file: `NAME` in lines such as NAME=value or NAME: value, or a path such as `a.b.0.c` in JSON.
    /// Without it the whole file is the value.
    public let key: String?
    /// Text right before the value, such as `Bearer `. The value then ends at a space, a quote or `<`.
    public let after: String?
    public init(name: String, file: String, key: String? = nil, after: String? = nil) { self.name = name; self.file = file; self.key = key; self.after = after }

    /// The agent may hear these: they say nothing about a value.
    public enum Problem: LocalizedError, Equatable {
        case noFile, tooLarge, notText, noKey, twice, notOneValue, offLimits
        public var errorDescription: String? {
            switch self {
            case .noFile: return "There is no such file, or PassRat may not read it."
            case .tooLarge: return "The file is larger than 1 MB."
            case .notText: return "The file isn't plain text."
            case .noKey: return "That key isn't in the file."
            case .twice: return "That key is in the file more than once, with different values."
            case .notOneValue: return "That key holds a list, a group or more than one line."
            case .offLimits: return "PassRat doesn't import its own files."
            }
        }
    }

    /// Reads the value. Nil means there is no usable value at that place. Only the person is told that,
    /// because an agent could otherwise guess a value piece by piece with `after`.
    public func read(folder: String) throws -> String? {
        let path = file.hasPrefix("~/") ? NSHomeDirectory() + file.dropFirst() : file
        let url = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: folder, isDirectory: true)).standardizedFileURL.resolvingSymlinksInPath()
        guard !url.pathComponents.contains(where: { $0.lowercased().hasPrefix("passrat") && url.path.lowercased().contains("/application support/passrat") }) else { throw Problem.offLimits }
        // A pipe or a device could keep PassRat waiting, so only a normal file.
        guard let facts = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), facts.isRegularFile == true else { throw Problem.noFile }
        guard facts.fileSize ?? 0 <= 1_000_000 else { throw Problem.tooLarge }
        guard let data = try? Data(contentsOf: url) else { throw Problem.noFile }
        guard let text = String(data: data, encoding: .utf8) else { throw Problem.notText }
        return try find(in: text)
    }

    func find(in text: String) throws -> String? {
        var value = text
        if let key, !key.isEmpty {
            let start = text.drop { $0.isWhitespace || $0 == "\u{feff}" }.first
            if start == "{" || start == "[", let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                guard let found = Self.walk(object, key.components(separatedBy: ".")[...]) else { throw Problem.noKey }
                switch found {
                case let found as String: value = found
                case let found as NSNumber: value = found.stringValue
                default: throw Problem.notOneValue
                }
            } else { value = try line(key, in: text) }
        }
        if let after, !after.isEmpty {
            let pieces = value.components(separatedBy: after)
            guard pieces.count == 2 else { return nil }
            value = String(pieces[1].prefix { !$0.isWhitespace && !"\"'<`".contains($0) })
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value.utf8.count > 65_536 || value.contains("\0") ? nil : value
    }

    /// A key in JSON can have dots itself, so longer names are tried too.
    private static func walk(_ object: Any, _ parts: ArraySlice<String>) -> Any? {
        if parts.isEmpty { return object }
        if let list = object as? [Any] { return Int(parts.first!).flatMap { list.indices.contains($0) ? walk(list[$0], parts.dropFirst()) : nil } }
        guard let group = object as? [String: Any] else { return nil }
        for count in 1...parts.count {
            if let next = group[parts.prefix(count).joined(separator: ".")], let found = walk(next, parts.dropFirst(count)) { return found }
        }
        return nil
    }

    private func line(_ key: String, in text: String) throws -> String {
        var found: Set<String> = []
        for line in text.components(separatedBy: .newlines) {
            guard let cut = line.firstIndex(where: { $0 == "=" || $0 == ":" }) else { continue }
            var name = line[..<cut].trimmingCharacters(in: .whitespaces)
            for start in ["export ", "- "] where name.hasPrefix(start) { name = String(name.dropFirst(start.count)).trimmingCharacters(in: .whitespaces) }
            guard name.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`*")) == key else { continue }
            var rest = line[line.index(after: cut)...].trimmingCharacters(in: .whitespaces)
            if rest.hasSuffix(",") || rest.hasSuffix(";") { rest.removeLast() }
            guard case .secrets(let read)? = try? Importer.read(Data("X=\(rest)".utf8), csv: false), let value = read.items.first?.value,
                  // In YAML these say that the value is on the lines below.
                  value.range(of: "^[|>][-+0-9]*$", options: .regularExpression) == nil else { throw Problem.notOneValue }
            found.insert(value)
        }
        guard let value = found.first else { throw Problem.noKey }
        guard found.count == 1 else { throw Problem.twice }
        return value
    }
}

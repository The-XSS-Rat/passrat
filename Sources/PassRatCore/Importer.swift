import Foundation

/// Reads files exported by Keysquid. Its command line tool writes one project and environment per file, as
/// .env, JSON, YAML or shell lines. Its password manager exports CSV.
/// Messages name lines and keys, never values.
public enum Importer {
    public enum Problem: LocalizedError, Equatable {
        case tooLarge, notText, encrypted, nothingFound, line(Int), nested(String), noColumns([String])
        public var errorDescription: String? {
            switch self {
            case .tooLarge: return "That file is too large for an export."
            case .notText: return "That file isn't readable text."
            case .encrypted: return "That looks like an encrypted export. Only Keysquid can open it. Export the passwords as CSV instead."
            case .nothingFound: return "No secrets or logins were found in that file."
            case .line(let number): return "Line \(number) isn't in a format PassRat knows, so nothing was read from the file."
            case .nested(let name): return "“\(name)” holds a list or a group instead of one value, so nothing was read from the file."
            case .noColumns(let names): return "The CSV needs columns for the site, username and password. It has: \(names.joined(separator: ", "))."
            }
        }
    }

    public struct Left: Equatable { public let what, why: String }
    public struct Logins: Equatable {
        public var items: [Vault.NewLogin] = []
        public var left: [Left] = []
        /// Columns with something in them that PassRat has no place for, such as notes and one-time codes.
        public var lostColumns: [String] = []
    }
    public struct Secrets: Equatable {
        public var items: [Vault.NewSecret] = []
        public var left: [Left] = []
    }
    public enum Content: Equatable { case logins(Logins), secrets(Secrets) }

    public static func read(_ file: URL) throws -> Content {
        guard let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, size <= 20_000_000 else { throw Problem.tooLarge }
        return try read(Data(contentsOf: file), csv: file.pathExtension.lowercased() == "csv")
    }

    static func read(_ data: Data, csv: Bool) throws -> Content {
        guard var text = String(data: data, encoding: .utf8) else { throw Problem.notText }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if csv { return .logins(try logins(text)) }
        var pairs: [(String, String)] = []
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { throw Problem.line(1) }
            if ["ciphertext", "encrypted", "salt", "kdf", "iv"].contains(where: { object[$0] != nil }) { throw Problem.encrypted }
            for (name, value) in object.sorted(by: { $0.key < $1.key }) {
                switch value {
                case let value as String: pairs.append((name, value))
                case let value as NSNumber: pairs.append((name, CFGetTypeID(value) == CFBooleanGetTypeID() ? (value.boolValue ? "true" : "false") : value.stringValue))
                case is NSNull: pairs.append((name, ""))
                default: throw Problem.nested(name)
                }
            }
        } else { pairs = try lines(text) }
        guard !pairs.isEmpty else { throw Problem.nothingFound }

        var out = Secrets(), last: [String: Int] = [:]
        for (index, pair) in pairs.enumerated() { last[pair.0] = index }
        for (index, (name, value)) in pairs.enumerated() {
            if !Secret.isName(name) { out.left.append(Left(what: name, why: "The name can't be used.")) }
            else if value.isEmpty { out.left.append(Left(what: name, why: "It has no value.")) }
            else if last[name] != index { out.left.append(Left(what: name, why: "It is in the file twice. The last one was used.")) }
            else { out.items.append(Vault.NewSecret(name: name, value: value)) }
        }
        return .secrets(out)
    }

    /// Reads `NAME=value`, `export NAME='value'` and `NAME: "value"`. A quoted value can span lines.
    private static func lines(_ text: String) throws -> [(String, String)] {
        let all = Array(text)
        var at = 0, line = 1, out: [(String, String)] = []
        func skipBlanks() { while at < all.count, all[at] == " " || all[at] == "\t" { at += 1 } }
        func skipLine() { while at < all.count, all[at] != "\n" { at += 1 } }
        while at < all.count {
            skipBlanks()
            guard at < all.count else { break }
            if all[at] == "\n" { at += 1; line += 1; continue }
            if all[at] == "#" { skipLine(); continue }
            let start = line
            var name = ""
            func word() { name = ""; while at < all.count, !" \t\n=:".contains(all[at]) { name.append(all[at]); at += 1 } }
            word()
            if name == "export", at < all.count, all[at] == " " || all[at] == "\t" { skipBlanks(); word() }
            skipBlanks()
            guard !name.isEmpty, at < all.count, all[at] == "=" || all[at] == ":" else { throw Problem.line(start) }
            at += 1
            skipBlanks()
            var value = ""
            if at < all.count, all[at] == "\"" || all[at] == "'" {
                // Shell quoting glues pieces together: 'it'\''s'.
                while at < all.count, !" \t\n".contains(all[at]) {
                    switch all[at] {
                    case "'":
                        at += 1
                        while at < all.count, all[at] != "'" { if all[at] == "\n" { line += 1 }; value.append(all[at]); at += 1 }
                        guard at < all.count else { throw Problem.line(start) }
                        at += 1
                    case "\"":
                        at += 1
                        var raw = ""
                        while at < all.count, all[at] != "\"" {
                            if all[at] == "\\", at + 1 < all.count { raw.append(all[at]); at += 1 }
                            if all[at] == "\n" { line += 1 }
                            raw.append(all[at]); at += 1
                        }
                        guard at < all.count else { throw Problem.line(start) }
                        at += 1
                        value += unescape(raw)
                    case "\\" where at + 1 < all.count: value.append(all[at + 1]); at += 2
                    default: throw Problem.line(start)
                    }
                }
                skipBlanks()
                guard at >= all.count || all[at] == "\n" || all[at] == "#" else { throw Problem.line(start) }
                skipLine()
            } else {
                while at < all.count, all[at] != "\n" {
                    if all[at] == "#", let before = value.last, before == " " || before == "\t" { break }
                    value.append(all[at]); at += 1
                }
                skipLine()
                value = value.trimmingCharacters(in: .whitespaces)
            }
            out.append((name, value))
        }
        return out
    }

    /// Keysquid writes double quotes the way JSON does. Hand-made files can have real line breaks inside.
    private static func unescape(_ raw: String) -> String {
        let one = raw.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t")
        if let text = try? JSONSerialization.jsonObject(with: Data("\"\(one)\"".utf8), options: .fragmentsAllowed) as? String { return text }
        var out = "", rest = Substring(raw)
        while let next = rest.popFirst() {
            guard next == "\\", let after = rest.first, "\\\"n".contains(after) else { out.append(next); continue }
            rest.removeFirst()
            out.append(after == "n" ? "\n" : after)
        }
        return out
    }

    // MARK: Passwords

    private static let siteNames = ["url", "website", "site", "uri", "login_uri", "login url", "web site", "address", "urls", "websites"]
    private static let userNames = ["username", "user name", "login_username", "login", "user", "email", "login name"]
    private static let passwordNames = ["password", "login_password"]
    private static let titleNames = ["name", "title", "item"]
    private static let boring = ["type", "folder", "vault", "favorite", "favourite", "tags", "created", "updated", "created_at", "updated_at", "id", "reprompt", "archived"]

    private static func logins(_ text: String) throws -> Logins {
        var rows = try table(text)
        guard !rows.isEmpty else { throw Problem.nothingFound }
        let header = rows.removeFirst().map { $0.trimmingCharacters(in: .whitespaces) }, names = header.map { $0.lowercased() }
        func column(_ options: [String]) -> Int? { options.lazy.compactMap { names.firstIndex(of: $0) }.first }
        // The names of the columns only: this can be shown.
        let title = column(titleNames)
        guard let site = column(siteNames) ?? title, let user = column(userNames), let password = column(passwordNames) else { throw Problem.noColumns(header.map { String($0.prefix(40)) }) }
        var out = Logins(), lost: Set<Int> = [], seen: [String: Int] = [:]
        for (number, row) in rows.enumerated() where row.contains(where: { !$0.isEmpty }) {
            func cell(_ index: Int?) -> String { index.flatMap { row.indices.contains($0) ? row[$0] : nil } ?? "" }
            let what = cell(title).isEmpty ? "Row \(number + 2)" : String(cell(title).prefix(80))
            guard row.count == header.count else { out.left.append(Left(what: "Row \(number + 2)", why: "It has another number of columns than the first row.")); continue }
            guard !cell(password).isEmpty else { out.left.append(Left(what: what, why: "It has no password.")); continue }
            // An item without an address keeps its name, such as a Wi-Fi network.
            let named = site == title || cell(site).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Origin.named(String(cell(title).prefix(60))) : nil
            let addresses = named != nil ? [] : cell(site).components(separatedBy: CharacterSet(charactersIn: ",\n ")).filter { !$0.isEmpty }
            let origins = addresses.compactMap(Origin.normalize)
            guard let origin = named ?? origins.first else { out.left.append(Left(what: what, why: addresses.isEmpty ? "It has no site and no name." : "Its site isn't an https address.")); continue }
            let username = cell(user).trimmingCharacters(in: .whitespacesAndNewlines)
            guard Vault.isShowable(username) else { out.left.append(Left(what: what, why: "Its username can't be used.")); continue }
            for index in row.indices where ![site, user, password, title].contains(index) && !row[index].isEmpty && !boring.contains(names[index]) { lost.insert(index) }
            let new = Vault.NewLogin(site: origin, username: username, password: cell(password))
            if Set(origins).count > 1 { out.left.append(Left(what: what, why: "It has more than one site. Only \(origin) was used.")) }
            if let index = seen["\(origin) \(username)"] {
                if out.items[index] != new { out.left.append(Left(what: what, why: "The file has another password for the same site and username. The first one was used.")) }
                continue
            }
            seen["\(origin) \(username)"] = out.items.count
            out.items.append(new)
        }
        out.lostColumns = lost.sorted().map { header[$0] }
        guard !out.items.isEmpty || !out.left.isEmpty else { throw Problem.nothingFound }
        return out
    }

    private static func table(_ text: String) throws -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], cell = "", quoted = false, line = 1, start = 1, wasQuoted = false
        var rest = Substring(text)
        while let next = rest.popFirst() {
            if next == "\n" { line += 1 }
            if quoted {
                if next == "\"" { if rest.first == "\"" { rest.removeFirst(); cell.append("\"") } else { quoted = false; wasQuoted = true } } else { cell.append(next) }
            } else if next == "\"" {
                guard cell.isEmpty, !wasQuoted else { throw Problem.line(line) }
                quoted = true; start = line
            } else if next == "," || next == "\n" {
                row.append(cell); cell = ""; wasQuoted = false
                if next == "\n" { rows.append(row); row = [] }
            } else { cell.append(next) }
        }
        guard !quoted else { throw Problem.line(start) }
        if !cell.isEmpty || !row.isEmpty { row.append(cell); rows.append(row) }
        return rows.filter { $0 != [""] }
    }

    /// Guesses the project and environment from a file name such as `backend.prod.env` or `backend-dev.json`.
    public static func guess(from file: URL) -> (project: String, environment: String) {
        let known = ["dev", "development", "test", "staging", "preview", "prod", "production", "local"]
        var parts = file.lastPathComponent.split(whereSeparator: { "._- ".contains($0) }).map(String.init)
        parts.removeAll { ["env", "json", "yaml", "yml", "sh", "txt", "keysquid", "export", "secrets"].contains($0.lowercased()) }
        let environment = parts.last.flatMap { known.contains($0.lowercased()) ? $0.lowercased() : nil }
        if environment != nil { parts.removeLast() }
        return (parts.joined(separator: "-"), environment ?? "dev")
    }
}

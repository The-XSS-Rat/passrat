import Foundation

public enum PassRatError: Error, LocalizedError, Equatable {
    case badSite, badUsername, emptyPassword, vaultDamaged(String), keyMissing, notFound
    case notReady, twoVersions, badCode, noSharedVault, notApproved
    case shortPassphrase, wrongPassphrase, badBackup

    public var errorDescription: String? {
        switch self {
        case .badSite: return "Use a full https address, such as https://example.com."
        case .badUsername: return "The username is too long or has characters that can't be shown."
        case .emptyPassword: return "Type a password first."
        case .vaultDamaged(let why): return "The vault could not be read, so nothing was changed. \(why)"
        case .keyMissing: return "The vault has logins but its key is missing. Restore from a backup."
        case .notFound: return "That login is not in the vault."
        case .notReady: return "This login is waiting for approval on the Mac it was saved on."
        case .twoVersions: return "Some logins have two passwords. Choose which one to keep under Logins… first."
        case .badCode: return "That code is not complete. It has 24 letters and numbers."
        case .noSharedVault: return "No shared vault opens with that code yet. Check the code and the folder. A new vault can take a few minutes to arrive."
        case .notApproved: return "That was not approved, so nothing was shared."
        case .shortPassphrase: return "Use a passphrase of at least 14 characters."
        case .wrongPassphrase: return "Wrong passphrase, or the backup file is damaged."
        case .badBackup: return "That is not a PassRat backup."
        }
    }
}

/// The exact scheme, host and port a password belongs to. A fill needs an exact match:
/// no subdomains, no "looks similar".
public enum Origin {
    public static func normalize(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 2048 else { return nil }
        if !text.contains("://") { text = "https://" + text }
        return parse(text)
    }

    /// Strict version for addresses reported by a browser: never guesses a scheme.
    public static func ofPage(_ url: String) -> String? { parse(url) }

    private static func parse(_ text: String) -> String? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              var host = url.host(percentEncoded: true)?.lowercased(),
              url.user == nil, url.password == nil else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard !host.isEmpty, host.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let local = host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        guard let port = url.port, port != (scheme == "https" ? 443 : 80) else { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host):\(port)"
    }
}

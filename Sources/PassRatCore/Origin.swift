import Foundation

public enum PassRatError: Error, LocalizedError, Equatable {
    case badSite, badUsername, emptyPassword, vaultDamaged(String), keyMissing, notFound
    case notReady, twoVersions, notPaired, notApproved
    case shortPassphrase, wrongPassphrase, badBackup
    case badProjectName, projectExists, badEnvironment, badSecretName, emptySecret, secretNotFound, badPersonName, badFileName, fileTooLarge, fileNotHere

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
        case .notPaired: return "The other Mac started again. Check the new number, then allow it."
        case .notApproved: return "That was not approved, so nothing was shared."
        case .shortPassphrase: return "Use a passphrase of at least 14 characters."
        case .wrongPassphrase: return "Wrong passphrase, or the backup file is damaged."
        case .badProjectName: return "Give the project a name of at most 60 characters."
        case .projectExists: return "There is already a project with that name."
        case .badFileName: return "PassRat can't use that file name. Rename the file first."
        case .fileTooLarge: return "PassRat keeps files up to 45 MB."
        case .fileNotHere: return "The content of this file hasn't reached this Mac yet."
        case .badPersonName: return "Give this person a name of at most 60 characters."
        case .badEnvironment: return "An environment name can have letters, numbers, dots, dashes and underscores, up to 40."
        case .badSecretName: return "A secret's name starts with a letter or underscore. Letters, numbers, dots, dashes and underscores can follow."
        case .emptySecret: return "Type or paste a value first."
        case .secretNotFound: return "That secret is not in the vault."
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

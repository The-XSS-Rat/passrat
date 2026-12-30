import Foundation

public enum PassRatError: Error, LocalizedError, Equatable {
    case badSite, badLoginName, badUsername, loginExists, tooManyChanges, emptyPassword, vaultDamaged(String), keyMissing, notFound
    case notReady, twoVersions, notPaired, notApproved, fromElsewhere, wasRemoved
    case shortPassphrase, wrongPassphrase, badBackup
    case badProjectName, projectExists, badEnvironment, badSecretName, emptySecret, secretExists, secretNotFound, badPersonName, badFileName, fileTooLarge, fileNotHere, badPasskey, badRegistration, badCode, codeNotFound

    public var errorDescription: String? {
        switch self {
        case .badSite: return "Use a full https address, such as https://example.com."
        case .badLoginName: return "Give it a name of at most 60 characters."
        case .badUsername: return "The username is too long or has characters that can't be shown."
        case .loginExists: return "There is already a login for this site and username. Edit that one."
        case .tooManyChanges: return "That is too much to send to your Mac at once. Open PassRat there first, so it can take what is waiting."
        case .emptyPassword: return "Type a password first."
        case .vaultDamaged(let why): return "The vault could not be read, so nothing was changed. \(why)"
        case .keyMissing: return "The vault has logins but its key is missing. Restore from a backup."
        case .notFound: return "That login is not in the vault."
        case .notReady: return "This login is waiting for approval on the Mac it was saved on."
        case .twoVersions: return "Some logins have two passwords. Choose which one to keep under Logins… first."
        case .notPaired: return "The other Mac started again. Check the new number, then allow it."
        case .fromElsewhere: return "Another device shared this one, so it can only be changed or deleted there."
        case .wasRemoved: return "That device was removed. It can come back with a serial key, under Devices."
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
        case .secretExists: return "That name is already used here. Choose another name."
        case .secretNotFound: return "That secret is not in the vault."
        case .badRegistration: return "Something in your registration information isn't filled in correctly."
        case .badCode: return "PassRat can't read this account from an authenticator app."
        case .codeNotFound: return "That account is not in the vault."
        case .badPasskey: return "PassRat can't use this passkey here."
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

    /// A login without a website, such as a Wi-Fi network, has `name:` and its name in place of an address.
    /// No page can have that address, so it is never filled anywhere.
    public static func named(_ name: String) -> String? {
        // The slash separates the parts of a scope.
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        return !name.isEmpty && name.count <= 60 && Vault.isShowable(name) ? "name:" + name : nil
    }

    /// One line with a username and a site, such as "me@example.com github.com". A site without a dot becomes a name, because
    /// PassRat never guesses an address. Nil when it isn't such a line.
    public static func line(_ text: String) -> (username: String, place: String)? {
        let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].contains("://"), !parts[1].isEmpty else { return nil }
        let isAddress = parts[1].contains(".") || parts[1].contains("://") || parts[1].hasPrefix("localhost")
        // "github.com me" is most likely the wrong way round, so it isn't taken.
        guard isAddress || parts[0].contains("@") else { return nil }
        return (isAddress ? normalize(parts[1]) : named(parts[1])).map { (parts[0], $0) }
    }

    /// What a login may be saved for: an address or a name.
    static func place(_ input: String) -> String? { input.hasPrefix("name:") ? named(String(input.dropFirst(5))) : normalize(input) }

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

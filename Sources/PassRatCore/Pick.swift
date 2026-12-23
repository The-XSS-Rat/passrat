import Foundation
import LocalAuthentication

/// Copies saved logins into a project as secrets. The copy stands on its own: a later password change doesn't reach it.
public struct Pick: Equatable, Identifiable {
    public let id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }

    /// Where the username goes, next to `name`.
    public var usernameName: String { (name.hasSuffix("_PASSWORD") ? String(name.dropLast(9)) : name) + "_USERNAME" }

    /// A name for each login, such as MAIL_EXAMPLE_COM_PASSWORD, that isn't in `taken` or used twice.
    public static func names(_ logins: [Login], taken: Set<String>) -> [String: String] {
        var used = taken, out: [String: String] = [:]
        for login in logins {
            let text = login.hasSite ? login.title.replacingOccurrences(of: "^https?://(www\\.)?", with: "", options: .regularExpression) : login.title
            let plain = (text.applyingTransform(.toLatin, reverse: false) ?? text).folding(options: .diacriticInsensitive, locale: nil).uppercased()
            var base = plain.replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            base = base.isEmpty ? "LOGIN" : String(base.prefix(80))
            if base.first?.isNumber == true { base = "_" + base }
            var pick = Pick(id: login.id, name: base + "_PASSWORD"), number = 2
            while used.contains(pick.name) || used.contains(pick.usernameName) { pick.name = "\(base)_\(number)_PASSWORD"; number += 1 }
            used.formUnion([pick.name, pick.usernameName])
            out[login.id] = pick.name
        }
        return out
    }
}

extension Vault {
    /// Copies all of them or none, and never replaces a secret that is there already.
    public func copyLogins(_ picks: [Pick], usernames: Bool, project: String, environment: String, context: LAContext) throws {
        var new: [NewSecret] = []
        for pick in picks {
            let opened = try openPassword(id: pick.id, context: context)
            new.append(NewSecret(name: pick.name, value: opened.password))
            if usernames, !opened.login.username.isEmpty { new.append(NewSecret(name: pick.usernameName, value: opened.login.username)) }
        }
        let names = new.map(\.name), taken = Set(secrets(project: project, environment: environment).map(\.name))
        guard Set(names).count == names.count, taken.isDisjoint(with: names) else { throw PassRatError.secretExists }
        try saveSecrets(new, project: project, environment: environment)
    }
}

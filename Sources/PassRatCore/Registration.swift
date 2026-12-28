import Foundation
import LocalAuthentication

/// What the person fills in on sign-up forms. It is personal, so it is sealed like a password and locked until they unlock it.
public struct Registration: Codable, Equatable {
    /// The kinds of box the extension recognises. The raw values are also used in `extension/content.js`.
    public enum Kind: String, CaseIterable, Codable, Identifiable {
        case email, username, givenName, familyName, name, phone, organization, street, postalCode, city, region, country, birthday
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .email: return "Email"
            case .username: return "Usual username"
            case .givenName: return "First name"
            case .familyName: return "Last name"
            case .name: return "Full name"
            case .phone: return "Phone"
            case .organization: return "Company"
            case .street: return "Street and number"
            case .postalCode: return "Postal code"
            case .city: return "City"
            case .region: return "State or province"
            case .country: return "Country"
            case .birthday: return "Date of birth"
            }
        }
        /// The full name is put together from the other two.
        public static var typed: [Kind] { allCases.filter { $0 != .name } }
    }

    private var values: [String: String] = [:]
    public init() {}

    public subscript(kind: Kind) -> String {
        get { kind == .name ? [self[.givenName], self[.familyName]].filter { !$0.isEmpty }.joined(separator: " ") : values[kind.rawValue] ?? "" }
        set { if kind != .name { values[kind.rawValue] = newValue.isEmpty ? nil : newValue } }
    }
    public var isEmpty: Bool { values.isEmpty }

    /// Without spaces around the values.
    public var tidy: Registration {
        var out = Registration()
        for kind in Kind.typed { out[kind] = self[kind].trimmingCharacters(in: .whitespacesAndNewlines) }
        return out
    }

    /// The first thing that isn't filled in correctly, in words.
    public var problem: String? {
        let me = tidy
        for kind in Kind.typed where !Vault.isShowable(me[kind]) { return "\(kind.title) is too long or has characters that can't be shown." }
        if !me[.email].isEmpty, me[.email].wholeMatch(of: #/[^\s@]+@[^\s@]+\.[^\s@]+/#) == nil { return "Check the email address." }
        if !me[.phone].isEmpty, me[.phone].wholeMatch(of: #/\+?[0-9 ()./-]{5,}/#) == nil { return "Check the phone number." }
        if !me[.birthday].isEmpty {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(identifier: "UTC"); format.dateFormat = "yyyy-MM-dd"
            guard me[.birthday].count == 10, let date = format.date(from: me[.birthday]), date < Date() else { return "Type the date of birth as year-month-day, such as 1990-12-31." }
        }
        return nil
    }
}

/// There is one, but two Macs that saved it at the same time each have theirs. The newest counts then.
/// It never goes to a device with a serial key.
struct SealedRegistration: Sealed {
    let id, savedOn: String
    let savedAt: Date
    var seals: [String: Seal]
    func isSame(as other: SealedRegistration) -> Bool { true }
    var boundParts: [String] { [id, "registration"] }
    var scopes: [String] { [] }
    var isValid: Bool { Vault.isShowable(savedOn) }
}

extension Vault {
    private var newestRegistration: SealedRegistration? { contents.allRegistrations.max { ($0.savedAt, $0.id) < ($1.savedAt, $1.id) } }
    public var hasRegistration: Bool { newestRegistration != nil }

    /// Replaces what was there. Nothing filled in takes it away.
    public func saveRegistration(_ registration: Registration) throws {
        let registration = registration.tidy
        guard registration.problem == nil else { throw PassRatError.badRegistration }
        if registration.isEmpty { return try change { next in retire(&next, \.allRegistrations) { _ in true } } }
        let text = String(decoding: try JSONEncoder().encode(registration), as: UTF8.self)
        let item = SealedRegistration(id: UUID().uuidString.lowercased(), savedOn: name, savedAt: Date(), seals: [:])
        try change { next in try add([(item, text)], to: &next, \.allRegistrations) }
    }

    /// Empty when nothing was saved yet.
    public func openRegistration(context: LAContext) throws -> Registration {
        guard let item = newestRegistration else { return Registration() }
        return try JSONDecoder().decode(Registration.self, from: Data(try open(item, contents.mac, context).utf8))
    }

    /// Gives a login a new password. The site may still refuse the new one, so the old one stays, as a login that is never filled.
    @discardableResult
    public func replacePassword(id: String, with password: String, context: LAContext) throws -> Login {
        try refuseReceived(id)
        let old = try openPassword(id: id, context: context)
        let new = try checked(NewLogin(site: old.login.site, username: old.login.username, password: password))
        let kept = try checked(NewLogin(site: Self.oldPasswordName(old.login), username: old.login.username, password: old.password))
        try change { next in
            // It may have been replaced or deleted during the approval.
            guard next.logins.contains(where: { $0.id == id }) else { throw PassRatError.notFound }
            try add([(new, password), (kept, old.password)], to: &next, \.logins)
        }
        return login(id: new.id)!
    }

    private static let old = "name:Old password, "
    static func oldPasswordName(_ login: Login) -> String {
        let title = login.hasSite ? login.site.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "") : login.title
        return String((old + title).prefix(65)) // a name has at most 60 characters, after "name:"
    }
    /// The logins that can get a new password here, the ones of this page first.
    public func replaceable(on page: String) -> [Login] {
        let all = list().filter { $0.ready && !$0.received && !$0.site.hasPrefix(Self.old) }
        return all.filter { $0.site == page } + all.filter { $0.site != page }
    }
}

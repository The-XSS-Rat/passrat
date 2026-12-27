import CryptoKit
import Foundation
import LocalAuthentication

/// What a window or the Chrome extension may show about a passkey.
public struct Passkey: Codable, Equatable, Identifiable {
    public let id: String
    /// The site's name in WebAuthn, such as example.com. It also works on that site's subdomains.
    public let site: String
    public let username: String
    public let savedAt: Date
    public let ready: Bool
}

/// A passkey is a key pair for one account. Only the private half is secret. It is sealed like a password, so it reaches
/// the owner's other Macs. It never goes to a device with a serial key.
struct SealedPasskey: Sealed {
    let id, site: String
    /// The site's ids for this key and for the account, in base64url.
    let credential, account: String
    let username, savedOn: String
    let savedAt: Date
    var seals: [String: Seal]

    /// Making another passkey for an account keeps the old one: the site may not have taken the new one.
    func isSame(as other: SealedPasskey) -> Bool { credential == other.credential && site == other.site }
    var boundParts: [String] { [id, "passkey", site, credential, account, username] }
    var scopes: [String] { [] }
    var isValid: Bool { WebAuthn.isSiteName(site) && Data(base64URL: credential) != nil && Data(base64URL: account) != nil && Vault.isShowable(username) && Vault.isShowable(savedOn) }
}

/// What a site asks for. Everything here comes from the page, except the page's address, which Chrome gives.
public struct PasskeyAsk: Codable, Equatable {
    public var site: String
    public var challenge: String
    /// For a new passkey: the site's id and name for the account.
    public var account: String?, username: String?
    /// For a sign-in: only these may be used, when there are any. For a new one: the ones the account has already.
    public var credentials: [String]?
    public init(site: String, challenge: String, account: String? = nil, username: String? = nil, credentials: [String]? = nil) {
        self.site = site; self.challenge = challenge; self.account = account; self.username = username; self.credentials = credentials
    }
}

/// What the page gets. A signature works once, for one challenge of this site. The private key is never in here.
public struct PasskeyAnswer: Codable, Equatable {
    public var credential, clientData, authenticatorData: String
    public var attestation, publicKey, signature, account: String?
}

/// The parts of the WebAuthn standard that PassRat needs.
public enum WebAuthn {
    static func isSiteName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 253 && !name.hasPrefix(".") && !name.hasSuffix(".") && !name.contains("..")
            && name.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-").contains)
    }

    /// Whether a page may use passkeys of this site: its own host, or a domain that the host is part of.
    public static func mayUse(_ site: String, page: String) -> Bool {
        guard isSiteName(site), let origin = Origin.ofPage(page), let host = URL(string: origin)?.host() else { return false }
        if host == site { return !isAddress(host) }
        return site.contains(".") && host.hasSuffix("." + site) && !isAddress(host) && hasOneOwner(site, host: host)
    }
    /// False for a domain under which anyone can get a name, such as co.uk or github.io. macOS keeps a list of those and
    /// refuses a cookie for them. This store is only in memory and new each time.
    private static func hasOneOwner(_ site: String, host: String) -> Bool {
        guard let url = URL(string: "https://\(host)/"), let store = URLSessionConfiguration.ephemeral.httpCookieStorage else { return false }
        store.cookieAcceptPolicy = .always
        store.setCookies(HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": "a=1; Domain=\(site); Path=/"], for: url), for: url, mainDocumentURL: url)
        return store.cookies?.contains { $0.domain == "." + site } == true
    }
    private static func isAddress(_ host: String) -> Bool { host.split(separator: ".").last.map { $0.allSatisfy(\.isNumber) } ?? true }

    static func clientData(_ type: String, challenge: String, page: String) -> Data? {
        // The challenge has to be base64url, and an address has no characters that JSON escapes.
        guard let bytes = Data(base64URL: challenge), !bytes.isEmpty, bytes.count <= 4096, let origin = Origin.ofPage(page) else { return nil }
        return Data("{\"type\":\"webauthn.\(type)\",\"challenge\":\"\(bytes.base64URL)\",\"origin\":\"\(origin)\",\"crossOrigin\":false}".utf8)
    }

    /// The person was there and approved with Touch ID, and the key can be on more than one Mac. No use count, as is usual for synced keys.
    static func authenticatorData(_ site: String, new: (credential: Data, key: P256.Signing.PublicKey)? = nil) -> Data {
        var out = Data(SHA256.hash(data: Data(site.utf8)))
        out.append(new == nil ? 0x1D : 0x5D)
        out.append(contentsOf: [0, 0, 0, 0])
        if let new {
            out.append(Data(count: 16)) // no make or model
            withUnsafeBytes(of: UInt16(new.credential.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(new.credential)
            let point = new.key.x963Representation.dropFirst()
            out.append(contentsOf: [0xA5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20]); out.append(point.prefix(32))
            out.append(contentsOf: [0x22, 0x58, 0x20]); out.append(point.suffix(32))
        }
        return out
    }

    /// {"fmt": "none", "attStmt": {}, "authData": …} in CBOR.
    static func attestation(_ data: Data) -> Data {
        var out = Data([0xA3])
        for (mark, word) in [(UInt8(0x63), "fmt"), (0x64, "none"), (0x67, "attStmt")] { out.append(mark); out.append(contentsOf: word.utf8) }
        out.append(contentsOf: [0xA0, 0x68]); out.append(contentsOf: "authData".utf8); out.append(0x59)
        withUnsafeBytes(of: UInt16(data.count).bigEndian) { out.append(contentsOf: $0) }
        return out + data
    }
}

extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    init?(base64URL text: String) {
        guard text.count <= 8192, !text.contains(where: { "+/=".contains($0) }) else { return nil }
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}

extension Vault {
    public var passkeys: [Passkey] {
        let file = contents
        return file.allPasskeys.map { Passkey(id: $0.id, site: $0.site, username: $0.username, savedAt: $0.savedAt, ready: $0.seals[file.mac] != nil) }
            .sorted { ($0.site, $0.username, $0.savedAt) < ($1.site, $1.username, $1.savedAt) }
    }

    /// The passkeys that fit a sign-in on this page.
    public func passkeys(for ask: PasskeyAsk, page: String) -> [Passkey] {
        guard WebAuthn.mayUse(ask.site, page: page) else { return [] }
        let allowed = Set(ask.credentials ?? []), ids = Set(contents.allPasskeys.filter { $0.site == ask.site && (allowed.isEmpty || allowed.contains($0.credential)) }.map(\.id))
        return passkeys.filter { ids.contains($0.id) && $0.ready }
    }

    /// Makes a passkey and saves it. Call this only after the person approved, because the site is told so.
    public func makePasskey(_ ask: PasskeyAsk, page: String) throws -> PasskeyAnswer {
        guard WebAuthn.mayUse(ask.site, page: page), let client = WebAuthn.clientData("create", challenge: ask.challenge, page: page),
              let account = ask.account.flatMap({ Data(base64URL: $0) }), (1...64).contains(account.count) else { throw PassRatError.badPasskey }
        let username = String((ask.username ?? "").unicodeScalars.filter(Vault.isPlain).prefix(200))
        guard Self.isShowable(username) else { throw PassRatError.badUsername }
        let key = P256.Signing.PrivateKey(), credential = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let item = SealedPasskey(id: UUID().uuidString.lowercased(), site: ask.site, credential: credential.base64URL, account: account.base64URL, username: username,
                                 savedOn: name, savedAt: Date(), seals: [:])
        try change { next in try add([(item, key.rawRepresentation.base64EncodedString())], to: &next, \.allPasskeys) }
        let data = WebAuthn.authenticatorData(ask.site, new: (credential, key.publicKey))
        return PasskeyAnswer(credential: item.credential, clientData: client.base64URL, authenticatorData: data.base64URL,
                             attestation: WebAuthn.attestation(data).base64URL, publicKey: key.publicKey.derRepresentation.base64URL)
    }

    /// Signs in once. With the real key, `context` has to be approved by the person.
    public func usePasskey(id: String, _ ask: PasskeyAsk, page: String, context: LAContext) throws -> PasskeyAnswer {
        let file = contents
        guard passkeys(for: ask, page: page).contains(where: { $0.id == id }), let item = file.allPasskeys.first(where: { $0.id == id }),
              let client = WebAuthn.clientData("get", challenge: ask.challenge, page: page) else { throw PassRatError.badPasskey }
        guard let raw = Data(base64Encoded: try open(item, file.mac, context)) else { throw PassRatError.badPasskey }
        let key = try P256.Signing.PrivateKey(rawRepresentation: raw), data = WebAuthn.authenticatorData(item.site)
        let signature = try key.signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
        return PasskeyAnswer(credential: item.credential, clientData: client.base64URL, authenticatorData: data.base64URL, signature: signature.base64URL, account: item.account)
    }

    public func deletePasskey(id: String) throws { try change { next in retire(&next, \.allPasskeys) { $0.id == id } } }

    // MARK: Backup

    struct PlainPasskey: Codable { let site, credential, account, username, key: String }

    func openPasskeys(context: LAContext) throws -> [PlainPasskey] {
        let file = contents
        return try file.allPasskeys.map { PlainPasskey(site: $0.site, credential: $0.credential, account: $0.account, username: $0.username, key: try open($0, file.mac, context)) }
    }

    /// Adds the ones that aren't here yet, and says how many that were.
    func addPasskeys(_ items: [PlainPasskey]) throws -> Int {
        let have = Set(contents.allPasskeys.map(\.credential))
        let new = items.filter { !have.contains($0.credential) }.map {
            (SealedPasskey(id: UUID().uuidString.lowercased(), site: $0.site, credential: $0.credential, account: $0.account, username: $0.username, savedOn: name, savedAt: Date(), seals: [:]), $0.key)
        }.filter { $0.0.isValid && Data(base64Encoded: $0.1).flatMap { try? P256.Signing.PrivateKey(rawRepresentation: $0) } != nil }
        if !new.isEmpty { try change { next in try add(new, to: &next, \.allPasskeys) } }
        return new.count
    }
}

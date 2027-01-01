import CryptoKit
import Foundation
import LocalAuthentication

/// What the window may show about an account from an authenticator app. There is no key in this type.
public struct CodeAccount: Equatable, Identifiable {
    public let id, issuer, account: String
    public let savedAt: Date
    /// False until another Mac has approved this one.
    public let ready: Bool
    /// Shared with this device by another one. It can be used here, but only deleted there.
    public var received = false
    public var title: String { issuer.isEmpty ? account : issuer }
}

/// One account with its key, as read from a QR code or typed by the person. It makes the six digits that change every 30 seconds.
public struct CodeKey: Codable, Equatable {
    public enum Algorithm: String, Codable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }
    public let issuer, account: String
    let secret: Data
    let algorithm: Algorithm
    let digits, period: Int

    init?(issuer: String, account: String, secret: Data, algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30) {
        func clean(_ text: String) -> String { String(text.unicodeScalars.filter(Vault.isPlain).map(Character.init).prefix(200)).trimmingCharacters(in: .whitespaces) }
        var issuer = clean(issuer), account = clean(account)
        // Many apps write the service in front of the account too.
        if let colon = account.firstIndex(of: ":") {
            let front = account[..<colon].trimmingCharacters(in: .whitespaces)
            if issuer.isEmpty || front.caseInsensitiveCompare(issuer) == .orderedSame {
                issuer = front; account = account[account.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard !(issuer + account).isEmpty else { return nil }
        self.issuer = issuer; self.account = account; self.secret = secret; self.algorithm = algorithm; self.digits = digits; self.period = period
        guard isValid else { return nil }
    }

    /// A key that a site shows as text, for when there is no QR code.
    public init?(name: String, typed: String) {
        guard let secret = Self.base32(typed) else { return nil }
        self.init(issuer: name, account: "", secret: secret)
    }

    var isValid: Bool { (1...256).contains(secret.count) && (6...8).contains(digits) && (10...300).contains(period) }
    /// The same key, whatever it is called.
    func makesSameCodes(as other: CodeKey) -> Bool { secret == other.secret && algorithm == other.algorithm && digits == other.digits && period == other.period }

    /// RFC 6238.
    func code(at date: Date) -> String {
        let step = UInt64(max(0, date.timeIntervalSince1970)) / UInt64(period), key = SymmetricKey(data: secret)
        let counter = withUnsafeBytes(of: step.bigEndian) { Data($0) }
        let hash: [UInt8]
        switch algorithm {
        case .sha1: hash = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: key))
        case .sha256: hash = Array(HMAC<SHA256>.authenticationCode(for: counter, using: key))
        case .sha512: hash = Array(HMAC<SHA512>.authenticationCode(for: counter, using: key))
        }
        let start = Int(hash[hash.count - 1] & 15)
        let number = hash[start..<start + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7FFF_FFFF
        let text = String(number % [1_000_000, 10_000_000, 100_000_000][digits - 6])
        return String(repeating: "0", count: digits - text.count) + text
    }

    static func base32(_ text: String) -> Data? {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = Data(), bits = 0, held: UInt32 = 0
        for letter in text.uppercased() where !letter.isWhitespace && letter != "-" && letter != "=" {
            guard let value = letters.firstIndex(of: letter) else { return nil }
            held = held << 5 | UInt32(value); bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8(truncatingIfNeeded: held >> UInt32(bits))) }
        }
        return out.isEmpty ? nil : out
    }
}

/// What one QR code of an authenticator app or a site holds.
public struct CodeScan: Equatable {
    public var keys: [CodeKey] = []
    /// Accounts that PassRat can't keep, such as ones that count instead of using the time.
    public var skipped: [String] = []
    /// Google Authenticator spreads many accounts over more than one QR code. `batch` tells which ones belong together.
    public var part = 0, parts = 1, batch: UInt64 = 0

    /// Nil when it isn't a code for an authenticator app.
    public init?(_ text: String) {
        guard text.count <= 16_384, let link = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let items = Dictionary((link.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }) { first, _ in first }
        switch link.scheme?.lowercased() {
        case "otpauth":
            let label = String(link.path.drop { $0 == "/" })
            guard link.host?.lowercased() == "totp" else {
                guard link.host?.lowercased() == "hotp" else { return nil }
                skipped = [String(label.unicodeScalars.filter(Vault.isPlain).map(Character.init).prefix(200))]
                return
            }
            guard let secret = items["secret"].flatMap(CodeKey.base32), let algorithm = CodeKey.Algorithm(rawValue: (items["algorithm"] ?? "SHA1").uppercased()),
                  let digits = Int(items["digits"] ?? "6"), let period = Int(items["period"] ?? "30"),
                  let key = CodeKey(issuer: items["issuer"] ?? "", account: label, secret: secret, algorithm: algorithm, digits: digits, period: period) else { return nil }
            keys = [key]
        case "otpauth-migration":
            guard let data = items["data"].flatMap({ Data(base64Encoded: $0.replacingOccurrences(of: " ", with: "+")) }), let fields = Self.fields(data) else { return nil }
            for (number, value) in fields {
                switch (number, value) {
                case (1, .bytes(let data)): guard add(data) else { return nil }
                case (3, .number(let count)): parts = Int(clamping: count)
                case (4, .number(let index)): part = Int(clamping: index)
                case (5, .number(let id)): batch = id
                default: break
                }
            }
            parts = max(parts, 1)
            guard !(keys.isEmpty && skipped.isEmpty), parts <= 100, part < parts else { return nil }
        default: return nil
        }
    }

    /// One account in Google Authenticator's export.
    private mutating func add(_ data: Data) -> Bool {
        guard let fields = Self.fields(data) else { return false }
        var secret = Data(), name = "", issuer = "", algorithm: UInt64 = 1, digits: UInt64 = 1, type: UInt64 = 2
        for (number, value) in fields {
            switch (number, value) {
            case (1, .bytes(let data)): secret = data
            case (2, .bytes(let data)): name = String(decoding: data, as: UTF8.self)
            case (3, .bytes(let data)): issuer = String(decoding: data, as: UTF8.self)
            case (4, .number(let value)): algorithm = value
            case (5, .number(let value)): digits = value
            case (6, .number(let value)): type = value
            default: break
            }
        }
        // 0 stands for "not given" in all three.
        let known: [UInt64: CodeKey.Algorithm] = [0: .sha1, 1: .sha1, 2: .sha256, 3: .sha512], lengths: [UInt64: Int] = [0: 6, 1: 6, 2: 8]
        if type == 2 || type == 0, let algorithm = known[algorithm], let digits = lengths[digits],
           let key = CodeKey(issuer: issuer, account: name, secret: secret, algorithm: algorithm, digits: digits) {
            keys.append(key)
        } else {
            let title = String([issuer, name].filter { !$0.isEmpty }.joined(separator: ", ").unicodeScalars.filter(Vault.isPlain).map(Character.init).prefix(200))
            skipped.append(title.isEmpty ? "An account without a name" : title)
        }
        return true
    }

    private enum Value { case number(UInt64), bytes(Data) }

    /// The fields of a protocol buffer. Nil when it is damaged. The data comes from a picture, so nothing in it is trusted.
    private static func fields(_ data: Data) -> [(Int, Value)]? {
        var rest = data[...], out: [(Int, Value)] = []
        func number() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 70, by: 7) {
                guard let byte = rest.popFirst() else { return nil }
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
            }
            return nil
        }
        while !rest.isEmpty {
            guard let tag = number(), let field = Int(exactly: tag >> 3), field > 0 else { return nil }
            switch tag & 7 {
            case 0:
                guard let value = number() else { return nil }
                out.append((field, .number(value)))
            case 2:
                guard let length = number(), length <= UInt64(rest.count) else { return nil }
                out.append((field, .bytes(Data(rest.prefix(Int(length)))))); rest = rest.dropFirst(Int(length))
            default: return nil
            }
        }
        return out
    }
}

/// It goes to a device with a serial key only when the owner shares all sign-in codes with it. Two accounts can have the same name, so a new one never replaces another.
struct SealedCode: Sealed {
    let id, issuer, account, savedOn: String
    let savedAt: Date
    var seals: [String: Seal]
    func isSame(as other: SealedCode) -> Bool { id == other.id && issuer == other.issuer && account == other.account }
    var boundParts: [String] { [id, "code", issuer, account] }
    var scopes: [String] { [Sharing.codes] }
    var isValid: Bool { Vault.isShowable(issuer) && Vault.isShowable(account) && !(issuer + account).isEmpty && Vault.isShowable(savedOn) }
}

extension Vault {
    public var codes: [CodeAccount] {
        let file = contents
        return file.usableCodes.map { CodeAccount(id: $0.id, issuer: $0.issuer, account: $0.account, savedAt: $0.savedAt, ready: $0.seals[file.mac] != nil, received: file.isReceived($0.id)) }
            .sorted { ($0.title.lowercased(), $0.account, $0.savedAt, $0.id) < ($1.title.lowercased(), $1.account, $1.savedAt, $1.id) }
    }

    /// Adds the accounts whose key isn't here yet and says how many that were. Never replaces one, because a lost key can lock the person out.
    /// Opens the ones that are here to compare, so it needs the person's approval.
    @discardableResult
    public func addCodes(_ keys: [CodeKey], context: LAContext) throws -> Int {
        var have = try openCodes(context: context), new: [CodeKey] = []
        for key in keys where !have.contains(where: key.makesSameCodes) { have.append(key); new.append(key) }
        return try save(new)
    }

    /// From a backup, which has no approval to compare keys with. An account whose name is here already stays as it is, like a login.
    func restoreCodes(_ keys: [CodeKey]) throws -> Int {
        let have = contents.allCodes
        return try save(keys.filter { key in !have.contains { $0.issuer == key.issuer && $0.account == key.account } })
    }

    private func save(_ keys: [CodeKey]) throws -> Int {
        var new: [(SealedCode, String)] = []
        for key in keys where key.isValid {
            let item = SealedCode(id: UUID().uuidString.lowercased(), issuer: key.issuer, account: key.account, savedOn: name, savedAt: Date(), seals: [:])
            guard item.isValid else { continue }
            new.append((item, String(decoding: try JSONEncoder().encode(key), as: UTF8.self)))
        }
        if !new.isEmpty { try change { next in try add(new, to: &next, \.allCodes) } }
        return new.count
    }

    private func openCode(_ item: SealedCode, _ mac: String, _ context: LAContext) throws -> CodeKey {
        // Outside the `try?`, so a missing approval stays one and PassRat asks again.
        let text = try open(item, mac, context)
        guard let key = try? JSONDecoder().decode(CodeKey.self, from: Data(text.utf8)), key.isValid else { throw PassRatError.badCode }
        return key
    }

    /// The code of this moment, how many seconds it still works, and the one after it. The key itself stays here.
    public func code(id: String, at date: Date? = nil, context: LAContext) throws -> (now: String, seconds: Int, next: String) {
        let file = contents
        guard let item = file.usableCodes.first(where: { $0.id == id }) else { throw PassRatError.codeNotFound }
        let key = try openCode(item, file.mac, context)
        // The approval can take a while, so this looks at the clock after it.
        let date = date ?? Date()
        return (key.code(at: date), key.period - Int(max(0, date.timeIntervalSince1970)) % key.period, key.code(at: date.addingTimeInterval(TimeInterval(key.period))))
    }

    public func deleteCode(id: String) throws {
        try refuseReceived(id)
        try change { next in retire(&next, \.allCodes) { $0.id == id } }
    }

    /// For the backup and for comparing. Leaves out what still waits for approval on another Mac.
    func openCodes(context: LAContext) throws -> [CodeKey] {
        let file = contents
        return try file.allCodes.filter { $0.seals[file.mac] != nil }.map { try openCode($0, file.mac, context) }
    }
}

/// The sites where Chrome may get an account's code without the person looking it up. The person links each one with Touch ID.
/// They don't sync: each Mac decides for itself.
public final class CodeSites {
    private let url: URL
    private let lock = NSLock()
    /// Sites for each account id.
    private var links: [String: Set<String>]

    public init(directory: URL) {
        url = directory.appendingPathComponent("code-sites.json")
        links = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: Set<String>].self, from: $0) } ?? [:]
    }

    public func sites(for code: String) -> [String] { lock.withLock { links[code, default: []].sorted() } }
    public func has(_ code: String, _ site: String) -> Bool { lock.withLock { links[code]?.contains(site) == true } }

    public func link(_ code: String, to site: String) throws {
        guard Origin.normalize(site) == site else { throw PassRatError.badSite }
        try change { $0[code, default: []].insert(site) }
    }
    public func unlink(_ code: String, from site: String) throws {
        try change { $0[code]?.remove(site); if $0[code]?.isEmpty == true { $0[code] = nil } }
    }

    private func change(_ work: (inout [String: Set<String>]) -> Void) throws {
        try lock.withLock {
            var next = links
            work(&next)
            guard next != links else { return }
            try Vault.writePrivate(try JSONEncoder().encode(next), to: url)
            links = next
        }
    }
}

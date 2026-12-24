import CryptoKit
import Foundation

// Alerts on a phone, through a page on its Home Screen and the push service of Apple, Google or Mozilla.
// The Mac encrypts and sends them itself. The Worker only serves the page and passes on one encrypted file while a phone is added.

/// What a phone gets an alert for. The phone has the words, so nothing about the vault is sent.
public enum PhoneAlert: String, Codable, CaseIterable {
    /// Claude asks something, an agent wants access or a secret, a device waits to join, Claude needs the person, the phone was added.
    case question, access, device, attention, hello
}

/// A phone that gets alerts. Whoever has this can send it alerts, so it stays in a private file on this Mac.
public struct Phone: Codable, Equatable, Identifiable {
    public let id, name: String
    public let added: Date
    public let endpoint: URL
    /// Where the page is. The push service knows it already, and wants to know who sends.
    let host: String
    let publicKey, auth: Data
    /// Only this Mac and the page on the phone have it. For anything else the two tell each other.
    public let key: Data
    /// Nil until the phone answers a question for the first time.
    var passkey: PhonePasskey?
}

/// The address in the QR code. What is after the # never reaches the Worker.
public struct PhoneInvite: Codable, Equatable {
    public let secret: Data
    public let expires: Date
    let name, host: String
    let sender: Data

    public var address: String { "https://\(host)/phone#\((secret + sender).webBase64)" }
    /// The name of its file in the bucket. It doesn't give the secret away.
    public var id: String { derive("passrat-phone-id-v1").withUnsafeBytes { $0.prefix(16).map { String(format: "%02x", $0) }.joined() } }
    func derive(_ info: String) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(), info: Data(info.utf8), outputByteCount: 32) }
}

/// A phone that used the QR code. The person compares the number with the one on the phone.
public struct PhoneMatch: Equatable {
    public let phone: Phone
    public let number: String
}

public enum PhoneProblem: LocalizedError, Equatable {
    case badName, tooOld, badAnswer, gone, unreachable, refused(Int)
    public var errorDescription: String? {
        switch self {
        case .badName: return "Give the phone a short name."
        case .tooOld: return "This QR code is too old. Make a new one."
        case .badAnswer: return "What the phone sent can't be read. Make a new QR code and try again."
        case .gone: return "This phone no longer takes alerts from PassRat. Remove it here and add it again."
        case .unreachable: return "The alert couldn't be sent. Check this Mac's internet connection."
        case .refused(let status): return "The phone's push service refused the alert with error \(status)."
        }
    }
}

public protocol PushLine {
    /// The status the push service answers with. Nil when it can't be reached.
    func send(_ request: URLRequest) -> Int?
}

/// The phones of this Mac. The bucket is only used while one is added.
public final class Phones {
    private struct File: Codable { var sender: Data; var phones: [Phone] = []; var invite: PhoneInvite? }
    private struct Answer: Codable { let endpoint: URL; let publicKey, auth, key: Data }
    private struct Expiry: Codable { let expires: Int }

    private let url: URL
    private let line: PushLine
    private let lock = NSLock()
    private var file: File

    public init(directory: URL, line: PushLine = PushService()) throws {
        url = directory.appendingPathComponent("phones.json"); self.line = line
        // A damaged file must not be replaced quietly: the phones would stop getting alerts without a word.
        if FileManager.default.fileExists(atPath: url.path) { file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)) }
        else { file = File(sender: P256.Signing.PrivateKey().rawRepresentation) }
    }

    public var all: [Phone] { lock.withLock { file.phones } }
    public var waiting: PhoneInvite? { lock.withLock { file.invite.flatMap { $0.expires > Date() ? $0 : nil } } }

    /// Makes the QR code. It ends the one before it.
    public func invite(name: String, host: String, store: SyncStore) throws -> PhoneInvite {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80, Vault.isShowable(name) else { throw PhoneProblem.badName }
        try cancel(store: store)
        let invite = PhoneInvite(secret: Self.random(32), expires: Date().addingTimeInterval(900), name: name, host: host, sender: try sender().publicKey.x963Representation)
        try change { $0.invite = invite }
        try store.write("phone-\(invite.id).json", try JSONEncoder().encode(Expiry(expires: Int(invite.expires.timeIntervalSince1970))))
        return invite
    }

    public func cancel(store: SyncStore) throws {
        guard let invite = lock.withLock({ file.invite }) else { return }
        try store.delete("phone-\(invite.id).json"); try store.delete("phone-\(invite.id).bin")
        try change { $0.invite = nil }
    }

    /// Nil while no phone used the code.
    public func look(store: SyncStore) throws -> PhoneMatch? {
        guard let invite = lock.withLock({ file.invite }), let box = try store.read("phone-\(invite.id).bin") else { return nil }
        guard box.count <= 8192, let sealed = try? AES.GCM.SealedBox(combined: box),
              let plain = try? AES.GCM.open(sealed, using: invite.derive("passrat-phone-pair-v1"), authenticating: Data("passrat-phone-v1 \(invite.id)".utf8)),
              let answer = try? JSONDecoder().decode(Answer.self, from: plain), PushService.isKnown(answer.endpoint), answer.auth.count == 16, answer.key.count == 32,
              (try? P256.KeyAgreement.PublicKey(x963Representation: answer.publicKey)) != nil else { throw PhoneProblem.badAnswer }
        let phone = Phone(id: invite.id, name: invite.name, added: Date(), endpoint: answer.endpoint, host: invite.host, publicKey: answer.publicKey, auth: answer.auth, key: answer.key)
        return PhoneMatch(phone: phone, number: Self.number(box))
    }

    /// Both sides compute it from the whole encrypted answer, so another phone that used the code first shows another number.
    static func number(_ box: Data) -> String {
        let value = SHA256.hash(data: Data("passrat-phone-number-v1".utf8) + box).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000
        let text = String(format: "%06d", value)
        return "\(text.prefix(3)) \(text.suffix(3))"
    }

    /// Call it after Touch ID, with the number the person compared.
    public func approve(number: String, store: SyncStore) throws {
        guard let invite = lock.withLock({ file.invite }), invite.expires > Date() else { throw PhoneProblem.tooOld }
        guard let match = try look(store: store), match.number == number else { throw PhoneProblem.badAnswer }
        // The same phone, added again.
        try change { $0.phones.removeAll { $0.endpoint == match.phone.endpoint }; $0.phones.append(match.phone); $0.invite = nil }
        try? store.delete("phone-\(invite.id).json"); try? store.delete("phone-\(invite.id).bin")
        // Tells the page that it was allowed.
        try publish([], to: match.phone, store: store)
        try send(.hello, to: match.phone)
    }

    /// With the bucket, the questions for this phone go as well.
    public func remove(id: String, store: SyncStore? = nil) throws {
        let gone = all.filter { $0.id == id }
        try change { $0.phones.removeAll { $0.id == id } }
        for phone in gone { try? store?.delete(phone.questionsFile) }
    }

    /// The first key a phone signs with stays its key. False when it already has another one, or the phone is gone.
    func keep(_ passkey: PhonePasskey, for id: String) throws -> Bool {
        guard let phone = all.first(where: { $0.id == id }), phone.passkey == nil || phone.passkey == passkey else { return false }
        if phone.passkey == nil { try change { file in for i in file.phones.indices where file.phones[i].id == id { file.phones[i].passkey = passkey } } }
        return true
    }

    /// Sends to every phone, and gives the problem for each one it didn't reach. It waits for the network, so don't call it on the main thread.
    @discardableResult public func alert(_ alert: PhoneAlert) -> [(phone: Phone, problem: Error)] {
        all.compactMap { phone in do { try send(alert, to: phone); return nil } catch { return (phone, error) } }
    }

    private func send(_ alert: PhoneAlert, to phone: Phone) throws {
        let request = try WebPush.request(JSONEncoder().encode(["kind": alert.rawValue]), to: phone, from: try sender(), at: Date())
        switch line.send(request) {
        case .some(200..<300): return
        case 404, 410: throw PhoneProblem.gone
        case .some(let status): throw PhoneProblem.refused(status)
        case nil: throw PhoneProblem.unreachable
        }
    }

    private func sender() throws -> P256.Signing.PrivateKey { try P256.Signing.PrivateKey(rawRepresentation: lock.withLock { file.sender }) }
    private func change(_ edit: (inout File) -> Void) throws {
        try lock.withLock { var next = file; edit(&next); try Vault.writePrivate(try JSONEncoder().encode(next), to: url); file = next }
    }
    static func random(_ count: Int) -> Data { SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) } }
}

/// Encrypts for the phone (RFC 8291 and RFC 8188) and signs for its push service (RFC 8292).
enum WebPush {
    static func request(_ text: Data, to phone: Phone, from sender: P256.Signing.PrivateKey, at now: Date) throws -> URLRequest {
        var request = URLRequest(url: phone.endpoint)
        request.httpMethod = "POST"
        request.httpBody = try seal(text, publicKey: phone.publicKey, auth: phone.auth, salt: Phones.random(16), with: P256.KeyAgreement.PrivateKey())
        // An alert about something hours ago only confuses.
        for (name, value) in ["Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", "TTL": "600", "Urgency": "high"] { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(try authorization(for: phone.endpoint, page: phone.host, sender, now), forHTTPHeaderField: "Authorization")
        return request
    }

    static func seal(_ text: Data, publicKey: Data, auth: Data, salt: Data, with own: P256.KeyAgreement.PrivateKey) throws -> Data {
        let theirs = try P256.KeyAgreement.PublicKey(x963Representation: publicKey), ours = own.publicKey.x963Representation
        let shared = try own.sharedSecretFromKeyAgreement(with: theirs)
        let input = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: Data("WebPush: info\0".utf8) + publicKey + ours, outputByteCount: 32)
        func derive(_ info: String, _ count: Int) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data("Content-Encoding: \(info)\0".utf8), outputByteCount: count) }
        let nonce = try AES.GCM.Nonce(data: derive("nonce", 12).withUnsafeBytes { Data($0) })
        let box = try AES.GCM.seal(text + [2], using: derive("aes128gcm", 16), nonce: nonce)
        return salt + withUnsafeBytes(of: UInt32(4096).bigEndian) { Data($0) } + [UInt8(ours.count)] + ours + box.ciphertext + box.tag
    }

    static func authorization(for endpoint: URL, page: String, _ sender: P256.Signing.PrivateKey, _ now: Date) throws -> String {
        let claims: [String: Any] = ["aud": "https://\(endpoint.host!)", "exp": Int(now.timeIntervalSince1970) + 3600, "sub": "https://\(page)"]
        let text = Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8).webBase64 + "." + (try JSONSerialization.data(withJSONObject: claims)).webBase64
        return "vapid t=\(text).\(try sender.signature(for: Data(text.utf8)).rawRepresentation.webBase64), k=\(sender.publicKey.x963Representation.webBase64)"
    }
}

extension Sharing {
    /// The bucket and the Worker's address, for adding a phone.
    public func placeForPhones() throws -> (store: SyncStore, host: String) { try lock.withLock { try online() } }
}

public final class PushService: NSObject, PushLine, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15; settings.timeoutIntervalForResource = 30
        return URLSession(configuration: settings, delegate: self, delegateQueue: nil)
    }()

    /// The phone gives the address, so only the push services of Safari, Chrome and Firefox count.
    static func isKnown(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.port == nil, let host = url.host?.lowercased() else { return false }
        return host == "fcm.googleapis.com" || host == "updates.push.services.mozilla.com" || host.hasSuffix(".push.apple.com")
    }

    public func send(_ request: URLRequest) -> Int? {
        let done = DispatchSemaphore(value: 0)
        var status: Int?
        session.dataTask(with: request) { _, response, _ in status = (response as? HTTPURLResponse)?.statusCode; done.signal() }.resume()
        done.wait()
        return status
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

extension Data {
    var webBase64: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}

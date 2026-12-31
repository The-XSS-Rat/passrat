import CryptoKit
import Foundation

/// What a member's device asks the Worker. Tests use one without a network.
public protocol MemberLine {
    func redeem(access: Data, device: String) throws -> (token: String, owner: String, proof: Data)
    /// `at` is when each file was uploaded, in seconds since 1970. An older Worker doesn't say it, and then it is 0.
    func files(token: String) throws -> [(name: String, tag: String, at: Double)]
    /// Nil when there is no such file.
    func file(_ name: String, token: String) throws -> Data?
    func put(card: Data, token: String) throws
    /// Replaces what this device wants to change.
    func put(changes: Data, token: String) throws
}

public enum MemberProblem: LocalizedError, Equatable {
    case badSerial, refused, already, cutOff, slowDown, unreachable, failed(Int), oldWorker, wrongOwner, tooEarly, tooNew, keychain
    public var errorDescription: String? {
        switch self {
        case .badSerial: return "That isn't a serial key. It starts with PR1 and ends with an address. Copy all of it."
        case .refused: return "This serial key doesn't work. It may be used already, cancelled or older than 7 days. Make a new one on your Mac."
        case .already: return "This device already joined. Leave first."
        case .cutOff: return "This device's access was removed, so everything shared with it was deleted here."
        case .slowDown: return "Too many tries. Wait a minute."
        case .unreachable: return "PassRat can't reach the internet right now."
        case .failed(let status): return "The PassRat Worker answered with error \(status)."
        case .oldWorker: return "The PassRat Worker is too old to pass on changes. Update it on your Mac."
        case .wrongOwner: return "What answered isn't the Mac that made this serial key, so nothing was shared. Make a new serial key."
        case .tooEarly: return "Your Mac approved this device before it could show its number, so the numbers weren't compared. Remove it on your Mac and make a new serial key."
        case .tooNew: return "Your Mac has a newer PassRat. Update PassRat on this device."
        case .keychain: return "The Keychain on this device can't be used."
        }
    }
}

/// Where the token for the Worker is kept, normally the Keychain.
public protocol TokenPlace {
    func load() throws -> String?
    func save(_ token: String) throws
    func delete()
}

/// Joins this device with a serial key and keeps what the owner shares with it up to date in the vault, see `Received.swift`.
/// This is the receiving side of `People.swift` and `SHARED-FORMAT-REPLY.md`, without anything of a Mac or iPhone in it.
public final class Member {
    public enum State: Equatable {
        case none
        /// The serial key was used. The number appears once the owner's Mac proved that it made the key.
        case joining(number: String?)
        case joined
        /// The owner took the access away. Everything that was shared is gone here.
        case cutOff
    }

    struct File: Codable {
        let device: String
        /// The id of the serial key, so a lost answer can be asked for again as the same device.
        let serial: String
        let host: String
        /// Checks the owner's keys. Gone once this device has joined.
        var pair: Data?
        var proof: Data?
        var ownerId: String?
        /// The Mac that made the serial key, once its keys were checked.
        var first: Owner?
        /// When the last changes were sent. It only goes up, also when the clock is set back.
        var sentAt: Date?
        /// The owner's Macs, as in the newest accepted file. Nil until this device was approved.
        var owners: [Owner]?
    }

    private let url: URL, vault: Vault, syncKey: SyncKey, tokens: TokenPlace, files: Bool
    private let line: (String) -> MemberLine
    private var file: File?
    private var pairing: Pairing?
    private var sentCard: Data?
    /// The changes in the last file. Nil until one was sent since the app started.
    private var sentChanges: [Change]?
    /// The Mac answered changes that are still in the file there.
    private var answered = false
    private var number: String?
    /// The version of each file that was read, so an unchanged one isn't fetched again.
    private var tags: [String: String] = [:]
    /// Held for a whole operation, which can wait for the network.
    private let lock = NSLock()
    private let shownLock = NSLock()
    private var shown = State.none, shownMails: [Mail] = [], wasCutOff = false
    /// This device's copies of the mails in the owner's sign-up inbox.
    private let copies: MailCopies

    /// `line` gets the host of the Worker. With `files`, the content of shared files is fetched too.
    public init(directory: URL, vault: Vault, syncKey: SyncKey, tokens: TokenPlace, files: Bool, line: @escaping (String) -> MemberLine) {
        url = directory.appendingPathComponent("member.json"); self.vault = vault; self.syncKey = syncKey; self.tokens = tokens; self.files = files; self.line = line
        copies = MailCopies(directory: directory, key: syncKey)
        file = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(File.self, from: $0) }
        show()
    }

    /// Never waits for the network.
    public var state: State { shownLock.withLock { shown } }
    /// The newest mails in the owner's sign-up inbox, newest first. The ones that were kept show up with the first sync, also without internet.
    public var mails: [Mail] { shownLock.withLock { shownMails } }

    // MARK: Joining

    /// Uses a serial key. The owner still has to approve this device on their Mac.
    public func join(_ text: String) throws {
        guard let serial = Serial(text) else { throw MemberProblem.badSerial }
        try lock.withLock {
            guard file?.first == nil else { throw MemberProblem.already }
            // A new id for each serial key, because a removed one stays blocked for good.
            var next = File(device: file?.serial == serial.id ? file!.device : UUID().uuidString.lowercased(), serial: serial.id, host: serial.host, pair: serial.pair)
            try set(next)
            do {
                let answer = try line(serial.host).redeem(access: serial.access, device: next.device)
                try tokens.save(answer.token)
                next.ownerId = answer.owner; next.proof = answer.proof
                try set(next)
            } catch MemberProblem.refused {
                try forget()
                throw MemberProblem.refused
            }
        }
        try sync()
    }

    /// Deletes everything that was shared with this device. The owner still sees it until they remove it.
    public func leave() throws { try lock.withLock { try forget() } }

    // MARK: Sync

    /// Fetches what is shared now. Deletes everything when the owner took the access away.
    public func sync() throws {
        try lock.withLock {
            guard let now = file, let ownerId = now.ownerId else { return }
            try copies.load(for: now.device); show()
            guard let token = try tokens.load() else { throw MemberProblem.keychain }
            let line = line(now.host)
            // Nil until the Worker gave its list, so a problem never looks like an empty one.
            var list: [(name: String, at: Double)]?
            do {
                if now.first == nil {
                    let approved = try line.files(token: token).contains { $0.name.hasSuffix("_\(now.device).passrat-sync") }
                    try pair(ownerId, line, token)
                    // The Mac took its card away after approving, so its keys can't be checked any more.
                    if approved, file?.first == nil { try forget(); throw MemberProblem.tooEarly }
                }
                if let now = file, let first = now.first { list = try fetch(now, first, line, token) }
                // The Mac may be waiting for this device's next card, also after its own keys were checked.
                if file?.owners == nil, now.first != nil { try pair(ownerId, line, token) }
                try sendChanges(line, token)
                // Last, because the rest matters more.
                defer { show() }
                if let list { try copies.fetch(list, for: now.device) { try line.file($0, token: token) } }
            } catch MemberProblem.cutOff {
                wasCutOff = true
                try forget()
                throw MemberProblem.cutOff
            }
            show()
        }
    }

    private func pair(_ ownerId: String, _ line: MemberLine, _ token: String) throws {
        guard var next = file, let secret = next.pair, let proof = next.proof else { return }
        let me = Mac(id: next.device, name: "Device", publicKey: vault.thisMac(syncKey: syncKey.publicKey.x963Representation).publicKey, syncKey: syncKey.publicKey.x963Representation)
        let pairing = pairing ?? Pairing(me: me)
        self.pairing = pairing
        // The Mac shows its card only while it waits for a device.
        guard let data = try line.file("\(ownerId).passrat-mac", token: token), let card = try? JSONDecoder().decode(Card.self, from: data), card.id == ownerId else {
            return try send(pairing.card, secret, line, token)
        }
        pairing.step([card])
        if let match = pairing.matches.first {
            guard let theirs = match.mac.syncKey,
                  HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Serial.message(ownerId, match.mac.publicKey, theirs), using: SymmetricKey(data: secret)) else {
                try forget()
                throw MemberProblem.wrongOwner
            }
            let owner = Owner(id: ownerId, publicKey: match.mac.publicKey, syncKey: theirs)
            // Its keys can't change under the same serial key.
            guard next.first == nil || next.first == owner else { try forget(); throw MemberProblem.wrongOwner }
            number = match.number
            if next.first == nil { next.first = owner; try set(next) }
        } else { number = nil }
        try send(pairing.card, secret, line, token)
    }

    private struct ProvenCard: Encodable {
        let card: Card, proof: Data
        private enum Keys: CodingKey { case proof }
        func encode(to encoder: Encoder) throws {
            try card.encode(to: encoder)
            var more = encoder.container(keyedBy: Keys.self)
            try more.encode(proof, forKey: .proof)
        }
    }

    private func send(_ card: Card, _ secret: Data, _ line: MemberLine, _ token: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(ProvenCard(card: card, proof: Serial.proof(secret, card.id, vault.thisMac(syncKey: syncKey.publicKey.x963Representation).publicKey, syncKey.publicKey.x963Representation)))
        guard data != sentCard else { return }
        try line.put(card: data, token: token)
        sentCard = data
    }

    /// Gives all files that the Worker has for this device.
    private func fetch(_ now: File, _ first: Owner, _ line: MemberLine, _ token: String) throws -> [(name: String, at: Double)] {
        var next = now
        let ending = "_\(next.device).passrat-sync"
        var newest: Vault.Shared?, tooNew = false, seen = tags
        let list = try line.files(token: token)
        // The other Macs of the owner are trusted because an accepted file lists them.
        for owner in [first] + (next.owners ?? []).filter({ $0.id != first.id }) {
            let name = owner.id + ending
            guard let tag = list.first(where: { $0.name == name })?.tag, tags[name] != tag, let data = try line.file(name, token: token) else { continue }
            guard let shared = try unlock(data, from: owner, to: next.device), shared.kind == "member" else { continue }
            guard (shared.format ?? .max) <= 1 else { tooNew = true; continue }
            seen[name] = tag
            // A whole snapshot. The vault refuses one that is older than what it has.
            if let at = shared.at, at > (newest?.at ?? .distantPast) { newest = shared }
        }
        if let newest, try vault.receive(newest, as: next.device) {
            next.owners = newest.owners ?? []
            next.pair = nil; next.proof = nil
            pairing = nil; number = nil
            answered = newest.edits?.answers.isEmpty == false
            try set(next)
        }
        // After saving, so a failed one is fetched again.
        tags = seen
        if files {
            for id in vault.receivedFilesMissing {
                if let data = try line.file("\(id).passrat-file", token: token) { _ = try vault.keep(content: data, of: id) }
            }
        }
        if tooNew { throw MemberProblem.tooNew }
        return list.map { ($0.name, $0.at) }
    }

    /// Leaves the changes for the owner's Macs. Once they were all answered, it leaves an empty list.
    private func sendChanges(_ line: MemberLine, _ token: String) throws {
        guard var file, let owners = file.owners, vault.edits != nil else { return }
        let changes = vault.changesToSend(as: file.device)
        guard changes != sentChanges, !changes.isEmpty || answered || sentChanges != nil else { return }
        let at = max(Date(), file.sentAt?.addingTimeInterval(0.001) ?? .distantPast), plain = try JSONEncoder().encode(ChangeFile.Content(at: at, changes: changes))
        // First, so that no two files have the same time.
        file.sentAt = at
        try set(file)
        var boxes: [String: Data] = [:]
        for owner in owners {
            guard let key = try key(with: owner) else { continue }
            boxes[owner.id] = try AES.GCM.seal(plain, using: key, authenticating: ChangeFile.context(from: file.device, to: owner.id)).combined!
        }
        try line.put(changes: try JSONEncoder().encode(ChangeFile(boxes: boxes)), token: token)
        sentChanges = changes
    }

    private func key(with owner: Owner) throws -> SymmetricKey? {
        guard let theirs = owner.syncKey, let publicKey = try? P256.KeyAgreement.PublicKey(x963Representation: theirs) else { return nil }
        return try syncKey.sharedSecretFromKeyAgreement(with: publicKey)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
    }

    /// Nil when it wasn't made by that Mac for this device.
    private func unlock(_ data: Data, from owner: Owner, to device: String) throws -> Vault.Shared? {
        guard let box = try? AES.GCM.SealedBox(combined: data), let key = try key(with: owner) else { return nil }
        guard let plain = try? AES.GCM.open(box, using: key, authenticating: Data("\(owner.id)>\(device)".utf8)) else { return nil }
        return try? JSONDecoder().decode(Vault.Shared.self, from: plain)
    }

    // MARK: Parts

    private func set(_ next: File) throws {
        try Vault.writePrivate(try JSONEncoder().encode(next), to: url)
        file = next; wasCutOff = false
        show()
    }

    private func forget() throws {
        try vault.forgetReceived()
        // Before the token goes, so it is tried again when it fails.
        try copies.forget()
        tokens.delete()
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        file = nil; pairing = nil; sentCard = nil; sentChanges = nil; answered = false; number = nil; tags = [:]
        show()
    }

    private func show() {
        let state: State = file?.owners != nil ? .joined : file?.ownerId != nil ? .joining(number: number) : wasCutOff ? .cutOff : .none
        let mails = copies.mails
        shownLock.withLock { shown = state; shownMails = mails }
    }
}

/// The real Worker.
public final class WorkerLine: MemberLine {
    private let base: URL, agent: String
    private let session: URLSession

    /// A redirect would send the token to another address.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    public init(base: URL, agent: String) {
        self.base = base; self.agent = agent
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.urlCache = nil
        session = URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }
    deinit { session.finishTasksAndInvalidate() }

    public func redeem(access: Data, device: String) throws -> (token: String, owner: String, proof: Data) {
        struct Answer: Decodable { let token, owner: String; let proof: Data }
        let (_, data) = try send("POST", "redeem", body: try JSONEncoder().encode(["access": access.base64EncodedString(), "device": device]))
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data), UUID(uuidString: answer.owner) != nil else { throw MemberProblem.failed(200) }
        return (answer.token, answer.owner, answer.proof)
    }

    public func files(token: String) throws -> [(name: String, tag: String, at: Double)] {
        struct Answer: Decodable { struct File: Decodable { let name, tag: String; let at: Double? }; let files: [File] }
        let (_, data) = try send("GET", "files", token: token)
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw MemberProblem.failed(200) }
        return answer.files.map { ($0.name, $0.tag, $0.at ?? 0) }
    }

    public func file(_ name: String, token: String) throws -> Data? {
        let (status, data) = try send("GET", "files/\(name)", token: token)
        return status == 404 ? nil : data
    }

    public func put(card: Data, token: String) throws { _ = try send("PUT", "card", token: token, body: card) }

    public func put(changes: Data, token: String) throws {
        // Every other 404 is about a file. This one is a Worker that doesn't know the address.
        guard try send("PUT", "changes", token: token, body: changes).0 != 404 else { throw MemberProblem.oldWorker }
    }

    private func send(_ method: String, _ path: String, token: String? = nil, body: Data? = nil) throws -> (Int, Data) {
        var request = URLRequest(url: base.appendingPathComponent("v1/\(path)"))
        request.httpMethod = method; request.httpBody = body
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let done = DispatchSemaphore(value: 0)
        var result: (Data?, URLResponse?)
        session.dataTask(with: request) { data, response, _ in result = (data, response); done.signal() }.resume()
        done.wait()
        guard let response = result.1 as? HTTPURLResponse, let data = result.0 else { throw MemberProblem.unreachable }
        func says(_ code: String) -> Bool { (try? JSONDecoder().decode([String: String].self, from: data))?["error"] == code }
        switch response.statusCode {
        case 200..<300: return (response.statusCode, data)
        case 404 where says("not_found"): return (404, data)
        // Only the Worker's own answer counts, because this one deletes everything here.
        case 401 where says("cut_off"): throw MemberProblem.cutOff
        case 403 where says("bad_serial"): throw MemberProblem.refused
        case 429: throw MemberProblem.slowDown
        default: throw MemberProblem.failed(response.statusCode)
        }
    }
}

import CryptoKit
import Foundation
import LocalAuthentication

/// A link that opens once. The key is only in the address, after the #, and isn't kept here.
public struct SentLink: Codable, Equatable, Identifiable {
    public let id: String
    /// What was sent, for the person's own list. It never leaves this Mac.
    public let label: String
    public let made, expires: Date
    public internal(set) var opened: Date?
    public internal(set) var cancelled = false
    /// Something went wrong before it was all there, or it was removed in another way.
    public var isOver: Bool { opened != nil || cancelled || expires < Date() }
    /// The same short code as on the admin page, which can't show names.
    public var code: String { String(id.prefix(6)).uppercased() }
}

public enum LinkContent {
    case text(String)
    case file(name: String, data: Data)
}

/// A serial key for one PC of someone else: 16 random bytes, some check characters and the address of the Worker.
struct Serial: Equatable {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    let random: Data
    let host: String

    init(random: Data, host: String) { self.random = random; self.host = host }

    init(host: String) { self.init(random: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }, host: host) }

    /// Reads what someone typed.
    init?(_ text: String) {
        let halves = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@", omittingEmptySubsequences: false)
        guard halves.count == 2, let host = WorkerAddress.host(String(halves[1])) else { return nil }
        var typed = String(halves[0].uppercased().filter { !$0.isWhitespace && $0 != "-" }.map { $0 == "O" ? "0" : $0 == "I" || $0 == "L" ? "1" : $0 })
        guard typed.hasPrefix("PR1") else { return nil }
        typed.removeFirst(3)
        let digits = typed.compactMap { Self.alphabet.firstIndex(of: $0) }
        guard digits.count == 30, typed.count == 30 else { return nil }
        var bits = digits.prefix(26).flatMap { digit in (0..<5).reversed().map { digit >> $0 & 1 } }
        guard bits.suffix(2) == [0, 0] else { return nil }
        bits.removeLast(2)
        let random = Data(stride(from: 0, to: 128, by: 8).map { start in UInt8(bits[start..<start + 8].reduce(0) { $0 << 1 | $1 }) })
        self.init(random: random, host: host)
        guard self.text.dropFirst(4).prefix(35).filter({ $0 != "-" }) == String(digits.map { Self.alphabet[$0] }) else { return nil }
    }

    var text: String {
        func characters(_ data: Data, _ count: Int) -> [Character] {
            let bits = data.flatMap { byte in (0..<8).reversed().map { Int(byte >> $0 & 1) } } + [0, 0]
            return (0..<count).map { at in Self.alphabet[bits[at * 5..<at * 5 + 5].reduce(0) { $0 << 1 | $1 }] }
        }
        let all = characters(random, 26) + characters(Data(SHA256.hash(data: Data("passrat-serial-check-v1".utf8) + random)), 4)
        return "PR1-" + stride(from: 0, to: 30, by: 5).map { String(all[$0..<$0 + 5]) }.joined(separator: "-") + "@" + host
    }

    private func derive(_ info: String) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: random), salt: Data(), info: Data(info.utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }
    var access: Data { derive("passrat-serial-access-v1") }
    var pair: Data { derive("passrat-serial-pair-v1") }
    var id: String { SHA256.hash(data: access).map { String(format: "%02x", $0) }.joined() }

    /// Shows that whoever has these keys also has the serial key.
    static func proof(_ pair: Data, _ id: String, _ publicKey: Data, _ syncKey: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(id, publicKey, syncKey), using: SymmetricKey(data: pair)))
    }
    static func message(_ id: String, _ publicKey: Data, _ syncKey: Data) -> Data {
        var out = Data()
        for part in [Data("passrat-card-v1".utf8), Data(id.utf8), publicKey, syncKey] {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(part)
        }
        return out
    }
}

/// The Worker in the person's Cloudflare account that hands out one-time links and serves other people's PCs.
public enum WorkerAddress {
    public static func host(_ text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("https://") { text.removeFirst(8) }
        while text.hasSuffix("/") { text.removeLast() }
        guard text.count <= 200, text.range(of: "^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", options: .regularExpression) != nil else { return nil }
        return text
    }
}

/// A serial key that was made on this Mac and isn't finished yet.
struct WaitingSerial: Codable, Equatable {
    let id, name: String
    let shared: Set<String>
    let made, expires: Date
    /// Checks that the PC has the serial key. The serial key itself isn't kept.
    let pair: Data
    var device: String?
    /// Whether the device may change what it gets.
    var edits: Bool?
}

public struct SerialState: Equatable, Identifiable {
    public let id, name: String
    public let expires: Date
    /// A PC used it.
    public let used: Bool
    /// The number both screens should show, once the PC proved that it has the serial key.
    public let number: String?
    /// The owner didn't take the sign-up inbox out when they made the key.
    public let readsMail: Bool
    public var code: String { String(id.prefix(6)).uppercased() }
}

extension Sharing {
    static let pcEnding = "passrat-pc"
    private struct LinkFile: Codable { let expires: Int }
    private struct SerialFile: Codable { let expires: Int; let owner: String; let macs: [String]; let proof: Data }
    private struct UsedFile: Codable { let device: String }
    private struct OpenedFile: Codable { let at: Int }
    private struct Proof: Codable { let proof: Data }

    // MARK: Worker

    public var worker: String? { lock.withLock { settings?.worker } }

    public func setWorker(_ host: String?) throws {
        try lock.withLock {
            guard var next = settings, next.now == .cloud else { throw StoreProblem.needsCloud }
            next.worker = host
            try set(next)
        }
    }

    func online() throws -> (store: SyncStore, host: String) {
        guard let settings, settings.now == .cloud else { throw StoreProblem.needsCloud }
        guard let host = settings.worker else { throw StoreProblem.noWorker }
        return (try store(.cloud), host)
    }

    // MARK: One-time links

    /// Encrypts here, uploads, and gives the address. Nothing else ever has the key.
    public func makeLink(_ content: LinkContent, label: String, lasts: TimeInterval) throws -> String {
        try lock.withLock {
            let (store, host) = try online(), key = SymmetricKey(size: .bits256)
            let id = SymmetricKey(size: .bits128).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
            var head: [String: String], body: Data
            switch content {
            case .text(let text): head = ["kind": "text"]; body = Data(text.utf8)
            case .file(let name, let data): head = ["kind": "file", "name": name]; body = data
            }
            guard !body.isEmpty else { throw StoreProblem.emptyLink }
            guard body.count <= Vault.largestFile else { throw PassRatError.fileTooLarge }
            let start = try JSONEncoder().encode(head), size = withUnsafeBytes(of: UInt32(start.count).bigEndian) { Data($0) }
            let box = try AES.GCM.seal(size + start + body, using: key, authenticating: Data("passrat-link-v1 \(id)".utf8)).combined!
            let link = SentLink(id: id, label: label, made: Date(), expires: Date().addingTimeInterval(lasts))
            // In the list first, so a link that is only half there can still be cancelled.
            try keep(links: sentLinks + [link])
            try store.write("link-\(id).bin", box)
            guard try store.read("link-\(id).bin") == box else { throw StoreProblem.notArrived }
            try store.write("link-\(id).json", try JSONEncoder().encode(LinkFile(expires: Int(link.expires.timeIntervalSince1970))))
            let text = key.withUnsafeBytes { Data($0) }.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return "https://\(host)/l/\(id)#\(text)"
        }
    }

    public func cancelLink(id: String) throws {
        try lock.withLock {
            var links = sentLinks
            guard let index = links.firstIndex(where: { $0.id == id }) else { return }
            let store = try store(.cloud)
            try store.delete("link-\(id).json"); try store.delete("link-\(id).bin")
            // Opened just before is something the person needs to know.
            if let opened = try read(OpenedFile.self, "opened-\(id).json", store) { links[index].opened = Date(timeIntervalSince1970: TimeInterval(opened.at)) } else { links[index].cancelled = true }
            try keep(links: links)
        }
    }

    /// The links made on this Mac, newest first. Asks the bucket which ones were opened.
    public func links() throws -> [SentLink] {
        try lock.withLock {
            var links = sentLinks.filter { $0.made > Date().addingTimeInterval(-30 * 86400) }
            if settings?.now == .cloud, links.contains(where: { !$0.isOver }) {
                let store = try store(.cloud)
                for index in links.indices where links[index].opened == nil && !links[index].cancelled && links[index].expires > Date() {
                    if let opened = try read(OpenedFile.self, "opened-\(links[index].id).json", store) { links[index].opened = Date(timeIntervalSince1970: TimeInterval(opened.at)) }
                    // Cancelled on the admin page.
                    else if try !store.has("link-\(links[index].id).json"), try !store.has("opened-\(links[index].id).json") { links[index].cancelled = true }
                }
            }
            if links != sentLinks { try keep(links: links) }
            return links.reversed()
        }
    }

    private var linksURL: URL { settingsURL.deletingLastPathComponent().appendingPathComponent("links.json") }
    private var sentLinks: [SentLink] { (try? Data(contentsOf: linksURL)).flatMap { try? JSONDecoder().decode([SentLink].self, from: $0) } ?? [] }
    private func keep(links: [SentLink]) throws { try Vault.writePrivate(try JSONEncoder().encode(links), to: linksURL) }
    private func read<T: Decodable>(_ type: T.Type, _ name: String, _ store: SyncStore) throws -> T? { try store.read(name).flatMap { try? JSONDecoder().decode(type, from: $0) } }

    // MARK: Serial keys

    /// Makes a serial key for one PC. It opens nothing by itself: the PC still has to be approved on this Mac.
    public func makeSerial(name: String, shared: Set<String>, edits: Bool, lasts: TimeInterval = 7 * 86400) throws -> String {
        try lock.withLock {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines), (store, host) = try online()
            guard Project.isName(name) else { throw PassRatError.badPersonName }
            let serial = Serial(host: host), expires = Date().addingTimeInterval(lasts)
            try keep(serials: waitingSerials + [WaitingSerial(id: serial.id, name: name, shared: shared, made: Date(), expires: expires, pair: serial.pair, edits: edits)])
            let file = SerialFile(expires: Int(expires.timeIntervalSince1970), owner: me.id, macs: [me.id] + vault.macs.map(\.id), proof: Serial.proof(serial.pair, me.id, me.publicKey, me.syncKey!))
            try store.write("serial-\(serial.id).json", try JSONEncoder().encode(file))
            show(serials: waitingSerials)
            return serial.text
        }
    }

    public func cancelSerial(id: String) throws {
        try lock.withLock {
            guard let serial = waitingSerials.first(where: { $0.id == id }) else { return }
            try end(serial, in: try store(.cloud))
            try keep(serials: waitingSerials.filter { $0.id != id })
            show(serials: waitingSerials)
        }
    }

    /// The person compared the number with the one on the PC, and approved.
    public func approve(serial id: String, number: String, context: LAContext) throws {
        try lock.withLock {
            guard let serial = waitingSerials.first(where: { $0.id == id }), let match = match(for: serial), match.number == number, let syncKey = match.mac.syncKey,
                  !vault.macs.contains(where: { $0.id == match.mac.id }) else { throw PassRatError.notPaired }
            try vault.setPerson(id: match.mac.id, name: serial.name, publicKey: match.mac.publicKey, syncKey: syncKey, shared: serial.shared, edits: serial.edits == true, context: context)
            try keep(serials: waitingSerials.filter { $0.id != id })
        }
        sync()
    }

    /// Cuts a PC off at the Worker. Any of the person's Macs can do it.
    func cutOff(_ device: String) throws {
        guard settings?.now == .cloud else { return }
        let store = try store(.cloud)
        for name in try store.names() where name.hasPrefix("used-") && name.hasSuffix(".json") {
            guard try read(UsedFile.self, name, store)?.device == device else { continue }
            try store.delete("serial-" + name.dropFirst(5)); try store.delete(name)
        }
        try store.delete("\(device).\(Self.pcEnding)")
        try store.delete("\(device).\(ChangeFile.ending)")
    }

    private func end(_ serial: WaitingSerial, in store: SyncStore) throws {
        try store.delete("serial-\(serial.id).json"); try store.delete("used-\(serial.id).json")
        if let device = serial.device { try store.delete("\(device).\(Self.pcEnding)") }
    }

    /// The match belongs to this serial key only when the PC proves that it has it.
    private func match(for serial: WaitingSerial) -> Pairing.Match? {
        guard let device = serial.device, let proof = proofs[device], let match = pairing?.matches.first(where: { $0.mac.id == device }), let syncKey = match.mac.syncKey,
              HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Serial.message(device, match.mac.publicKey, syncKey), using: SymmetricKey(data: serial.pair)) else { return nil }
        return match
    }

    /// Looks for PCs that used a serial key, and gives their pairing cards.
    func lookForPCs(in store: SyncStore) throws -> [Card] {
        var serials = waitingSerials, cards: [Card] = []
        guard !serials.isEmpty, settings?.now == .cloud else { return [] }
        for index in serials.indices {
            if serials[index].device == nil, let used = try read(UsedFile.self, "used-\(serials[index].id).json", store), UUID(uuidString: used.device) != nil,
               used.device != me.id, !vault.macs.contains(where: { $0.id == used.device }), !serials.contains(where: { $0.device == used.device }) { serials[index].device = used.device }
            guard let device = serials[index].device, let data = try store.read("\(device).\(Self.pcEnding)"), data.count < 100_000,
                  let card = try? JSONDecoder().decode(Card.self, from: data), card.id == device, card.name.count <= 80, Vault.isShowable(card.name) else { continue }
            proofs[device] = (try? JSONDecoder().decode(Proof.self, from: data))?.proof
            cards.append(card)
        }
        // Cancelled on the admin page.
        for serial in serials where serial.device == nil { if try !store.has("serial-\(serial.id).json") { serials.removeAll { $0.id == serial.id } } }
        for serial in serials where serial.device == nil && serial.expires < Date() { try end(serial, in: store) }
        serials.removeAll { $0.device == nil && $0.expires < Date() }
        if serials != waitingSerials { try keep(serials: serials) }
        return cards
    }

    func showSerials() { show(serials: waitingSerials) }
    private func show(serials: [WaitingSerial]) {
        let states = serials.map { SerialState(id: $0.id, name: $0.name, expires: $0.expires, used: $0.device != nil, number: match(for: $0)?.number, readsMail: !$0.shared.contains(Sharing.noMailbox)) }
        tell { $0.serials = states }
    }

    private var serialsURL: URL { settingsURL.deletingLastPathComponent().appendingPathComponent("serials.json") }
    var waitingSerials: [WaitingSerial] { (try? Data(contentsOf: serialsURL)).flatMap { try? JSONDecoder().decode([WaitingSerial].self, from: $0) } ?? [] }
    private func keep(serials: [WaitingSerial]) throws { try Vault.writePrivate(try JSONEncoder().encode(serials), to: serialsURL) }
}

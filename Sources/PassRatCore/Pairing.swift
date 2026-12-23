import CryptoKit
import Foundation

/// Lets two Macs swap public keys through a folder, without trusting the folder.
///
/// Both Macs end up showing the same six-digit number only if nobody swapped a key on the way. The Mac
/// with the lower id first writes down a fingerprint of its keys and a secret random value, the other
/// answers with its own, and only then does the first one show what the fingerprint stood for. Someone
/// who controls the folder has to pick their keys before they can know the number, so trying many keys
/// until the number fits doesn't work. They get one guess in a million.
struct Card: Codable, Equatable {
    struct Values: Codable, Equatable { let publicKey: Data; let syncKey: Data; let random: Data }
    struct Answer: Codable, Equatable { let fingerprint: Data; let values: Values }

    let id: String
    let name: String
    /// Each entry is for one other Mac, under its id.
    var fingerprints: [String: Data] = [:]
    var answers: [String: Answer] = [:]
    var reveals: [String: Values] = [:]
}

final class Pairing {
    struct Match: Equatable { let mac: Mac; let number: String }

    private struct Session {
        let random = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var theirFingerprint: Data?
        var theirs: Card.Values?
    }

    private let me: Mac
    private var sessions: [String: Session] = [:]
    private(set) var card: Card
    private(set) var matches: [Match] = []

    init(me: Mac) { self.me = me; card = Card(id: me.id, name: me.name) }

    /// Takes in the other Macs' cards and updates this Mac's own.
    func step(_ others: [Card]) {
        matches = others.compactMap { me.id < $0.id ? lead($0) : follow($0) }
        // A Mac that left starts from scratch when it comes back.
        for id in sessions.keys where !others.contains(where: { $0.id == id }) { forget(id) }
    }

    private func lead(_ other: Card) -> Match? {
        var session = sessions[other.id] ?? Session()
        let mine = fingerprint(session, for: other.id)
        if let answer = other.answers[me.id], answer.fingerprint == mine {
            // Only the first answer counts. A second one means someone may be trying their luck.
            if let first = session.theirs, first != answer.values {
                forget(other.id)
                session = Session()
            } else { session.theirs = answer.values }
        }
        sessions[other.id] = session
        card.fingerprints[other.id] = fingerprint(session, for: other.id)
        guard let theirs = session.theirs else { return nil }
        card.reveals[other.id] = values(session)
        return match(other, theirs, number: Self.number(me.id, me.name, values(session), other.id, other.name, theirs))
    }

    private func follow(_ other: Card) -> Match? {
        guard let fingerprint = other.fingerprints[me.id] else { return nil }
        var session = sessions[other.id] ?? Session()
        if session.theirFingerprint != fingerprint { session = Session(); session.theirFingerprint = fingerprint }
        sessions[other.id] = session
        card.answers[other.id] = Card.Answer(fingerprint: fingerprint, values: values(session))
        guard let theirs = other.reveals[me.id],
              Self.fingerprint(other.id, other.name, theirs, for: me.id) == fingerprint else { return nil }
        return match(other, theirs, number: Self.number(other.id, other.name, theirs, me.id, me.name, values(session)))
    }

    private func match(_ other: Card, _ values: Card.Values, number: String) -> Match? {
        for key in [values.publicKey, values.syncKey] {
            guard (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil else { return nil }
        }
        return Match(mac: Mac(id: other.id, name: other.name, publicKey: values.publicKey, syncKey: values.syncKey), number: number)
    }

    private func forget(_ id: String) {
        sessions[id] = nil; card.fingerprints[id] = nil; card.answers[id] = nil; card.reveals[id] = nil
    }

    private func values(_ session: Session) -> Card.Values {
        Card.Values(publicKey: me.publicKey, syncKey: me.syncKey ?? Data(), random: session.random)
    }

    private func fingerprint(_ session: Session, for other: String) -> Data { Self.fingerprint(me.id, me.name, values(session), for: other) }

    static func fingerprint(_ id: String, _ name: String, _ values: Card.Values, for other: String) -> Data {
        hash("passrat-pairing-v1", [Data(id.utf8), Data(name.utf8), values.publicKey, values.syncKey, values.random, Data(other.utf8)])
    }

    static func number(_ lead: String, _ leadName: String, _ a: Card.Values, _ follow: String, _ followName: String, _ b: Card.Values) -> String {
        let digest = hash("passrat-number-v1", [Data(lead.utf8), Data(leadName.utf8), a.publicKey, a.syncKey, a.random,
                                                Data(follow.utf8), Data(followName.utf8), b.publicKey, b.syncKey, b.random])
        let digits = String(format: "%06d", Int(digest.prefix(6).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000))
        return "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    private static func hash(_ purpose: String, _ parts: [Data]) -> Data {
        var hash = SHA256()
        for part in [Data(purpose.utf8)] + parts {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: part)
        }
        return Data(hash.finalize())
    }
}

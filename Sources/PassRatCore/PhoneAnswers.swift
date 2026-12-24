import CryptoKit
import Foundation

// Questions from agents, answered on a phone that gets alerts. The Mac leaves the open questions in the bucket for the phone,
// and the phone leaves its answer there. The Worker passes both on and can read neither. The Mac only takes an answer that the
// phone signed with a passkey, after Face ID or the like, for exactly this question and this option.

/// What the phone shows. An answer is plain text for the agent. It opens nothing in PassRat.
public struct PhoneQuestion: Codable, Equatable {
    public let id, agent, topic, text: String
    public let options: [String]
    public init(id: String, agent: String, topic: String, text: String, options: [String]) { self.id = id; self.agent = agent; self.topic = topic; self.text = text; self.options = options }
}

/// The key the phone signs its answers with. It comes with the phone, under the number the person compared. For another one, the phone is added again.
public struct PhonePasskey: Codable, Equatable {
    let credential, publicKey: Data
    var isSound: Bool { (1...1023).contains(credential.count) && (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil }
}

public struct PhoneAnswer: Equatable {
    public let question, option, phone: String
}

extension Phone {
    func derive(_ info: String) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: Data(), info: Data(info.utf8), outputByteCount: 32) }
    /// Names its files in the bucket. Only this Mac, the phone and the Worker know it, and it doesn't give the key away.
    var mailbox: String { derive("passrat-phone-mail-v1").withUnsafeBytes { $0.prefix(16).map { String(format: "%02x", $0) }.joined() } }
    var questionsFile: String { "ask-\(mailbox).bin" }
    func answerFile(_ question: String) -> String { "reply-\(mailbox)-\(question).bin" }

    /// Without a passkey it only gets alerts and shows the questions.
    public var canAnswer: Bool { passkey != nil }

    /// What the passkey signs, so an answer can't be moved to another phone, question or option.
    func challenge(_ question: PhoneQuestion, _ option: String) -> Data {
        let parts = ([id, question.id, question.agent, question.topic, question.text, option] + question.options).map { Data(SHA256.hash(data: Data($0.utf8))) }
        return Data(SHA256.hash(data: parts.reduce(Data("passrat-phone-answer-v1".utf8), +)))
    }

    private struct Reply: Decodable { let option: String; let client, data, signature: Data }
    private struct Client: Decodable { let type, challenge, origin: String; let crossOrigin: Bool? }

    /// One of the question's own options. Nil for anything that isn't an answer from this phone to this question.
    func read(_ box: Data, for question: PhoneQuestion) -> String? {
        guard let passkey, box.count <= 8192, let sealed = try? AES.GCM.SealedBox(combined: box),
              let plain = try? AES.GCM.open(sealed, using: derive("passrat-phone-answer-v1"), authenticating: Data("passrat-phone-answer-v1 \(id) \(question.id)".utf8)),
              let reply = try? JSONDecoder().decode(Reply.self, from: plain), question.options.contains(reply.option) else { return nil }
        guard let client = try? JSONDecoder().decode(Client.self, from: reply.client), client.type == "webauthn.get", client.origin == "https://\(host)", client.crossOrigin != true,
              client.challenge == challenge(question, reply.option).webBase64,
              // The page's address, then the flags for "someone is there" and "Face ID, Touch ID or the passcode was right".
              reply.data.count >= 37, reply.data.prefix(32) == Data(SHA256.hash(data: Data(host.utf8))), reply.data[reply.data.startIndex + 32] & 5 == 5,
              let signer = try? P256.Signing.PublicKey(x963Representation: passkey.publicKey), let signature = try? P256.Signing.ECDSASignature(derRepresentation: reply.signature),
              signer.isValidSignature(signature, for: reply.data + Data(SHA256.hash(data: reply.client))) else { return nil }
        return reply.option
    }
}

extension Phones {
    private struct Open: Encodable { let questions: [PhoneQuestion] }

    /// Leaves the open questions for every phone, or nothing when none is open. Call it after each change.
    /// It waits for the network, so don't call it on the main thread.
    public func publish(_ questions: [PhoneQuestion], store: SyncStore) throws {
        for phone in all {
            if questions.isEmpty { try store.delete(phone.questionsFile) } else { try leave(questions, for: phone, store: store) }
        }
    }

    func leave(_ questions: [PhoneQuestion], for phone: Phone, store: SyncStore) throws {
        let box = try AES.GCM.seal(try JSONEncoder().encode(Open(questions: questions)), using: phone.derive("passrat-phone-ask-v1"), authenticating: Data("passrat-phone-ask-v1 \(phone.id)".utf8))
        try store.write(phone.questionsFile, box.combined!)
    }

    /// The answers that came in for these open questions, at most one for each. It waits for the network too.
    public func answers(to questions: [PhoneQuestion], store: SyncStore) throws -> [PhoneAnswer] {
        var found: [PhoneAnswer] = []
        for question in questions {
            for phone in all {
                guard let box = try store.read(phone.answerFile(question.id)) else { continue }
                // Before it counts, so that it can't count twice.
                try store.delete(phone.answerFile(question.id))
                guard !found.contains(where: { $0.question == question.id }), let option = phone.read(box, for: question) else { continue }
                found.append(PhoneAnswer(question: question.id, option: option, phone: phone.name))
            }
        }
        return found
    }
}

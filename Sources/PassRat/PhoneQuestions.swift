import Foundation
import PassRatCore

/// Shows the open questions on the phones that get alerts, and takes the answers they sign.
/// The click check of the panel doesn't apply here: the phone's passkey takes its place, and `Phones.answers` checks it.
final class PhoneQuestions {
    private let phones: Phones
    private let book: QuestionBook
    private let log: ActivityLog
    private let store: () throws -> SyncStore
    private let queue = DispatchQueue(label: "phone questions")
    private var left: (questions: [PhoneQuestion], phones: [String])?
    private var since = Date()
    private var next: DispatchWorkItem?

    init(_ phones: Phones, _ book: QuestionBook, _ log: ActivityLog, store: @escaping () throws -> SyncStore) { self.phones = phones; self.book = book; self.log = log; self.store = store }

    /// After any change of the questions or the phones.
    func changed() { queue.async { [self] in since = Date(); step() } }

    /// Looks again while a question is open, or while the phones still show an old list. Less often after ten minutes.
    private func step() {
        next?.cancel(); next = nil
        guard look() else { return }
        let item = DispatchWorkItem { [weak self] in self?.step() }
        next = item
        queue.asyncAfter(deadline: .now() + (Date().timeIntervalSince(since) < 600 ? 5 : 30), execute: item)
    }

    /// Whether to look again.
    func look() -> Bool {
        let ids = phones.all.map(\.id)
        guard !ids.isEmpty else { left = nil; return false }
        do {
            let store = try store()
            var open = questions
            let found = open.isEmpty ? [] : try phones.answers(to: open, store: store)
            for answer in found where book.answer(answer.question, answer.option) {
                log.add(Activity(agent: open.first { $0.id == answer.question }?.agent ?? "", what: "Question answered on \(answer.phone)", ok: true))
            }
            open = questions
            if left?.questions != open || left?.phones != ids { try phones.publish(open, store: store); left = (open, ids) }
            return !open.isEmpty
        } catch { return true } // no connection right now
    }

    private var questions: [PhoneQuestion] { book.all.map { PhoneQuestion(id: $0.id, agent: $0.agent, topic: $0.topic, text: $0.text, options: $0.options) } }
}

import LocalAuthentication
import PassRatCore

/// After one Touch ID, what the person does themselves doesn't ask again for 24 hours: filling from Chrome, showing, copying,
/// and adding things to the vault. It keeps the approval, not the passwords. Nothing an agent wants to use goes through here. An agent
/// can start an import, but the person clicks it, and it only adds.
final class Unlock {
    static let hours = 24
    /// Approvals being asked for, and the work that follows.
    static let working = Counter()
    private let lock = NSLock()
    private var held: LAContext?
    private var until: UInt64 = 0
    private(set) var ends: Date?
    /// Called on any thread when it opens or closes.
    var changed: (() -> Void)?

    // For tests, which can't touch a sensor or wait a day.
    var now: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) } // keeps counting during sleep, and nobody can set it back
    var patience: TimeInterval = 120
    var ask: ((LAContext, String) -> Bool)?
    private func touch(_ context: LAContext, _ reason: String) -> Bool {
        let done = DispatchSemaphore(value: 0)
        var approved = false
        Surroundings.approve(context, reason) { approved = $0; done.signal() }
        if done.wait(timeout: .now() + patience) == .timedOut { context.invalidate(); done.wait() }
        return approved
    }

    private var current: LAContext? { lock.withLock { now() < until ? held : nil } }
    var isOpen: Bool { current != nil }

    /// Runs `work` with an approval. Asks only when there is none, or when `fresh` says the person has to be there right now.
    /// Not for the main thread, because it waits.
    func with<T>(_ reason: String, fresh: Bool = false, _ work: (LAContext) throws -> T) throws -> T {
        try Self.working.during { try ask(for: reason, fresh, work) }
    }

    private func ask<T>(for reason: String, _ fresh: Bool, _ work: (LAContext) throws -> T) throws -> T {
        if !fresh, let current {
            do { return try work(current) } catch let error as PassRatError { throw error } catch { close() } // macOS ended it earlier: ask again
        }
        let context = LAContext()
        context.localizedReason = reason
        guard (ask ?? touch)(context, reason) else { throw PassRatError.notApproved }
        let result = try work(context)
        // From here on it may never put up a question by itself, which would show an old reason. Then it fails, and this asks again.
        context.interactionNotAllowed = true
        lock.withLock {
            held = context
            until = now() + UInt64(Self.hours) * 3_600_000_000_000
            ends = Date().addingTimeInterval(TimeInterval(Self.hours) * 3600)
        }
        changed?()
        return result
    }

    /// The same for a window: works away from the main thread, then reports what went wrong on it.
    func approve(_ reason: String, _ work: @escaping (LAContext) throws -> Void, done: @escaping (String?) -> Void) {
        DispatchQueue.global().async { [self] in
            var problem: String?
            do { try with(reason, work) } catch { problem = (error as? PassRatError)?.localizedDescription ?? "That did not work. Nothing was changed on this Mac." }
            DispatchQueue.main.async { done(problem) }
        }
    }

    func close() {
        let old = lock.withLock { let old = held; held = nil; until = 0; ends = nil; return old }
        old?.invalidate()
        if old != nil { changed?() }
    }
}

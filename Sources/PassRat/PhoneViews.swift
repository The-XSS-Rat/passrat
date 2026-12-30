import AppKit
import PassRatCore
import SwiftUI

/// Alerts the phone about something that waits, but only when nobody is using the Mac. At the Mac, the window itself is enough.
final class PhoneBell {
    enum Outcome: Equatable { case seen, later, reached, failed(String), off }
    static let quiet: TimeInterval = 30, gap: TimeInterval = 60
    /// Rings every phone. Nothing means that at least one push service took the alert, otherwise it says what went wrong.
    private let ring: (PhoneAlert) -> String?
    private let hasPhones: () -> Bool
    private var last: [PhoneAlert: Date] = [:]
    private let lock = NSLock()
    var now: () -> Date = { Date() }
    /// How long nobody touched the keyboard, mouse or trackpad.
    var idle: () -> TimeInterval = { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) }
    var pause: () -> Void = { sleep(1) }

    init(hasPhones: @escaping () -> Bool, ring: @escaping (PhoneAlert) -> String?) { self.hasPhones = hasPhones; self.ring = ring }
    convenience init(_ phones: Phones) {
        self.init(hasPhones: { !phones.all.isEmpty }) { alert in
            let count = phones.all.count, problems = phones.alert(alert)
            return problems.count < count ? nil : problems.first?.problem.localizedDescription ?? "No phone gets alerts."
        }
    }

    var isOn: Bool { hasPhones() }

    /// Ends when the phone was alerted, when nothing waits any more, or after `most` seconds. Not for the main thread.
    func wait(_ alert: PhoneAlert, atMost most: TimeInterval = .infinity, while waiting: () -> Bool) -> Outcome {
        guard hasPhones() else { return .off }
        let start = now()
        while waiting() {
            let passed = now().timeIntervalSince(start)
            if passed >= Self.quiet, idle() >= Self.quiet, claim(alert) { return ring(alert).map { .failed($0) } ?? .reached }
            if passed >= most { return .later }
            pause()
        }
        return .seen
    }

    func watch(_ alert: PhoneAlert, while waiting: @escaping () -> Bool) {
        guard hasPhones() else { return }
        Thread.detachNewThread { [self] in _ = wait(alert, while: waiting) }
    }

    /// An agent that keeps asking can't keep the phone ringing.
    private func claim(_ alert: PhoneAlert) -> Bool {
        lock.withLock {
            if let before = last[alert], now().timeIntervalSince(before) < Self.gap { return false }
            last[alert] = now()
            return true
        }
    }
}

/// The phones that get alerts, as the windows see them.
final class PhoneModel: ObservableObject {
    @Published private(set) var all: [Phone] = [] { didSet { if all.map(\.id) != oldValue.map(\.id) { changed?() } } }
    var changed: (() -> Void)?
    /// The address in the QR code, while one waits for a phone.
    @Published private(set) var code: String?
    /// Shown here and on the phone.
    @Published private(set) var number: String?
    @Published private(set) var busy = false
    @Published var note = ""
    private let phones: Phones
    private let place: () throws -> (store: SyncStore, host: String)
    private let queue = DispatchQueue(label: "phones")
    private var looking = false

    init(_ phones: Phones, place: @escaping () throws -> (store: SyncStore, host: String)) { self.phones = phones; self.place = place; all = phones.all }

    func makeCode(_ name: String) { run { [self] in let (store, host) = try place(), code = try phones.invite(name: name, host: host, store: store).address; return { self.code = code } } }

    /// Every few seconds, while the window with the code is open.
    func look() {
        guard code != nil, number == nil, !busy, !looking else { return }
        guard phones.waiting != nil else { code = nil; note = PhoneProblem.tooOld.localizedDescription; return }
        looking = true
        queue.async { [self] in
            var match: PhoneMatch?, problem: PhoneProblem?
            do { match = try phones.look(store: place().store) } catch let error as PhoneProblem { problem = error } catch {} // no connection right now
            DispatchQueue.main.async { [self] in
                looking = false
                guard code != nil else { return }
                number = match?.number
                if let problem { code = nil; note = problem.localizedDescription }
            }
        }
    }

    func allow(_ name: String, _ done: @escaping () -> Void) {
        guard let number else { return }
        var problem: Error?
        busy = true; note = ""
        withApproval("send alerts to \(name). Both should show \(number)", { [phones, place] _ in
            do { try phones.approve(number: number, store: place().store) } catch { problem = error }
        }) { [weak self] refused in
            guard let self else { return }
            let before = self.all
            self.busy = false; self.all = self.phones.all
            if let refused { self.note = refused; return }
            // The phone is saved before its first alert goes out.
            if self.all != before { self.end(); self.note = problem.map { "\(name) is added, but its first alert didn't go out. \($0.localizedDescription)" } ?? "\(name) gets alerts now. The first one is on its way."; done() } else {
                self.code = nil; self.number = nil
                self.note = problem?.localizedDescription ?? "That did not work."
            }
        }
    }

    /// The window with the code was closed.
    func stop() {
        guard code != nil || phones.waiting != nil else { return }
        end()
        queue.async { [phones, place] in if let store = try? place().store { try? phones.cancel(store: store) } }
    }
    private func end() { code = nil; number = nil }

    func remove(_ phone: Phone) { run { [self] in try phones.remove(id: phone.id, store: try? place().store); return { self.note = "\(phone.name) gets no more alerts from this Mac." } } }

    func test() {
        run { [self] in
            let problems = phones.alert(.hello)
            return { self.note = problems.isEmpty ? "Sent. The alert should show within a few seconds." : problems.map { "\($0.phone.name): \($0.problem.localizedDescription)" }.joined(separator: "\n") }
        }
    }

    private func run(_ work: @escaping () throws -> () -> Void) {
        busy = true; note = ""
        queue.async { [self] in
            var then: () -> Void
            do { then = try work() } catch { let text = error.localizedDescription; then = { self.note = text } }
            DispatchQueue.main.async { [self] in busy = false; all = phones.all; then() }
        }
    }
}

/// Under Devices.
struct PhoneBox: View {
    @ObservedObject var model: PhoneModel
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Phone alerts").font(.headline)
                Spacer()
                if !model.all.isEmpty { Button("Send Test Alert", action: model.test) }
                Button("Add Phone…", action: add)
            }
            if model.all.isEmpty { words("Get an alert on your phone when Claude or a device waits for you and you aren't at this Mac.").foregroundStyle(.secondary) }
            ForEach(model.all) { phone in
                HStack {
                    Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(.secondary)
                    Text(phone.name)
                    Text("since \(phone.added.formatted(date: .abbreviated, time: .omitted))\(phone.canAnswer ? ", can answer questions" : "")").foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove") { model.remove(phone) }
                }
            }
            if !model.note.isEmpty { words(model.note).foregroundStyle(.secondary) }
        }.padding(12).disabled(model.busy)
    }
}

/// Adds a phone. In its own window, which stays out of screenshots, because the code is a secret.
struct AddPhoneView: View {
    @ObservedObject var model: PhoneModel
    let close: () -> Void
    @State var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let number = model.number {
                Text("Is this your phone?").font(.headline)
                Text(number).font(.largeTitle.monospacedDigit()).frame(maxWidth: .infinity)
                words("Allow it only when \(name) shows the same number.").foregroundStyle(.secondary)
            } else if let address = model.code {
                Text("Scan this with \(name)").font(.headline)
                if let code = qrCode(address) {
                    Image(nsImage: code).interpolation(.none).resizable().frame(width: 240, height: 240).padding(12).background(.white, in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity).accessibilityLabel("QR code for phone alerts")
                }
                words("iPhone: scan it with the Camera app and tap Copy Code on the page. Then tap Share, Add to Home Screen. Open PassRat Alerts from your Home Screen and tap Paste Code.")
                words("Android: scan it and open the page in Chrome.")
                words("Then tap Turn On Alerts on the phone. A number appears here. The code works for one phone, for 15 minutes.").foregroundStyle(.secondary)
            } else {
                Text("Alerts on a phone").font(.headline)
                TextField("Name", text: $name, prompt: Text("My iPhone"))
                words("An alert only says that something waits for you, never a question, name or password. You can answer Claude's questions on the phone, after Face ID or your fingerprint. Everything else stays on this Mac. It works while this Mac is awake and PassRat is open. PassRat sends nothing while you use the Mac.").foregroundStyle(.secondary)
            }
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                if model.number != nil { Button("Allow…") { model.allow(name, close) }.keyboardShortcut(.defaultAction) } else if model.code == nil {
                    Button("Make QR Code") { model.makeCode(name) }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(20).roomy().disabled(model.busy)
        .onReceive(Timer.publish(every: Surroundings.pause(3), on: .main, in: .common).autoconnect()) { _ in model.look() }
    }
}

import AppKit
import PassRatCore
import SwiftUI

/// A question from an agent. It has nothing to do with the vault: an answer is plain text and opens nothing.
struct Question: Codable, Equatable, Identifiable {
    let id, agent, topic, text: String
    let options: [String]
    let at: Date
    /// Opens the thread in Claude.
    var link: URL?

    /// Only the address of a chat, session or project thread that exists, because the agent makes the link and the button
    /// calls it a thread. No other page on claude.ai, such as an artifact, settings or a new chat with text in it.
    static func link(_ text: String) -> URL? {
        let shapes = ["claude://claude\\.ai/epitaxy/local_[A-Za-z0-9-]{1,80}", "https://claude\\.ai/chat/[A-Za-z0-9-]{1,80}", "https://claude\\.ai/code/session_[A-Za-z0-9]{1,80}",
                      "https://claude\\.ai/code/project/chan_[A-Za-z0-9]{1,80}(\\?thread=cmsg_[A-Za-z0-9]{1,80})?"]
        guard text.range(of: "\\A(?:\(shapes.joined(separator: "|")))\\z", options: .regularExpression) != nil else { return nil }
        return URL(string: text)
    }

    /// Only tells the person something. There is nothing to choose.
    var isNote: Bool { options.isEmpty }

    /// The person must see all of what they answer, so nothing too long is shown.
    static func fits(text: String, topic: String) -> Bool { (1...500).contains(text.count) && (1...80).contains(topic.count) }
    static func fits(options: [String]) -> Bool { (2...5).contains(options.count) && Set(options).count == options.count && options.allSatisfy { (1...120).contains($0.count) } }
    /// Also checked for what was on disk, which another program could have changed.
    var isShowable: Bool {
        (link.map { Self.link($0.absoluteString) != nil } ?? true) && Self.fits(text: text, topic: topic) && (isNote || Self.fits(options: options)) && (1...100).contains(agent.count)
            && ([agent, topic, text] + options).allSatisfy { $0.unicodeScalars.allSatisfy(Vault.isPlain) }
    }
}

/// Open questions are kept on disk, so that they survive an update. Answers are only in memory: a file could be changed by
/// another program. An answer goes an hour after it was first read.
/// Whoever has a question's random id can read its answer. Only `answer` sets one, and no request leads there.
final class QuestionBook {
    enum State: Equatable { case open, answered(String), dismissed, gone }
    static let most = 10, lasts: TimeInterval = 24 * 3600
    private var open: [Question] = []
    private var done: [String: (state: State, until: Date)] = [:]
    private let url: URL?
    private let lock = NSLock()
    var now: () -> Date = { Date() }
    var changed: (() -> Void)?
    var added: ((Question) -> Void)?

    init(directory: URL? = nil) {
        url = directory?.appendingPathComponent("questions.json")
        open = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Question].self, from: $0) }.map { Array($0.filter { $0.at <= Date() && $0.isShowable }.prefix(Self.most)) } ?? []
    }

    func isOpen(_ id: String) -> Bool { all.contains { $0.id == id } }
    var all: [Question] { lock.withLock { tidy(); return open } }

    /// The same question again gives the one that is already open. Nothing when there are too many.
    func add(agent: String, topic: String, text: String, options: [String], link: URL? = nil) -> Question? {
        let result: (question: Question?, new: Bool) = lock.withLock {
            tidy()
            if let same = open.first(where: { $0.agent == agent && $0.topic == topic && $0.text == text && $0.options == options }) { return (same, false) }
            guard open.count < Self.most else { return (nil, false) }
            let question = Question(id: UUID().uuidString.lowercased(), agent: agent, topic: topic, text: text, options: options, at: now(), link: link)
            open.append(question)
            save()
            return (question, true)
        }
        if result.new { changed?(); result.question.map { added?($0) } }
        return result.question
    }

    func state(_ id: String) -> State { lock.withLock { tidy(); 
        if open.contains(where: { $0.id == id }) { return .open }
        guard let found = done[id] else { return .gone }
        done[id]?.until = min(found.until, now().addingTimeInterval(3600))
        return found.state
    } }

    /// Only for the panel. Nothing means the person closed the question without an answer.
    @discardableResult
    func answer(_ id: String, _ text: String?) -> Bool { close(id, text.map { .answered($0) } ?? .dismissed) }

    /// The agent no longer needs an answer.
    func withdraw(_ id: String) -> Bool { close(id, .gone) }

    private func close(_ id: String, _ state: State) -> Bool {
        let found = lock.withLock { () -> Bool in
            tidy()
            guard open.contains(where: { $0.id == id }) else { return false }
            open.removeAll { $0.id == id }
            done[id] = (state, now().addingTimeInterval(Self.lasts))
            save()
            return true
        }
        if found { changed?() }
        return found
    }

    private func tidy() {
        let from = now().addingTimeInterval(-Self.lasts), before = open.count
        open.removeAll { $0.at < from }
        if open.count != before { save() }
        done = done.filter { $0.value.until >= now() }
    }

    private func save() {
        guard let url, let data = try? JSONEncoder().encode(open) else { return }
        try? Vault.writePrivate(data, to: url)
    }
}

extension Service {
    func handleQuestion(_ request: Request, _ agent: Agent) -> Reply {
        let id = request.id ?? ""
        switch request.action {
        case "ask", "notify":
            func plain(_ text: String?) -> String { clean((text ?? "").replacingOccurrences(of: "\n", with: " "), 2000).trimmingCharacters(in: .whitespaces) }
            let isNote = request.action == "notify"
            let text = plain(request.name), topic = plain(request.reason), options = isNote ? [] : (request.names ?? []).map { plain($0) }
            // Refused, not shortened: the person must see all of what they answer.
            guard Question.fits(text: text, topic: topic) else { return Reply(ok: false, message: "Give a \(isNote ? "message" : "question") of at most 500 characters, and a thread of at most 80.") }
            guard isNote || Question.fits(options: options) else {
                return Reply(ok: false, message: "Give 2 to 5 different options of at most 120 characters each. The person can always type another answer.")
            }
            let link = request.site.flatMap(Question.link)
            guard request.site == nil || link != nil else { return Reply(ok: false, message: "That isn't the address of a thread, session or chat in Claude. Leave the link out if you don't know it.") }
            guard let question = questions.add(agent: agent.name, topic: topic, text: text, options: options, link: link) else {
                return Reply(ok: false, message: "\(QuestionBook.most) questions are already open. Ask in the chat instead.")
            }
            log.add(Activity(agent: agent.name, what: "\(isNote ? "Told you" : "Asked"): \(text)", ok: true))
            if isNote { return told(question, agent) }
            let program = (Bundle.main.executablePath ?? "PassRat").replacingOccurrences(of: "'", with: "'\\''")
            return Reply(ok: true, message: """
            PassRat shows the question on the person's Mac. Question id: \(question.id)
            To carry on as soon as they answer, run this with your shell tool in the background, then go on with other work or end your turn:
            '\(program)' wait \(question.id)
            It ends when there is an answer and prints it. Without a shell, call check_answer later. If they answer somewhere else first, call withdraw_question.
            \(bell?.isOn == true ? "If they aren't using the Mac, their phone gets an alert that Claude has a question." : "Their phone gets no alert, because none is set up in PassRat.")
            """)
        case "answer":
            switch questions.state(id) {
            case .open: return Reply(ok: true, message: "No answer yet.", code: "waiting")
            case .answered(let text): return Reply(ok: true, message: "The person answered in PassRat: \(text)", code: "answered")
            case .dismissed: return Reply(ok: true, message: "The person closed the question without an answer. Don't ask it again in PassRat and don't take it as a yes. Ask in the chat if you still need it.", code: "dismissed")
            case .gone: return Reply(ok: false, message: "PassRat no longer has this question. It was withdrawn, is too old, or PassRat restarted after the answer. Don't guess an answer. Ask again if you still need one.", code: "gone")
            }
        default:
            return questions.withdraw(id) ? Reply(ok: true, message: "The question is gone from the person's screen.") : Reply(ok: false, message: "That question isn't open. Call check_answer to see whether it was answered.")
        }
    }
}

extension Service {
    /// Waits until it is clear whether the phone was alerted, so the agent knows if it needs another way.
    fileprivate func told(_ note: Question, _ agent: Agent) -> Reply {
        let id = note.id, waiting = { [questions] in questions.isOpen(id) }
        let text: String
        switch bell?.wait(.attention, atMost: 45, while: waiting) ?? .off {
        case .seen: return handleQuestion(Request(action: "answer", id: id), agent)
        case .reached: text = "The person's phone got an alert that Claude needs them. The alert doesn't show your message: they read it on the PassRat page on their phone, or on the screen of their Mac. They can only confirm it with OK on the Mac."
        case .later:
            bell?.watch(.attention, while: waiting)
            text = "Your message is on the screen of the person's Mac. Their phone wasn't alerted yet, because someone is using the Mac or the phone just got an alert. PassRat alerts it later if the message is still open when nobody uses the Mac."
        case .failed(let problem): text = "Your message is on the screen of the person's Mac, but their phone was NOT reached: \(problem) If it matters now, use another way to reach them."
        case .off: text = "Your message is on the screen of the person's Mac. No phone gets alerts from PassRat, so if it matters now, use another way to reach them."
        }
        return Reply(ok: true, message: text + "\nMessage id: \(id). Call check_answer with it to see whether they read it, or withdraw_question to take it away.")
    }
}

/// `PassRat wait <id>`: ends when a question has an answer, so that a thread that runs it in the background wakes up.
enum Waiter {
    static func run(id: String, every pause: useconds_t = 2_000_000, patience: Int = 60, ask: (Request) -> Reply? = Socket.ask) -> (text: String, ok: Bool) {
        var missed = 0
        while true {
            if let reply = ask(Request(action: "answer", id: id)), reply.code != nil {
                missed = 0
                if reply.code != "waiting" { return (reply.message, reply.ok) }
            } else {
                // Closed for a moment, such as for an update.
                missed += 1
                if missed >= patience { return ("PassRat is not running, so there is no answer. Ask the person in the chat.", false) }
            }
            usleep(pause)
        }
    }
}

/// Lets an answer through only during a real click or key press. macOS marks events that a program made with that
/// program's process number, and a press through Accessibility brings no event at all.
final class RealInput {
    private var until: Date?
    /// A panel that appears under the pointer must not catch a click that was meant for something else.
    private var from = Date.distantPast
    var now: () -> Date = { Date() }

    func shown() { until = nil; from = now().addingTimeInterval(0.8) }
    /// The mouse button or a key goes down.
    func pressed(byProcess pid: Int64?) { until = pid == 0 && now() >= from ? now().addingTimeInterval(10) : nil }
    /// It is over. SwiftUI may run a button's action a moment later.
    func released() { until = until.map { min($0, now().addingTimeInterval(0.3)) } }
    func cancel() { until = nil }
    /// One press gives one answer.
    func use() -> Bool {
        defer { until = nil }
        return until.map { now() <= $0 } ?? false
    }
}

/// The panel rarely has the keyboard when it appears. Without this the first click would only select it.
private final class FirstClickView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Floats above other windows on every space, without taking the keyboard away from what the person is doing.
final class QuestionPanel: NSPanel {
    let input: RealInput

    init(_ view: some View, input: RealInput) {
        self.input = input
        super.init(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: true)
        contentView = FirstClickView(rootView: view)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        sharingType = .none // left out of screenshots, recordings and screen sharing
    }
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        let pid = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID)
        switch event.type {
        case .leftMouseDown, .keyDown: input.pressed(byProcess: pid)
        case .leftMouseUp where pid != 0: input.cancel()
        default: break
        }
        super.sendEvent(event)
        // A button can handle the whole click, also the release, inside the call above.
        if event.type == .keyDown || event.type == .leftMouseUp || (event.type == .leftMouseDown && NSEvent.pressedMouseButtons & 1 == 0) { input.released() }
    }
}

/// Shows the open questions one by one in the corner of the screen.
final class QuestionDesk: ObservableObject {
    @Published private(set) var questions: [Question] = []
    @Published var problem = ""
    let input = RealInput()
    private let book: QuestionBook
    private var panel: QuestionPanel?
    private var seen: Set<String> = []
    private var rang = Date.distantPast
    /// The person asked to see the panel, so it is in the middle of the screen they are on until it goes away.
    private var isCentered = false
    var changed: (([Question]) -> Void)?

    init(_ book: QuestionBook) { self.book = book }

    /// The menu item. A message has nothing to choose, so it isn't called a question.
    static func menuTitle(_ open: [Question]) -> String {
        let word = open.contains { !$0.isNote } ? "Question" : "Message"
        return open.count == 1 ? "Show \(word)" : "Show \(open.count) \(word)s"
    }

    /// The person is typing an answer right now.
    var inUse: Bool { panel?.isKeyWindow == true }

    func load() { questions = book.all }

    /// After any change. Only a new question brings the panel back after Later.
    func reload() {
        let before = questions.first?.id
        load()
        let new = questions.contains { !seen.contains($0.id) }
        seen = Set(questions.map(\.id))
        changed?(questions)
        if questions.isEmpty { hide(); return }
        if questions.first?.id != before { problem = ""; input.shown() }
        if new {
            show()
            // An agent that keeps asking can't keep ringing.
            if Date().timeIntervalSince(rang) > 10 { rang = Date(); Surroundings.ping() }
        } else if panel?.isVisible == true { place() }
    }

    /// `asked`: from the menu. The panel may already be open in a corner of another display, where a click on the menu
    /// seemed to do nothing. So it moves to the middle of the display with the pointer.
    func show(asked: Bool = false) {
        guard !questions.isEmpty else { return }
        if panel == nil { panel = QuestionPanel(QuestionView(desk: self), input: input) }
        if asked || panel?.isVisible != true { input.shown() }
        if asked { isCentered = true }
        place(on: asked ? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } : nil)
        if let panel { Surroundings.float(panel) }
    }
    func hide() { panel?.orderOut(nil); isCentered = false }

    func answer(_ question: Question, _ text: String?) {
        guard input.use() else {
            problem = "PassRat only takes a click or key press made on this Mac itself, so that no program can answer for you. Try again, or answer in Claude."
            return
        }
        book.answer(question.id, text)
    }

    private func place(on chosen: NSScreen? = nil) {
        DispatchQueue.main.async { [self] in
            if let panel, let screen = chosen ?? (panel.isVisible ? panel.screen : nil) ?? NSScreen.main {
                panel.setContentSize(panel.contentView?.fittingSize ?? panel.frame.size)
                panel.setFrameTopLeftPoint(Self.corner(of: panel.frame.size, in: screen.visibleFrame, centered: isCentered))
            }
        }
    }

    /// The top left point of the panel: top right of the screen, where notifications come in, or in the middle.
    static func corner(of size: NSSize, in area: NSRect, centered: Bool) -> NSPoint {
        centered ? NSPoint(x: area.midX - size.width / 2, y: area.midY + size.height / 2) : NSPoint(x: area.maxX - size.width - 16, y: area.maxY - 16)
    }
}

struct QuestionView: View {
    @ObservedObject var desk: QuestionDesk

    var body: some View {
        if let question = desk.questions.first { QuestionBox(desk: desk, question: question).id(question.id) }
    }
}

private struct QuestionBox: View {
    @ObservedObject var desk: QuestionDesk
    let question: Question
    @State private var typed = ""

    private var answer: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("\(question.isNote ? "Message" : "Question") from \(question.agent)", systemImage: question.isNote ? "exclamationmark.bubble.fill" : "questionmark.bubble.fill").font(.headline)
                Spacer()
                if desk.questions.count > 1 { Text("1 of \(desk.questions.count)").font(.caption).foregroundStyle(.secondary) }
            }
            words("Thread, as \(question.agent) calls it: \(question.topic)").font(.caption).foregroundStyle(.secondary)
            words(question.text)
            ForEach(question.options, id: \.self) { option in
                Button { desk.answer(question, option) } label: { words(option).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3) }
            }
            if !question.isNote { HStack {
                TextField("Another answer", text: $typed, prompt: Text("Or type another answer")).labelsHidden().onSubmit(send)
                Button("Send", action: send).disabled(answer.isEmpty)
            } }
            words(question.isNote ? "OK tells \(question.agent) that you read it. It approves nothing." : "Your answer goes to \(question.agent) as text and approves nothing in PassRat. Never type a password or key here.").font(.caption).foregroundStyle(.secondary)
            if !desk.problem.isEmpty { words(desk.problem).font(.caption).foregroundStyle(.red) }
            HStack {
                if !question.isNote { Button("Don't Answer") { desk.answer(question, nil) } }
                Spacer()
                if let link = question.link { Button("Open Thread") { Surroundings.open(link) } }
                Button("Later") { desk.hide() }
                if question.isNote { Button("OK") { desk.answer(question, "OK, I read it.") } }
            }
        }
        .padding(16).frame(width: 380)
    }

    private func send() { if !answer.isEmpty { desk.answer(question, String(answer.prefix(1000))) } }
}

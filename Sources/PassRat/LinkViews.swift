import LocalAuthentication
import PassRatCore
import SwiftUI

/// What goes in a one-time link.
enum LinkSource {
    case typed
    case value(title: String, read: (LAContext) throws -> String)
    case stored(StoredFile)
    case disk(URL)
}

struct WorkerBox: View {
    @ObservedObject var model: ShareModel
    @State private var address = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if model.state.home != .cloud { words("This needs your vault to be in R2. Move it there under Storage first.") } else {
                    words("One-time links and devices with a serial key go through a small Worker in your own Cloudflare account. It passes on encrypted files and has no key that opens them.")
                    words("Ask Claude to deploy the PassRat Worker, and approve it in the Cloudflare page that opens. Then fill in its address here.").foregroundStyle(.secondary)
                    HStack {
                        TextField("Worker address", text: $address, prompt: Text("passrat.example.workers.dev")).textFieldStyle(.roundedBorder)
                        Button("Connect") { model.connectWorker(address) }.disabled(WorkerAddress.host(address) == nil)
                    }
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("PassRat Worker").font(.headline) }
        .padding(12)
    }
}

struct LinksView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("A link opens once and then stops working. Anyone who has the link can be the one to open it.").foregroundStyle(.secondary)
                Spacer()
                Button("Send Text…") { app.sendOnce(.typed) }.disabled(model.worker == nil)
                Button("Send File…", action: choose).disabled(model.worker == nil)
            }.padding(12)
            if model.worker == nil { ScrollView { WorkerBox(model: model) } } else if model.links.isEmpty {
                Empty(title: "No links yet", text: "Send text or a file here, or choose Send Once next to a secret or a saved file.", icon: "link")
            } else {
                List(model.links) { link in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(link.label)
                            Text("\(status(link)) · code \(link.code)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !link.isOver { Button("Cancel Link") { model.cancel(link) } }
                    }.padding(.vertical, 2)
                }
            }
            if !model.note.isEmpty { Divider(); Text(model.note).padding(12) }
        }
        .disabled(model.busy)
        .onAppear { model.note = ""; model.loadLinks() }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in model.loadLinks() }
    }

    private func status(_ link: SentLink) -> String {
        if let opened = link.opened { return "Opened \(opened.formatted(date: .abbreviated, time: .shortened))" }
        if link.cancelled { return "Cancelled" }
        return link.isOver ? "Expired, never opened" : "Not opened yet. Works until \(link.expires.formatted(date: .abbreviated, time: .shortened))"
    }

    private func choose() {
        let panel = NSOpenPanel()
        if panel.runModal() == .OK, let url = panel.url { app.sendOnce(.disk(url)) }
    }
}

/// Makes one link. In its own window, which stays out of screenshots.
struct SendOnceView: View {
    @ObservedObject var model: ShareModel
    let vault: Vault
    let source: LinkSource
    let close: () -> Void
    @State private var text = ""
    @State private var hours = 24
    @State private var made = ""
    @State private var copied = false

    private var label: String {
        switch source {
        case .typed: return "Text"
        case .value(let title, _): return title.prefix(1).uppercased() + title.dropFirst()
        case .stored(let file): return file.name
        case .disk(let url): return url.lastPathComponent
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(made.isEmpty ? "Send once: \(label)" : "The link is ready").font(.headline)
            if made.isEmpty {
                if case .typed = source { TextEditor(text: $text).font(.body.monospaced()).frame(height: 120).border(.separator) }
                Picker("Works for", selection: $hours) { Text("1 hour").tag(1); Text("1 day").tag(24); Text("7 days").tag(168) }.fixedSize()
                words("It is encrypted on this Mac. The key is only in the link, so PassRat can't show the link again.").foregroundStyle(.secondary)
            } else {
                Text(made).font(.callout.monospaced()).textSelection(.enabled).lineLimit(4)
                words("Whoever opens it first gets the content. If the other person says it was already opened, treat the content as leaked.").foregroundStyle(.secondary)
            }
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(made.isEmpty ? "Cancel" : "Close", action: close).keyboardShortcut(.cancelAction)
                if made.isEmpty { Button("Make Link", action: make).keyboardShortcut(.defaultAction).disabled(empty) } else {
                    Button(copied ? "Copied" : "Copy Link") {
                        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
                        NSPasteboard.general.setString(made, forType: .string)
                        copied = true
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }.padding(20).frame(width: 460).disabled(model.busy).onAppear { model.note = "" }
    }

    private var empty: Bool { if case .typed = source { return text.isEmpty }; return false }

    private func make() {
        let text = text, vault = vault, done: (String) -> Void = { made = $0; self.text = "" }
        switch source {
        case .typed: model.makeLink(label, hours: hours, done) { .text(text) }
        case .disk(let url):
            model.makeLink(label, hours: hours, done) {
                if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Vault.largestFile { throw PassRatError.fileTooLarge }
                return .file(name: url.lastPathComponent, data: try Data(contentsOf: url))
            }
        case .value(let title, let read): model.makeLink(label, hours: hours, approve: "send \(title) in a one-time link", done) { .text(try read($0)) }
        case .stored(let file):
            model.makeLink(label, hours: hours, approve: "send \(file.name) in a one-time link", done) { let opened = try vault.openFile(id: file.id, context: $0); return .file(name: opened.name, data: opened.data) }
        }
    }
}

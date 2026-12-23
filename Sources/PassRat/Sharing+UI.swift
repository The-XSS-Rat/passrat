import LocalAuthentication
import PassRatCore
import SwiftUI

/// Sharing as the windows see it. Syncing happens on its own queue.
final class ShareModel: ObservableObject {
    @Published private(set) var state: Sharing.State
    @Published var note = ""
    @Published private(set) var busy = false
    /// Called when another Mac shows up, so the window can come to the front.
    var wantsAttention: (() -> Void)?

    private let sharing: Sharing
    private let queue = DispatchQueue(label: "sharing")
    private var asked: Set<String> = []
    private var ticks = 0

    init(_ sharing: Sharing) {
        self.sharing = sharing
        state = sharing.state
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// iCloud Drive, when it's on for this Mac.
    static var usual: URL? {
        let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.ubiquityIdentityToken != nil || FileManager.default.fileExists(atPath: cloud.path) ? cloud.appendingPathComponent("PassRat") : nil
    }

    private func tick() {
        ticks += 1
        if state.looking || ticks % 5 == 0 { sync() }
    }

    func sync() {
        guard sharing.state.isOn else { return }
        queue.async { [weak self] in self?.sharing.sync(); DispatchQueue.main.async { self?.refresh() } }
    }

    private func refresh() {
        if state != sharing.state { state = sharing.state }
        // The person just clicked Share on both Macs, so the approval can follow by itself, once.
        if !busy, let found = state.found.first(where: { !asked.contains($0.id) }) {
            asked.insert(found.id)
            wantsAttention?()
            allow(found)
        }
    }

    func share(in folder: URL) { run("PassRat can't use that folder.") { [sharing] in try sharing.share(in: folder) } }
    func stop() { run("That did not work. Sharing may still be on.") { [sharing] in try sharing.stop() } }

    func allow(_ found: Sharing.Found) {
        busy = true; note = ""
        withApproval("share your passwords with \(found.mac.name). Both Macs should show \(found.number)", { [sharing] in try sharing.approve(found, context: $0) }) { [weak self] problem in
            self?.busy = false; self?.note = problem ?? ""; self?.refresh()
        }
    }

    private func run(_ failure: String, _ work: @escaping () throws -> Void) {
        busy = true; note = ""
        queue.async { [weak self] in
            var problem = ""
            do { try work() } catch { problem = failure }
            DispatchQueue.main.async { self?.busy = false; self?.note = problem; self?.refresh() }
        }
    }
}

struct SharingView: View {
    @ObservedObject var model: ShareModel
    @State private var stopping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.state.isOn { on } else { off }
            if let problem = model.state.problem { words(problem).foregroundStyle(.red) }
            if !model.note.isEmpty { words(model.note) }
        }
        .padding(20).frame(width: 440)
        .disabled(model.busy)
        .alert("Stop sharing on this Mac?", isPresented: $stopping) {
            Button("Stop Sharing", role: .destructive) { model.stop() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This Mac keeps the logins it can open. Later changes no longer reach your other Mac.") }
    }

    private func words(_ text: String) -> some View { Text(text).fixedSize(horizontal: false, vertical: true) }

    @ViewBuilder private var off: some View {
        if let folder = ShareModel.usual {
            words("Use the same logins on all your Macs. Click Share on each one. They find each other through iCloud Drive, so only Macs on your Apple Account can join, and you approve each with Touch ID.")
            HStack {
                Button("Another Folder…", action: choose)
                Spacer()
                Button("Share") { model.share(in: folder) }.keyboardShortcut(.defaultAction)
            }
        } else {
            words("iCloud Drive is off on this Mac. Turn it on in System Settings, under your name and iCloud, then try again. You can also choose another folder that syncs to both Macs.")
            HStack { Spacer(); Button("Choose Folder…", action: choose) }
        }
    }

    @ViewBuilder private var on: some View {
        ForEach(model.state.sharedWith) { mac in Label("Shared with \(mac.name)", systemImage: "checkmark.circle.fill").font(.headline) }
        ForEach(model.state.found) { found in
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    words("Found \(found.mac.name)").font(.headline)
                    Text(found.number).font(.title.monospacedDigit())
                    words("Allow it only if both Macs show this number.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Allow…") { model.allow(found) }.keyboardShortcut(.defaultAction)
            }
        }
        if model.state.found.isEmpty {
            if !model.state.waitingFor.isEmpty {
                words("Waiting for \(model.state.waitingFor.map(\.name).joined(separator: " and ")). Approve this Mac there, or click Share there again.")
            } else if model.state.looking && model.state.sharedWith.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    words("Looking for your other Mac. Click Share With My Macs in PassRat there too. iCloud can take a minute.")
                }
            } else if model.state.sharedWith.isEmpty { words("No other Mac was found.") }
        }
        HStack {
            Button("Stop Sharing…") { stopping = true }
            Spacer()
            if !model.state.looking, let folder = model.state.folder {
                Button(model.state.sharedWith.isEmpty ? "Look Again" : "Add Another Mac") { model.share(in: URL(fileURLWithPath: folder)) }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.share(in: url.lastPathComponent == "PassRat" ? url : url.appendingPathComponent("PassRat"))
    }
}

/// What is ready and what still needs a click.
struct SetupView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var setup: SetupModel
    let allowFilling: () -> Void
    let share: () -> Void
    @State private var canFill = AXIsProcessTrusted()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            row(canFill, "Page filling", canFill ? "On." : "Lets PassRat put a password in a login page. Turn on PassRat in the list that opens.",
                canFill ? nil : ("Allow…", allowFilling))
            row(setup.claude == true, "Claude", claudeText, nil)
            row(setup.chrome == true, "Chrome extension", chromeText, setup.chrome == true ? ("Show Folder", setup.showExtension) : nil)
            row(!model.state.sharedWith.isEmpty, "Share with my Macs", model.state.sharedWith.isEmpty ? "Use the same logins on your other Mac." : "On.",
                (model.state.isOn ? "Show…" : "Share", share))
            Text("PassRat lives behind the key icon in the menu bar.").foregroundStyle(.secondary)
        }
        .padding(20).frame(width: 480)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in canFill = AXIsProcessTrusted() }
    }

    private var claudeText: String {
        switch setup.claude {
        case true: return "Connected. New Claude Code sessions can use it."
        case false: return "Claude Code was not found on this Mac. Install it, then open PassRat again."
        default: return "Connecting…"
        }
    }

    private var chromeText: String {
        switch setup.chrome {
        case true: return "To add it, open chrome://extensions in Chrome, turn on Developer mode and drag the folder onto that page. Already added? Click its reload arrow there."
        case false: return "PassRat couldn't write the extension folder."
        default: return "Preparing…"
        }
    }

    private func row(_ done: Bool, _ title: String, _ text: String, _ button: (String, () -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(done ? .green : .secondary).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let button { Button(button.0, action: button.1) }
        }
    }
}

final class SetupModel: ObservableObject {
    @Published var chrome: Bool?
    @Published var claude: Bool?
    private let installer: Installer
    init(_ installer: Installer) { self.installer = installer }

    func run() {
        DispatchQueue.global().async { [self] in
            let chromeReady = (try? installer.connectChrome()) != nil
            DispatchQueue.main.async { self.chrome = chromeReady }
            let claudeReady = installer.connectClaude()
            DispatchQueue.main.async { self.claude = claudeReady }
        }
    }

    func showExtension() { NSWorkspace.shared.activateFileViewerSelecting([installer.extensionFolder]) }
}

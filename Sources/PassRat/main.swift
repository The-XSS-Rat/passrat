import AppKit
import PassRatCore
import SwiftUI

if CommandLine.arguments.dropFirst().first == "mcp" {
    MCP.run()
    exit(0)
}
// Chrome starts a native messaging host with the address of the extension that asked.
if let caller = CommandLine.arguments.dropFirst().first, caller.hasPrefix("chrome-extension://") {
    ChromeHost.run(caller: caller)
    exit(0)
}

/// Counts work that is going on right now, from any thread.
final class Counter {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func during<T>(_ work: () -> T) -> T {
        lock.withLock { count += 1 }
        defer { lock.withLock { count -= 1 } }
        return work()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private var service: Service!
    private var sharing: ShareModel!
    private let installer = Installer(app: Bundle.main.bundleURL)
    private lazy var setup = SetupModel(installer)
    private var windows: [String: NSWindow] = [:]
    private lazy var updater = Updater(app: Bundle.main.bundleURL)
    private let versionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// Requests from Claude or Chrome that are being handled, such as a fill that waits for Touch ID.
    private let requests = Counter()

    func applicationDidFinishLaunching(_ note: Notification) {
        prepare()
        do {
            service = Service(vault: try Vault.openOnThisMac(directory: Socket.folder))
            sharing = ShareModel(try Sharing.openOnThisMac(vault: service.vault, directory: Socket.folder, openCloud: { _ in throw StoreProblem.noKey }))
        } catch { fail(error.localizedDescription) }
        service.showEntryBox = { [weak self] site, username in self?.entry(site, username, fromClaude: true) ?? false }
        let service = self.service!
        guard Socket.serve({ [requests] request in requests.during { service.handle(request) } }) else { fail("PassRat is already running, or its folder can't be used.") }

        // Without an Edit menu, paste does not work in the entry box.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu(), holder = NSMenuItem()
        main.addItem(NSMenuItem())
        main.addItem(holder)
        holder.submenu = edit
        NSApp.mainMenu = main

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "PassRat")
        let menu = NSMenu()
        add(menu, "Add Login…", #selector(addLogin))
        add(menu, "Logins…", #selector(showList))
        menu.addItem(.separator())
        add(menu, "Allow Page Filling…", #selector(allowFilling))
        add(menu, "Setup…", #selector(showSetup))
        menu.addItem(.separator())
        add(menu, "Share With My Macs", #selector(shareNow))
        add(menu, "Save Backup…", #selector(backup))
        add(menu, "Restore Backup…", #selector(restore))
        menu.addItem(.separator())
        menu.addItem(versionItem)
        menu.delegate = self
        menu.addItem(withTitle: "Quit PassRat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        service.vault.changed = { [weak self] in
            DispatchQueue.main.async { NotificationCenter.default.post(name: .vaultChanged, object: nil) }
            self?.sharing.sync()
        }
        sharing.wantsAttention = { [weak self] in self?.showSharing() }
        sharing.sync()
        setup.run()
        // Shown once for each version, because that is when something may need a click.
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if UserDefaults.standard.string(forKey: "setUp") != version {
            UserDefaults.standard.set(version, forKey: "setUp")
            showSetup()
        } else if UserDefaults.standard.bool(forKey: "couldFill"), !AXIsProcessTrusted() { showSetup() }
        UserDefaults.standard.removeObject(forKey: "couldFill")

        updater?.isBusy = { [weak self] in
            guard let self else { return true }
            return !self.windows.isEmpty || self.requests.value > 0 || self.sharing.busy || self.sharing.state.looking
        }
        updater?.folders = { [weak self] in
            Array(Set([ShareModel.usual?.path, self?.sharing.state.folder].compactMap { $0 })).map { URL(fileURLWithPath: $0) }
        }
        updater?.tell = { [weak self] title, text in
            guard let self else { return }
            self.show("update", "PassRat", secret: false, NoticeView(title: title, text: text, close: self.closer("update")))
        }
        updater?.start()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        versionItem.title = updater?.waiting == true ? "Update ready. Installs when PassRat isn't in use." : "Version \(version)"
    }

    /// Checks that nothing from an earlier install is in the way, before the vault is opened.
    private func prepare() {
        guard installer.isInApplications else {
            fail("Drag PassRat into your Applications folder in Finder, then open it from there.", title: "Move PassRat first")
        }
        if !installer.locked().isEmpty {
            let alert = NSAlert()
            alert.messageText = "Some PassRat files are locked"
            alert.informativeText = "An earlier install left these files belonging to another user, so PassRat can't use them:\n\n"
                + installer.locked().map(\.path).joined(separator: "\n")
                + "\n\nUnlock makes them yours again. macOS asks for your Mac password. Your saved logins stay."
            alert.addButton(withTitle: "Unlock…")
            alert.addButton(withTitle: "Quit")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { exit(0) }
            let command = installer.unlockCommand().replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            NSAppleScript(source: "do shell script \"\(command)\" with administrator privileges")?.executeAndReturnError(nil)
            guard installer.locked().isEmpty else { fail("The files are still locked, so nothing was changed. Open PassRat to try again.") }
        }
        // An older copy in the other Applications folder: quit it and put it in the Trash.
        let mine = Bundle.main.bundleURL.standardizedFileURL
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Installer.bundleID)
            .filter { $0 != .current && $0.bundleURL?.standardizedFileURL != mine }
        others.forEach { $0.terminate() }
        for _ in 0..<50 where others.contains(where: { !$0.isTerminated }) { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        guard others.allSatisfy(\.isTerminated) else { fail("An older PassRat is still running. Quit it from its menu, then open this one again.") }
        for old in installer.olderCopies { try? FileManager.default.trashItem(at: old, resultingItemURL: nil) }
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { showList(); return true }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }

    private func fail(_ text: String, title: String = "PassRat can't start") -> Never {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
        exit(1)
    }

    /// Returns false when a window of this kind is already open.
    @discardableResult
    private func show<V: View>(_ name: String, _ title: String, secret: Bool, _ view: V) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        if let window = windows[name] { window.makeKeyAndOrderFront(nil); return false }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(name)
        window.isReleasedWhenClosed = false
        window.delegate = self
        if secret { window.sharingType = .none } // left out of screenshots and screen sharing
        window.center()
        windows[name] = window
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, let name = window.identifier?.rawValue else { return }
        windows[name] = nil
        window.contentViewController = nil
    }

    private func closer(_ name: String) -> () -> Void { { [weak self] in self?.windows[name]?.close() } }

    @discardableResult
    private func entry(_ site: String, _ username: String, fromClaude: Bool) -> Bool {
        show("entry", "Add a login", secret: true,
             EntryView(vault: service.vault, fromClaude: fromClaude, close: closer("entry"), site: site, username: username))
    }

    @objc private func addLogin() { entry("", "", fromClaude: false) }
    @objc private func showList() {
        show("list", "PassRat", secret: false, ListView(vault: service.vault, add: { [weak self] in self?.addLogin() }))
    }
    private func showSharing() { show("share", "Share with my Macs", secret: false, SharingView(model: sharing)) }
    /// One click: starts right away when iCloud Drive is on.
    @objc private func shareNow() {
        if !sharing.state.isOn, let folder = ShareModel.usual { sharing.share(in: folder) }
        showSharing()
    }
    @objc private func showSetup() {
        show("setup", "PassRat setup", secret: false, SetupView(model: sharing, setup: setup, allowFilling: { [weak self] in self?.allowFilling() },
                                                                share: { [weak self] in self?.shareNow() }))
    }
    @objc private func backup() { show("backup", "Save a backup", secret: true, BackupView(vault: service.vault, restoring: false, close: closer("backup"))) }
    @objc private func restore() { show("restore", "Restore a backup", secret: true, BackupView(vault: service.vault, restoring: true, close: closer("restore"))) }

    @objc private func allowFilling() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else { return }
        // A window, not an alert: an alert greys out the whole PassRat menu until someone closes it.
        show("filling", "PassRat", secret: false, NoticeView(
            title: "Page filling is on",
            text: "PassRat can fill Claude's built-in browser and Google Chrome, after you approve each fill.",
            close: closer("filling")))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

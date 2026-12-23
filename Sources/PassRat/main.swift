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

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var item: NSStatusItem!
    private var service: Service!
    private var sharing: Sharing!
    private let syncQueue = DispatchQueue(label: "sharing")
    private var shown: Set<String> = []
    private var windows: [String: NSWindow] = [:]

    func applicationDidFinishLaunching(_ note: Notification) {
        do {
            service = Service(vault: try Vault.openOnThisMac(directory: Socket.folder))
            sharing = try Sharing(vault: service.vault, directory: Socket.folder)
        } catch { fail(error.localizedDescription) }
        service.showEntryBox = { [weak self] site, username in self?.entry(site, username, fromClaude: true) ?? false }
        let service = self.service!
        guard Socket.serve({ service.handle($0) }) else { fail("PassRat is already running, or its folder can't be used.") }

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
        add(menu, "Copy Claude Connect Command", #selector(copyCommand))
        menu.addItem(.separator())
        add(menu, "Share Between Macs…", #selector(share))
        add(menu, "Save Backup…", #selector(backup))
        add(menu, "Restore Backup…", #selector(restore))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit PassRat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        service.vault.changed = { [weak self] in
            DispatchQueue.main.async { NotificationCenter.default.post(name: .vaultChanged, object: nil) }
            self?.sync()
        }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.sync() }
        sync()
    }

    private func sync() {
        guard sharing.state.isOn else { return }
        syncQueue.async { [weak self] in
            guard let self else { return }
            sharing.sync()
            DispatchQueue.main.async { self.showWaitingMacs() }
        }
    }

    /// Opens the window once for each Mac that asks to join.
    private func showWaitingMacs() {
        let new = sharing.state.pending.map(\.id).filter { !shown.contains($0) }
        guard !new.isEmpty else { return }
        shown.formUnion(new)
        share()
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { showList(); return true }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }

    private func fail(_ text: String) -> Never {
        let alert = NSAlert()
        alert.messageText = "PassRat can't start"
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
    @objc private func share() { show("share", "Share between Macs", secret: true, SharingView(vault: service.vault, sharing: sharing)) }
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

    @objc private func copyCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("claude mcp add passrat -s user -- \"\(Bundle.main.executablePath ?? "")\" mcp", forType: .string)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

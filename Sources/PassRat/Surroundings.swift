import AppKit
import AVFoundation
import LocalAuthentication
import PassRatCore

/// What the windows and requests use of this Mac outside PassRat's own files. Tests put something else here, so they never
/// ask for Touch ID, open a panel, touch the clipboard or look at a real browser.
/// Replacing `approve` opens nothing: the chip still wants an approval in the `LAContext` before it opens a password.
enum Surroundings {
    static var approve: (LAContext, String, @escaping (Bool) -> Void) -> Void = { context, reason, done in
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { approved, _ in done(approved) }
    }
    static var board = NSPasteboard.general
    /// Empties the clipboard for something new, and says where that may go.
    static var prepare: (NSPasteboard, NSPasteboard.ContentsOptions) -> Void = { $0.prepareForNewContents(with: $1) }
    /// Puts something secret on the clipboard for 45 seconds, unless something else is copied before that. This Mac only, so it
    /// doesn't go to other devices. Clipboard managers that respect the mark skip it.
    static func copyForAMoment(_ text: String, _ over: @escaping () -> Void) {
        let board = board
        prepare(board, .currentHostOnly)
        board.setString(text, forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let mark = board.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + pause(45)) {
            if board.changeCount == mark { board.clearContents() }
            over()
        }
    }
    /// What was picked, or nothing when the person cancelled.
    static var pick: (NSSavePanel) -> [URL] = { panel in
        guard panel.runModal() == .OK else { return [] }
        return (panel as? NSOpenPanel)?.urls ?? [panel.url].compactMap { $0 }
    }
    /// The same, while the other windows keep working. Says nothing when the person cancels.
    static var pickLater: (NSOpenPanel, @escaping ([URL]) -> Void) -> Void = { panel, done in panel.begin { if $0 == .OK { done(panel.urls) } } }
    /// Whether the person clicked the first button.
    static var confirm: (NSAlert) -> Bool = { $0.runModal() == .alertFirstButtonReturn }
    /// The folder of iCloud Drive, when it's on for this Mac.
    static var cloudDrive: () -> URL? = {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.ubiquityIdentityToken != nil || FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }
    static var camera: () -> AVCaptureDevice? = { AVCaptureDevice.default(for: .video) }
    /// Asks the person the first time. Nothing means there is no camera to use.
    static var mayUseCamera: () async -> Bool? = {
        // macOS ends an app that asks for the camera without saying why in its Info.plist, such as one started by `swift run`.
        guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil, camera() != nil else { return nil }
        return await AVCaptureDevice.requestAccess(for: .video)
    }
    /// Shows what the camera sees, and tells the reader which QR codes are in it.
    static var film: (AVCaptureSession, AVCaptureMetadataOutputObjectsDelegate) -> Void = { session, reader in
        guard let device = camera(), let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
        let output = AVCaptureMetadataOutput()
        session.beginConfiguration()
        // An export of ten accounts is a dense code.
        if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        session.addInput(input)
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(reader, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        }
        session.commitConfiguration()
        session.startRunning()
    }
    static var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    static var show: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    static var mayFill: () -> Bool = AXIsProcessTrusted
    static var pid: (Browser) -> pid_t? = { $0.genuine }
    static var filler: (Browser) -> Filler = { $0.filler }
    /// Whether the real Chrome started this process.
    static var isChrome: (pid_t) -> Bool = { Browser.chrome.started($0) }
    static var wake: (pid_t) -> Void = { Filler.wake(pid: $0) }
    static var settings = UserDefaults.standard
    /// The login Keychain.
    static var keychain = Keychain()
    struct Keychain { var update = SecItemUpdate, add = SecItemAdd, find = SecItemCopyMatching, delete = SecItemDelete }
    static var bucket: (R2Place, R2Key) -> SyncStore = { R2Store(place: $0, key: $1) }
    /// The Worker at this address, for a PassRat of this version.
    static var line: (String, String) -> MemberLine = { WorkerLine(base: URL(string: "https://\($0)")!, agent: "PassRat-Mac/\($1)") }
    /// What a server says, or nothing when it can't be reached.
    static var ask: (URLRequest) -> Data? = { request in
        var found: Data?
        let done = DispatchSemaphore(value: 0)
        URLSession(configuration: .ephemeral).dataTask(with: request) { data, _, _ in found = data; done.signal() }.resume()
        done.wait()
        return found
    }
    /// How long to wait for something that takes this many seconds.
    static var pause: (TimeInterval) -> TimeInterval = { $0 }

    // MARK: The app itself

    static var appear: (NSWindow, _ inFront: Bool) -> Void = { window, inFront in if inFront { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) } }
    /// The box someone is typing in.
    static var editor: () -> NSTextView? = { NSApp.keyWindow?.firstResponder as? NSTextView }
    /// Above everything, also when another app is in use.
    static var float: (NSWindow) -> Void = { $0.orderFrontRegardless() }
    static var activate: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    static var showInDock: (Bool) -> Void = { NSApp.setActivationPolicy($0 ? .regular : .accessory) }
    static var hide: () -> Void = { NSApp.hide(nil) }
    static var quit: () -> Void = { NSApp.terminate(nil) }
    static var exit: (Int32) -> Void = { Darwin.exit($0) }
    static var ping: () -> Void = { NSSound(named: "Ping")?.play() }
    static var statusItem: () -> NSStatusItem = { NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength) }
    /// Starts PassRat in the background, for Claude or Chrome when it isn't running.
    static var startApp: () -> Void = { MCP.launch(with: "/usr/bin/open", Bundle.main.bundlePath) }
    static var trash: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    /// Other running copies of PassRat, by their app's place.
    static var copies: () -> [Copy] = { NSRunningApplication.runningApplications(withBundleIdentifier: Installer.bundleID).filter { $0 != .current }.map { app in Copy(place: app.bundleURL, quit: { app.terminate() }, isGone: { app.isTerminated }) } }
    struct Copy { let place: URL?; let quit: () -> Void; let isGone: () -> Bool }
    /// Runs a command as administrator. macOS asks for the Mac password.
    static var asAdministrator: (String) -> Void = { command in
        let quoted = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        NSAppleScript(source: "do shell script \"\(quoted)\" with administrator privileges")?.executeAndReturnError(nil)
    }
    /// Opens the list in System Settings when PassRat may not fill pages yet, and says whether it may.
    static var askToFill: () -> Bool = { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
}

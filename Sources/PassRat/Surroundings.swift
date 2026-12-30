import AppKit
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
    /// What was picked, or nothing when the person cancelled.
    static var pick: (NSSavePanel) -> [URL] = { panel in
        guard panel.runModal() == .OK else { return [] }
        return (panel as? NSOpenPanel)?.urls ?? [panel.url].compactMap { $0 }
    }
    /// Whether the person clicked the first button.
    static var confirm: (NSAlert) -> Bool = { $0.runModal() == .alertFirstButtonReturn }
    static var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    static var show: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    static var mayFill: () -> Bool = AXIsProcessTrusted
    static var pid: (Browser) -> pid_t? = { $0.genuine }
    static var filler: (Browser) -> Filler = { $0.filler }
    static var wake: (pid_t) -> Void = { Filler.wake(pid: $0) }
    static var settings = UserDefaults.standard
}

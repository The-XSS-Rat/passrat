import AppKit
import PassRatCore

/// The only apps PassRat will fill. Each must be signed by its real maker.
enum Browser: String, CaseIterable {
    case claude, chrome

    var title: String { self == .claude ? "Claude" : "Google Chrome" }
    private var bundleID: String { self == .claude ? "com.anthropic.claudefordesktop" : "com.google.Chrome" }
    private var team: String { self == .claude ? "Q6L2SF6YDW" : "EQHXZ8M8AV" }
    /// Claude's own window can sit around its built-in browser.
    var filler: Filler { Filler(shellOrigins: self == .claude ? ["https://claude.ai"] : []) }

    /// The running browser, once its signature is right. `Surroundings.pid` is what the rest of PassRat asks.
    var genuine: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier).first(where: isGenuine)
    }

    /// Whether this browser started that process, and the process is PassRat itself. Any program can say it is Chrome's
    /// helper, and helpers of other extensions run under Chrome too.
    func started(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && isGenuine(pid_t(info.pbi_ppid)) && Self.fits(pid, Update.ownRequirement())
    }

    private func isGenuine(_ pid: pid_t) -> Bool {
        var requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"\(team)\""
        return SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess && Self.fits(pid, requirement)
    }

    /// Whether the signature of a running process is right.
    static func fits(_ pid: pid_t, _ requirement: SecRequirement?) -> Bool {
        guard let requirement else { return false } // without one, any signature would do
        var code: SecCode?
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess && SecCodeCheckValidity(code!, [], requirement) == errSecSuccess
    }
}

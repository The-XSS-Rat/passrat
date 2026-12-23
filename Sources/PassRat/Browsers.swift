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

    var pid: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier).first(where: isGenuine)
    }

    private func isGenuine(_ pid: pid_t) -> Bool {
        var code: SecCode?, requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"\(team)\""
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess
            && SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess
            && SecCodeCheckValidity(code!, [], requirement) == errSecSuccess
    }
}

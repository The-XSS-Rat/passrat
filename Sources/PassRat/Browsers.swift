import AppKit
import CryptoKit
import PassRatCore

/// The only apps PassRat will fill. Each must be signed by its real maker.
enum Browser: String, CaseIterable {
    case claude, chrome, xmode

    var title: String { [.claude: "Claude", .chrome: "Google Chrome", .xmode: "X mode"][self]! }
    private var bundleID: String { [.claude: "com.anthropic.claudefordesktop", .chrome: "com.google.Chrome", .xmode: "com.thexssrat.xmode"][self]! }
    /// X mode comes from whoever built this PassRat, so it has the same Apple certificate.
    private var team: String { [.claude: "Q6L2SF6YDW", .chrome: "EQHXZ8M8AV"][self] ?? Self.ownTeam }
    static let ownTeam = Update.ownTeam()

    /// X mode isn't a browser: it shows one site, and gets a password for no other. This is the SHA-256 of its address.
    static var siteOfXMode = "0d2179df0252c99f14aa06a3e25d6852df31119d8d3bdc8db05c0989e4cb9098"
    func mayGet(_ site: String) -> Bool { self != .xmode || SHA256.hash(data: Data(site.utf8)).map { String(format: "%02x", $0) }.joined() == Self.siteOfXMode }
    /// Chromium only shows its pages when asked first. X mode uses WebKit, which always does.
    var needsWaking: Bool { self != .xmode }
    /// Claude's own window can sit around its built-in browser.
    var filler: Filler { Filler(shellOrigins: self == .claude ? ["https://claude.ai"] : [], wakes: needsWaking) }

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
        return !team.isEmpty && (self != .xmode || Self.isHardened(pid)) && SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess && Self.fits(pid, requirement)
    }

    /// Whether macOS keeps other programs from loading code into it. Claude and Chrome always have this, but an X mode from before
    /// it did is signed just as well, and could be started with something inside that catches the password.
    static func isHardened(_ pid: pid_t) -> Bool {
        var code: SecCode?, info: CFDictionary?
        _ = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
        // What macOS itself says about the running process. The file on disk could be swapped for a better one while this looks.
        _ = code.map { SecCodeCopySigningInformation(unsafeBitCast($0, to: SecStaticCode.self), SecCSFlags(rawValue: kSecCSDynamicInformation), &info) }
        let status = ((info as? [String: Any])?[kSecCodeInfoStatus as String] as? NSNumber)?.uint32Value ?? 0
        return status & 0x10000 != 0 // CS_RUNTIME
    }

    /// Whether the signature of a running process is right.
    static func fits(_ pid: pid_t, _ requirement: SecRequirement?) -> Bool {
        guard let requirement else { return false } // without one, any signature would do
        var code: SecCode?
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess && SecCodeCheckValidity(code!, [], requirement) == errSecSuccess
    }
}

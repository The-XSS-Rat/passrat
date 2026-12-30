import Foundation

/// What the app does for itself when it's opened, so nobody needs Terminal: the Chrome connection, the
/// extension folder and the Claude connection. Also finds files that an install with `sudo` left locked.
public struct Installer {
    public static let bundleID = "com.thexssrat.passrat", extensionID = "ohfjiaiiepdidgibfijgkmmdipomolhb"

    let app: URL
    let home: URL
    let owner: uid_t
    /// Folders with programs for everyone on this Mac. Tests leave them out.
    var programs = ["/opt/homebrew/bin", "/usr/local/bin"]
    /// The Applications folder for everyone on this Mac. Tests use their own, so they never see a real PassRat.
    var shared = URL(fileURLWithPath: "/Applications")
    public init(app: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser, owner: uid_t = getuid()) {
        self.app = app.standardizedFileURL; self.home = home; self.owner = owner
    }

    private var fm: FileManager { .default }
    private var program: String { app.appendingPathComponent("Contents/MacOS/PassRat").path }
    public var extensionFolder: URL { home.appendingPathComponent("Applications/PassRat Chrome Extension") }
    var vaultFolder: URL { home.appendingPathComponent("Library/Application Support/PassRat") }
    var chromeHost: URL { home.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts/com.thexssrat.passrat.json") }
    var claudeSettings: URL { home.appendingPathComponent(".claude.json") }

    /// Opened from Downloads or a disk image, macOS may run the app from a hidden read-only copy.
    public var isInApplications: Bool {
        [shared.path, home.appendingPathComponent("Applications").path].contains(app.deletingLastPathComponent().path)
    }

    // MARK: Locked files

    /// PassRat's own files, and Claude's settings, that belong to another user such as root.
    public func locked() -> [URL] {
        ([vaultFolder, extensionFolder, chromeHost, claudeSettings] + olderCopies).filter(hasOtherOwner) + parents.filter(belongsToOther)
    }

    private var parents: [URL] { [home.appendingPathComponent("Applications"), chromeHost.deletingLastPathComponent()] }

    private func belongsToOther(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_uid != owner
    }

    private func hasOtherOwner(_ url: URL) -> Bool {
        if belongsToOther(url) { return true }
        let inside = fm.enumerator(at: url, includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in true })
        return inside?.contains { ($0 as? URL).map(belongsToOther) ?? false } == true
    }

    /// Gives those files back to this user. The app runs it after the person types their Mac password.
    public func unlockCommand() -> String {
        let quote = { (url: URL) in "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return locked().map { url in
            "/usr/sbin/chown \(parents.contains(url) ? "-h" : "-RhP") \(owner) \(quote(url))"
        }.joined(separator: " && ")
    }

    // MARK: Setting up

    /// Copies of PassRat in the other Applications folder, from an earlier install.
    public var olderCopies: [URL] {
        [shared, home.appendingPathComponent("Applications")].map { $0.appendingPathComponent("PassRat.app") }
            .filter { $0.path != app.path && Bundle(url: $0)?.bundleIdentifier == Self.bundleID }
    }

    public func connectChrome() throws {
        let source = app.appendingPathComponent("Contents/Resources/extension")
        // Files are replaced one by one, because Chrome keeps using this folder.
        try fm.createDirectory(at: extensionFolder, withIntermediateDirectories: true)
        let names = try fm.contentsOfDirectory(atPath: source.path)
        for name in names {
            let data = try Data(contentsOf: source.appendingPathComponent(name)), target = extensionFolder.appendingPathComponent(name)
            if (try? Data(contentsOf: target)) != data { try data.write(to: target, options: .atomic) }
        }
        let host: [String: Any] = ["name": "com.thexssrat.passrat", "description": "PassRat", "type": "stdio", "path": program,
                                   "allowed_origins": ["chrome-extension://\(Self.extensionID)/"]]
        try fm.createDirectory(at: chromeHost.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: host, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: chromeHost, options: .atomic)
    }

    public var isClaudeConnected: Bool {
        guard let data = try? Data(contentsOf: claudeSettings), let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = (all["mcpServers"] as? [String: Any])?["passrat"] as? [String: Any] else { return false }
        return entry["command"] as? String == program && entry["args"] as? [String] == ["mcp"]
    }

    /// Claude Code's own command line program, wherever it was installed.
    public func findClaude() -> URL? {
        var places = [home.appendingPathComponent(".local/bin/claude"), home.appendingPathComponent(".claude/local/claude")]
            + programs.map { URL(fileURLWithPath: $0 + "/claude") }
        // The copy inside Claude's desktop app, newest first.
        let bundled = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        for version in ((try? fm.contentsOfDirectory(atPath: bundled.path)) ?? []).sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
            let folder = bundled.appendingPathComponent(version)
            for build in [folder] + ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []) {
                places.append(build.appendingPathComponent("claude.app/Contents/MacOS/claude"))
            }
        }
        return places.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// Uses Claude's own command, so its settings file is only ever changed by Claude.
    @discardableResult
    public func connectClaude() -> Bool { connectClaude(patience: 30) }

    /// `patience` is how many seconds each command may take.
    func connectClaude(patience: TimeInterval) -> Bool {
        if isClaudeConnected { return true }
        guard let claude = findClaude() else { return false }
        for arguments in [["mcp", "remove", "passrat", "-s", "user"], ["mcp", "add", "passrat", "-s", "user", "--", program, "mcp"]] {
            let process = Process()
            process.executableURL = claude
            process.arguments = arguments
            process.currentDirectoryURL = home
            process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home.path]) { $1 }
            process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            let limit = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience, execute: limit)
            process.waitUntilExit()
            limit.cancel()
        }
        return isClaudeConnected
    }
}

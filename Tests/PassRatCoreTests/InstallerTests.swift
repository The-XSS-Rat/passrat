import XCTest
@testable import PassRatCore

final class InstallerTests: XCTestCase {
    var home: URL!
    var app: URL { home.appendingPathComponent("Applications/PassRat.app") }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("it's a home \(UUID().uuidString)").standardizedFileURL
        try write("Applications/PassRat.app/Contents/Resources/extension/manifest.json", "{}")
        try write("Library/Application Support/PassRat/vault.json", "{}")
        try write(".claude.json", "{}")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ text: String, mode: Int = 0o644) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func testOnlyRunsFromApplications() {
        XCTAssertTrue(Installer(app: app, home: home).isInApplications)
        XCTAssertTrue(Installer(app: URL(fileURLWithPath: "/Applications/PassRat.app"), home: home).isInApplications)
        for path in ["/Volumes/PassRat/PassRat.app", home.path + "/Downloads/PassRat.app", "/private/var/folders/x/AppTranslocation/1/d/PassRat.app"] {
            XCTAssertFalse(Installer(app: URL(fileURLWithPath: path), home: home).isInApplications, path)
        }
    }

    func testChromeConnection() throws {
        let installer = Installer(app: app, home: home)
        try installer.connectChrome()
        try write("Applications/PassRat.app/Contents/Resources/extension/manifest.json", "{\"new\":1}")
        try installer.connectChrome()
        XCTAssertEqual(try String(contentsOf: installer.extensionFolder.appendingPathComponent("manifest.json"), encoding: .utf8), "{\"new\":1}")
        let host = try JSONSerialization.jsonObject(with: Data(contentsOf: installer.chromeHost)) as! [String: Any]
        XCTAssertEqual(host["path"] as? String, app.path + "/Contents/MacOS/PassRat")
        XCTAssertEqual(host["allowed_origins"] as? [String], ["chrome-extension://ohfjiaiiepdidgibfijgkmmdipomolhb/"])
    }

    func testClaudeConnection() throws {
        let installer = Installer(app: app, home: home)
        XCTAssertFalse(installer.isClaudeConnected)
        // A stand-in for Claude's command that writes its settings the way the real one does.
        try write(".local/bin/claude", """
        #!/bin/bash
        [ "$2" = add ] || exit 1
        [ "$*" = "mcp add passrat -s user -- $HOME/Applications/PassRat.app/Contents/MacOS/PassRat mcp" ] || exit 2
        printf '{"mcpServers":{"passrat":{"command":"%s","args":["mcp"]}}}' "$7" > "$HOME/.claude.json"
        """, mode: 0o755)
        XCTAssertEqual(installer.findClaude()?.path, home.path + "/.local/bin/claude")
        try write("Library/Application Support/Claude/claude-code/2.1.9/abc/claude.app/Contents/MacOS/claude", "", mode: 0o755)
        try write("Library/Application Support/Claude/claude-code/2.1.10/def/claude.app/Contents/MacOS/claude", "", mode: 0o755)
        XCTAssertTrue(installer.connectClaude())
        try FileManager.default.removeItem(at: home.appendingPathComponent(".local"))
        if !["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].contains(where: FileManager.default.isExecutableFile) {
            XCTAssertTrue(installer.findClaude()!.path.contains("2.1.10/def"), "the newest copy inside Claude's own app")
        }
        XCTAssertTrue(installer.isClaudeConnected)
    }

    func testFindsLockedFilesAndUnlocksOnlyThose() throws {
        XCTAssertEqual(Installer(app: app, home: home).locked(), [])
        XCTAssertEqual(Installer(app: app, home: home).unlockCommand(), "")
        // Seen by another user, all of these belong to someone else.
        let other = Installer(app: app, home: home, owner: getuid() + 1)
        let names = Set(other.locked().map { $0.path.replacingOccurrences(of: home.path + "/", with: "") })
        XCTAssertTrue(names.isSuperset(of: ["Library/Application Support/PassRat", ".claude.json", "Applications"]), "\(names)")
        for path in names { XCTAssertTrue(path == "Applications" || path == ".claude.json" || path.contains("PassRat"), path) }
        // The command survives quotes and spaces in the path, and leaves other apps alone.
        let command = other.unlockCommand().replacingOccurrences(of: "/usr/sbin/chown", with: "printf '%s|%s|%s\\n'")
        let run = Process(), pipe = Pipe()
        run.executableURL = URL(fileURLWithPath: "/bin/sh"); run.arguments = ["-c", command]; run.standardOutput = pipe
        try run.run(); run.waitUntilExit()
        let lines = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        XCTAssertTrue(lines.contains("-RhP|\(getuid() + 1)|\(home.path)/Library/Application Support/PassRat"), "\(lines)")
        XCTAssertTrue(lines.contains("-h|\(getuid() + 1)|\(home.path)/Applications"), "\(lines)")
    }
}

import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// Updates of a small made-up app, signed with a key made for the test. The real PassRat is never looked at.
final class UpdaterTests: AppCase {
    private let key = P256.Signing.PrivateKey()
    private var drive: URL { dir.appendingPathComponent("drive") }
    private var told: [String] = [], left = 0, openers: [Process] = []

    private func run(_ program: String, _ arguments: String...) throws { let process = Process(); process.executableURL = URL(fileURLWithPath: program); process.arguments = arguments; process.standardError = FileHandle.nullDevice; try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0) }
    private func app(_ build: Int, in name: String) throws -> URL {
        let app = dir.appendingPathComponent("\(name)/PassRat.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app.path + "/Contents/MacOS/PassRat")
        XCTAssertTrue(NSDictionary(dictionary: ["CFBundleIdentifier": "example.passrat", "CFBundleExecutable": "PassRat", "CFBundleVersion": String(build), "CFBundleShortVersionString": "1.\(build)"]).write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true))
        try run("/usr/bin/codesign", "--force", "--sign", "-", app.path)
        return app
    }
    private func put(_ build: Int, says: Int? = nil) throws {
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let zip = dir.appendingPathComponent("\(UUID().uuidString).out"); try run("/usr/bin/ditto", "-c", "-k", "--keepParent", app(build, in: UUID().uuidString).path, zip.path)
        try Update.seal(zip: Data(contentsOf: zip), build: says ?? build) { try key.signature(for: $0) }.write(to: drive.appendingPathComponent("PassRat \(build).zip"))
    }
    private func updater(_ app: URL) -> Updater {
        var requirement: SecRequirement?; SecRequirementCreateWithString("identifier \"example.passrat\"" as CFString, [], &requirement)
        let updater = Updater(app: app, finder: UpdateFinder(key: key.publicKey, build: 1), requirement: requirement!)
        updater.folders = { [drive] in [drive] }; updater.tell = { [unowned self] in told.append("\($0): \($1)") }; updater.leaving = { [unowned self] in left += 1 }; updater.open = { [unowned self] in openers.append($0) }
        return updater
    }
    private func version(_ app: URL) -> String? { NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String }

    func testInstallsWhenNobodyUsesIt() throws {
        let old = try app(1, in: "installed"), updater = updater(old); try put(2)
        var busy = true, asked = 0; updater.isBusy = { asked += 1; return busy }; mayFill = true
        updater.start(every: 0.05); wait { updater.waiting }; XCTAssertEqual(version(old), "1"); XCTAssertEqual(did, [], "it waits while PassRat is in use")
        busy = false; wait { self.did.contains("quit") }
        XCTAssertEqual(version(old), "2"); XCTAssertEqual(did, ["trash PassRat.app", "quit"]); XCTAssertEqual(left, 1); XCTAssertEqual(told, [])
        XCTAssertEqual(Surroundings.settings.string(forKey: "setUp"), "1.2"); XCTAssertTrue(Surroundings.settings.bool(forKey: "couldFill"))
        XCTAssertEqual(openers.first?.arguments?.dropFirst(2).first, "sh"); XCTAssertEqual(openers.first?.arguments?.last, old.path); XCTAssertGreaterThan(asked, 1)
        try? FileManager.default.removeItem(at: drive)
    }

    func testWaitsWhenSomeoneStartsUsingItHalfway() throws {
        let old = try app(1, in: "installed"), updater = updater(old); try put(2)
        // Free when it starts to look, and in use once the new version is unpacked.
        var calls = 0; updater.isBusy = { calls += 1; return calls % 2 == 0 }
        updater.start(every: 0.05); wait { updater.waiting && calls > 4 }
        XCTAssertEqual(version(old), "1"); XCTAssertEqual(did, []); updater.isBusy = { true }; try? FileManager.default.removeItem(at: drive); wait { !updater.waiting }
    }

    func testSaysWhyAFileWasNotUsedOnce() throws {
        let old = try app(1, in: "installed"), first = updater(old); try put(2, says: 3); try Data("junk".utf8).write(to: drive.appendingPathComponent("PassRat junk.zip"))
        first.start(every: 0.05); wait { self.told.count == 2 }
        XCTAssertTrue(told.contains { $0.contains("PassRat junk.zip") && $0.contains("If you didn't put that file there, delete it.") }); XCTAssertTrue(told.contains { $0.contains("PassRat 2.zip") && $0.contains(Update.Problem.wrongApp.localizedDescription) && !$0.contains("delete it") })
        XCTAssertFalse(first.waiting); XCTAssertEqual(version(old), "1")
        // After a restart the junk isn't mentioned again.
        told = []; try FileManager.default.removeItem(at: drive.appendingPathComponent("PassRat 2.zip")); let second = updater(old); var looks = 0; second.isBusy = { looks += 1; return false }
        second.start(every: 0.05); wait { looks > 4 }; XCTAssertEqual(told, [])
    }

    func testCanNotReplaceItself() throws {
        // The app is gone, so there is nothing to swap with.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("installed"), withIntermediateDirectories: true)
        let updater = updater(dir.appendingPathComponent("installed/PassRat.app")); try put(2)
        updater.start(every: 0.05); wait { !self.told.isEmpty }
        XCTAssertTrue(told[0].contains(Update.Problem.cantReplace.localizedDescription)); XCTAssertFalse(updater.waiting); XCTAssertEqual(did, []); XCTAssertEqual(left, 0)
        // A place that doesn't exist at all fails before that.
        told = []; let other = self.updater(URL(fileURLWithPath: "/made-up-place/PassRat.app")); other.start(every: 0.05); wait { !self.told.isEmpty }; XCTAssertTrue(told[0].contains(Update.Problem.cantReplace.localizedDescription))
    }

    func testLooksOnceAtATime() throws {
        let updater = updater(try app(1, in: "installed")); var asked = 0
        // The time to look again comes while it still looks.
        updater.isBusy = { asked += 1; if asked == 1 { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }; return true }
        updater.start(every: 0.03); XCTAssertEqual(asked, 1); wait { asked > 2 }
    }

    func testOnlyARealAppUpdatesItself() {
        XCTAssertNil(Updater(app: dir, info: nil)); XCTAssertNil(Updater(app: dir, info: ["CFBundleVersion": "x"]))
        let real = Updater(app: dir, info: ["CFBundleVersion": "7"]); XCTAssertEqual(real?.waiting, false); XCTAssertEqual(real?.isBusy(), false); XCTAssertEqual(real?.folders(), []); real?.leaving(); real?.tell("", "")
        let true_ = Process(); true_.executableURL = URL(fileURLWithPath: "/usr/bin/true"); real?.open(true_); true_.waitUntilExit(); XCTAssertEqual(true_.terminationStatus, 0)
    }
}

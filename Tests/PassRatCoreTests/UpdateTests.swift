import CryptoKit
import XCTest
@testable import PassRatCore

final class UpdateTests: XCTestCase {
    let key = P256.Signing.PrivateKey()
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func run(_ program: String, _ arguments: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program); process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return process.terminationStatus
    }

    /// A small signed app, zipped the way the build script does it.
    func app(build: Int, id: String = "example.passrat", in name: String) throws -> URL {
        let app = folder.appendingPathComponent("\(name)/PassRat.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app.path + "/Contents/MacOS/PassRat")
        XCTAssertTrue(NSDictionary(dictionary: ["CFBundleIdentifier": id, "CFBundleExecutable": "PassRat", "CFBundleVersion": String(build)])
            .write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true))
        XCTAssertEqual(try run("/usr/bin/codesign", "--force", "--sign", "-", app.path), 0)
        return app
    }

    func zip(_ app: URL) throws -> Data {
        let file = folder.appendingPathComponent("\(UUID().uuidString).out")
        XCTAssertEqual(try run("/usr/bin/ditto", "-c", "-k", "--keepParent", app.path, file.path), 0)
        return try Data(contentsOf: file)
    }

    func requirement(_ text: String) -> SecRequirement {
        var requirement: SecRequirement?
        SecRequirementCreateWithString(text as CFString, [], &requirement)
        return requirement!
    }

    func testReplacesTheApp() throws {
        let old = try app(build: 1, in: "installed"), sealed = try Update.seal(zip: zip(app(build: 2, in: "new")), build: 2) { try key.signature(for: $0) }
        let update = try Update(file: sealed, key: key.publicKey)
        XCTAssertEqual(update.build, 2)
        let new = try update.unpack(toReplace: old, requirement: requirement("identifier \"example.passrat\""))
        let trash = Update.trash; defer { Update.trash = trash }; var trashed: [String] = []; Update.trash = { trashed.append($0.path) }
        try Update.replace(old, with: new); XCTAssertEqual(trashed, [new.path], "the old one goes to the Trash")
        XCTAssertThrowsError(try trash(folder.appendingPathComponent("nothing")))
        XCTAssertEqual(NSDictionary(contentsOf: old.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String, "2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: new.deletingLastPathComponent().path))
        // Someone can still open the same file by hand.
        let file = folder.appendingPathComponent("byhand.zip"); try sealed.write(to: file)
        XCTAssertEqual(try run("/usr/bin/unzip", "-tq", file.path), 0)
    }

    func testRefusesEveryChangedByteAndOtherKeys() throws {
        let plain = try zip(app(build: 2, in: "new"))
        let sealed = try Update.seal(zip: plain, build: 2) { try key.signature(for: $0) }
        for at in Set(stride(from: 0, to: sealed.count, by: 97)).union((sealed.count - 100)..<sealed.count) {
            var changed = sealed; changed[at] ^= 1
            XCTAssertThrowsError(try Update(file: changed, key: key.publicKey), "byte \(at)")
        }
        for file in [plain, Data(), Data("junk".utf8), sealed + Data([0]), sealed.dropLast()] { XCTAssertThrowsError(try Update(file: file, key: key.publicKey)) }
        XCTAssertThrowsError(try Update(file: sealed, key: P256.Signing.PrivateKey().publicKey))
        XCTAssertThrowsError(try Update(file: sealed, key: releasePublicKey))
    }

    func testRefusesAnotherAppOrVersionInside() throws {
        let old = try app(build: 1, in: "installed")
        for (build, id, says) in [(2, "example.other", 2), (2, "example.passrat", 3)] {
            let sealed = try Update.seal(zip: zip(app(build: build, id: id, in: "new\(says)\(id)")), build: says) { try key.signature(for: $0) }
            XCTAssertThrowsError(try Update(file: sealed, key: key.publicKey).unpack(toReplace: old, requirement: requirement("identifier \"example.passrat\""))) {
                XCTAssertEqual($0 as? Update.Problem, .wrongApp)
            }
        }
        XCTAssertEqual(NSDictionary(contentsOf: old.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String, "1")
    }

    func testFinderTakesTheNewestAndReportsOnce() throws {
        let plain = try zip(app(build: 2, in: "new")), drive = folder.appendingPathComponent("drive")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        func put(_ name: String, _ data: Data) throws { try data.write(to: drive.appendingPathComponent(name)) }
        for build in [4, 5, 7, 6] { try put("PassRat \(build).zip", Update.seal(zip: plain, build: build) { try key.signature(for: $0) }) }
        try put("PassRat plain.zip", plain); try put("holiday.zip", plain); try put("x.passrat-sync", plain)
        let finder = UpdateFinder(key: key.publicKey, build: 5)
        var look = finder.look(in: [drive])
        XCTAssertNil(look.found); XCTAssertTrue(look.refused.isEmpty, "a file may still be on its way")
        look = finder.look(in: [drive, folder.appendingPathComponent("missing")])
        XCTAssertEqual(look.found?.update.build, 7)
        XCTAssertEqual(look.refused.map(\.file.lastPathComponent), ["PassRat plain.zip"])
        look = finder.look(in: [drive])
        XCTAssertEqual(look.found?.update.build, 7); XCTAssertTrue(look.refused.isEmpty)
        finder.giveUp(on: look.found!)
        XCTAssertEqual(finder.look(in: [drive]).found?.update.build, 6)
        // Already on the newest version: old files are ignored without a word.
        let newest = UpdateFinder(key: key.publicKey, build: 7)
        _ = newest.look(in: [drive]); XCTAssertNil(newest.look(in: [drive]).found)
    }
}

import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// This Mac as a device that joined another one with a serial key.
final class JoinViewTests: AppCase {
    private var line: DeviceLine!

    override func setUpWithError() throws {
        try super.setUpWithError()
        line = DeviceLine(bucket)
    }

    /// This Mac as a device: its own vault and member, reached through the made-up Worker.
    private func device(_ name: String = "device") throws -> (vault: Vault, member: Member, join: JoinModel) {
        let directory = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vault = try Vault(directory: directory, key: SoftKey(), name: "Device")
        let member = Member(directory: directory, vault: vault, syncKey: P256.KeyAgreement.PrivateKey(), tokens: DeviceTokens(), files: true) { _ in self.line }
        return (vault, member, JoinModel(member))
    }

    /// A Mac that shares everything with a device through a serial key, and the serial key text.
    private func macWithSerial() throws -> String {
        try moveToCloud()
        var serial = ""
        share.makeSerial("My iPhone", [Sharing.logins], edits: false) { serial = $0 }
        XCTAssertTrue(wait { !serial.isEmpty })
        return serial
    }

    /// Lets both sides sync until the Mac shows the number, and the device shows the same one.
    private func untilNumbersMatch(_ join: JoinModel) -> String? {
        var number: String?
        wait {
            join.sync(); share.sync(); sharing.sync()
            if case .joining(let shown?) = join.state { number = shown }
            return number != nil && share.state.serials.contains { $0.number == number }
        }
        return number
    }

    func testTheKeychainKeepsTheDeviceTokenOnlyUntilItIsDeleted() throws {
        let keychain = MemberKeychain()
        defer { keychain.delete() }
        XCTAssertNil(try keychain.load())
        try keychain.save("made-up-token")
        XCTAssertEqual(try keychain.load(), "made-up-token")
        try keychain.save("second-token")
        XCTAssertEqual(try keychain.load(), "second-token", "a new token replaces the old one")
        keychain.delete()
        XCTAssertNil(try keychain.load())
    }

    func testAJoinShowsItsNumberWaitsForTheMacAndEndsWhenLeft() throws {
        let serial = try macWithSerial()
        let (_, _, join) = try device()
        let stage = Stage(JoinBox(join: join))
        XCTAssertTrue(stage.has("Got a serial key from another device? Use it here to get what is shared with this Mac."))
        stage.press("Use a Serial Key…")
        XCTAssertFalse(stage.isEnabled("Use Key"), "nothing typed yet")
        stage.type(serial, in: 0)
        stage.press("Use Key")
        XCTAssertTrue(stage.wait { stage.has("The key works. Waiting for the Mac that made it. Keep PassRat open there.") })

        // The Mac sees the device and both show one number.
        let number = try XCTUnwrap(untilNumbersMatch(join))
        XCTAssertTrue(stage.wait { stage.has(number) })
        XCTAssertTrue(stage.has("Open Devices in PassRat on the Mac that made the key. Choose Allow there when it shows this same number."))

        // The Mac allows it; the device then gets what is shared and can leave.
        share.allow(try XCTUnwrap(share.state.serials.first))
        XCTAssertTrue(wait { join.sync(); return join.state == .joined })
        XCTAssertTrue(stage.wait { stage.has("Gets what another device shares with it") })
        stage.press("Leave…")
        stage.press("Cancel")
        XCTAssertEqual(join.state, .joined, "cancelled, still joined")
        stage.press("Leave…")
        stage.press("Leave")
        XCTAssertTrue(wait { join.state == .none })
        XCTAssertTrue(stage.wait { stage.has("Use a Serial Key…") })
    }

    func testAStoppedJoinAndABadSerialKeyAreSaid() throws {
        _ = try macWithSerial()
        let (_, _, join) = try device()
        let stage = Stage(JoinBox(join: join))
        stage.press("Use a Serial Key…")
        stage.type("not a serial key", in: 0)
        stage.press("Use Key")
        XCTAssertTrue(stage.wait { stage.has(MemberProblem.badSerial.errorDescription ?? "") })
        XCTAssertEqual(join.state, .none)

        // Cancel leaves the box as it was, with nothing typed.
        stage.press("Cancel")
        XCTAssertTrue(stage.wait { stage.has("Got a serial key from another device?") })
        XCTAssertFalse(stage.has(MemberProblem.badSerial.errorDescription ?? ""))
    }

    func testStoppingAJoinBeforeTheMacAnswersLeavesNothingBehind() throws {
        let serial = try macWithSerial()
        let (_, _, join) = try device()
        let stage = Stage(JoinBox(join: join))
        stage.press("Use a Serial Key…")
        stage.type(serial, in: 0)
        stage.press("Use Key")
        XCTAssertTrue(stage.wait { stage.has("Waiting for the Mac that made it") })
        stage.press("Stop")
        XCTAssertTrue(wait { join.state == .none })
    }

    func testAccessRemovedOnTheMacIsSaidOnTheDevice() throws {
        let serial = try macWithSerial()
        let (_, _, join) = try device()
        join.join(serial) { _ in }
        XCTAssertTrue(wait { !join.busy })
        let number = try XCTUnwrap(untilNumbersMatch(join))
        XCTAssertFalse(number.isEmpty)
        share.allow(try XCTUnwrap(share.state.serials.first))
        XCTAssertTrue(wait { join.sync(); return join.state == .joined })

        // The Mac removes the device: the next sync on the device says so.
        share.remove(try XCTUnwrap(service.vault.people.first))
        XCTAssertTrue(wait { join.sync(); return join.state == .cutOff })
        let stage = Stage(JoinBox(join: join))
        XCTAssertTrue(stage.has("The access of this Mac was removed, so what was shared with it is deleted here. Your own items are still here."))
        XCTAssertTrue(stage.has("Use a Serial Key…"), "a new serial key is the only way back")
    }

    func testTheDeviceThisMacIs() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("needs the chip") }
        let folder = dir.appendingPathComponent("chip"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var places: [String] = []; Surroundings.line = { [unowned self] place, _ in places.append(place); return line }
        let serial = try macWithSerial(), member = try JoinModel.member(try Vault(directory: folder, key: SoftKey(), name: "Device"), folder); defer { MemberKeychain().delete() }
        try member.join(serial); XCTAssertEqual(places.first, "passrat.example.workers.dev"); XCTAssertNotNil(try MemberKeychain().load())
        XCTAssertTrue(Self.real.line("a.example", "1") is WorkerLine)
    }

    func testItSyncsByItselfWhileItWaits() throws {
        hurry(); let serial = try macWithSerial(), (_, _, join) = try device(); var fine: Bool?
        join.join(serial) { fine = $0 }; XCTAssertTrue(wait { fine == true })
        XCTAssertTrue(wait { self.share.sync(); self.sharing.sync(); if case .joining(_?) = join.state { return true }; return false })
    }

    func testAJoinThatFailsForAnotherReasonIsSaid() throws {
        let serial = try macWithSerial(), (_, member, _) = try device(); let folder = dir.appendingPathComponent("device")
        let join = JoinModel(member); try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path); defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        var fine: Bool?; join.join(serial) { fine = $0 }; XCTAssertTrue(wait { fine != nil }); XCTAssertEqual(fine, false); XCTAssertEqual(join.note, "That did not work.")
    }

    func testASyncThatFailsIsSaid() throws {
        let serial = try macWithSerial(), (_, _, join) = try device(); var fine: Bool?; join.join(serial) { fine = $0 }; XCTAssertTrue(wait { fine != nil })
        line.problem = MemberProblem.keychain; join.sync(); XCTAssertTrue(wait { join.note == MemberProblem.keychain.localizedDescription })
    }
}

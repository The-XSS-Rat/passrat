import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

/// Storage: where the vault is, which Macs share it, moving it, and what is shared. Everything stays in made-up folders and the made-up bucket.
final class StorageViewTests: AppCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        cloudDrive = dir.appendingPathComponent("iCloud")
    }

    /// Another Mac in the same folder, named Air. Its sync and approval are done by the test, the way a second Mac would do them.
    private func otherMac(in folder: URL) throws -> (vault: Vault, sharing: Sharing) {
        let other = dir.appendingPathComponent("Air")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let vault = try Vault(directory: other, key: SoftKey(), name: "Air"), sharing = Sharing(vault: vault, directory: other, syncKey: P256.KeyAgreement.PrivateKey())
        try sharing.share(in: folder)
        return (vault, sharing)
    }

    func testAMacWithNothingSharedOffersToShareOrChooseAFolder() throws {
        cloudDrive = nil
        let stage = Stage(StorageView(model: share, app: model))
        XCTAssertTrue(stage.has("On this Mac only")); XCTAssertTrue(stage.has("Move to R2…"))
        XCTAssertFalse(stage.has("Choose What Is Shared…"), "nothing to choose while nothing is shared")
        XCTAssertTrue(stage.has("iCloud Drive is off on this Mac."))
        XCTAssertTrue(stage.has("Macs with the whole vault"))

        // Choosing a folder shares the vault there, in a PassRat folder.
        picks = [dir.appendingPathComponent("Chosen")]
        stage.press("Choose Folder…")
        XCTAssertTrue(share.state.isOn)
        XCTAssertEqual(share.state.folder, dir.appendingPathComponent("Chosen/PassRat").path)
        XCTAssertTrue(stage.wait { stage.has("Looking for your other Mac.") }, "the window says it looks for the other Mac")
        XCTAssertTrue(stage.has("Click Share With My Macs in PassRat there too."))
    }

    func testTheShareButtonsUseICloudDriveAndStopSharingAsks() throws {
        let stage = Stage(StorageView(model: share, app: model))
        XCTAssertTrue(stage.has("Use the same vault on all your Macs. Click Share on each one."))
        stage.press("Share")
        XCTAssertEqual(share.state.folder, dir.appendingPathComponent("iCloud/PassRat").path)
        XCTAssertTrue(stage.wait { stage.has("iCloud Drive, with a full copy on this Mac") })
        XCTAssertTrue(stage.has("Looking for your other Mac. Click Share With My Macs in PassRat there too. iCloud can take a minute."))

        // Stop sharing asks first.
        stage.press("Stop Sharing…")
        stage.press("Cancel")
        XCTAssertTrue(share.state.isOn, "cancelled, so still shared")
        stage.press("Stop Sharing…")
        stage.press("Stop Sharing")
        XCTAssertTrue(stage.wait { !share.state.isOn })
        XCTAssertTrue(stage.wait { stage.has("On this Mac only") })
    }

    func testAFoundMacIsShownAndApprovedOnlyWhenAskedAndTheSharedMacCanBeRemoved() throws {
        let folder = dir.appendingPathComponent("cloud")
        approves = false
        share.share(in: folder)
        let other = try otherMac(in: folder)
        // The found Mac comes up, and the person's refusal leaves it waiting.
        wait { share.sync(); other.sharing.sync(); return !share.state.found.isEmpty }
        let number = try XCTUnwrap(share.state.found.first?.number)
        let stage = Stage(StorageView(model: share, app: model))
        XCTAssertTrue(stage.has("Found Air")); XCTAssertTrue(stage.has(number))
        XCTAssertTrue(stage.has("Allow it only if it's your own Mac and both show this number."))
        stage.press("Allow…")
        XCTAssertTrue(stage.wait { stage.has(PassRatError.notApproved.localizedDescription) })
        XCTAssertTrue(share.state.sharedWith.isEmpty)

        // The person approves on both Macs.
        approves = true
        stage.press("Allow…")
        wait { other.sharing.sync(); return !other.sharing.state.found.isEmpty }
        try other.sharing.approve(try XCTUnwrap(other.sharing.state.found.first), context: LAContext())
        wait { share.sync(); other.sharing.sync(); return share.state.sharedWith.count == 1 }
        XCTAssertTrue(stage.wait { stage.has("Shared with Air") })
        XCTAssertTrue(stage.has("Add Another Mac"), "a Mac is shared, so the button says to add another")

        // Removing it asks first, and then tells what happened.
        stage.press("Remove…")
        stage.press("Cancel")
        XCTAssertEqual(share.state.sharedWith.count, 1)
        stage.press("Remove…")
        stage.press("Remove")
        XCTAssertTrue(stage.wait { share.state.sharedWith.isEmpty })
        XCTAssertTrue(stage.wait { stage.has("Air is removed.") })
    }

    func testTheVaultShowsWhatIsOnlyOnThisMac() throws {
        try moveToCloud()
        share.setLeaveOut([Sharing.logins])
        wait { share.state.leaveOut == [Sharing.logins] }
        let stage = Stage(StorageView(model: share, app: model))
        XCTAssertTrue(stage.has("Only on this Mac: all logins."))
        XCTAssertTrue(stage.has("Your R2 bucket made-up, with a full copy on this Mac"))
        XCTAssertTrue(stage.has("Replace Key…")); XCTAssertTrue(stage.has("Move Out of R2…"))
        XCTAssertFalse(stage.has("Move to R2…"))
    }

    func testMovingOutOfR2ToThisMacOnlyKeepsEverythingHere() throws {
        try moveToCloud()
        var closed = 0
        let stage = Stage(MoveFromCloudView(model: share, people: false, close: { closed += 1 }))
        XCTAssertTrue(stage.has("Move out of R2")); XCTAssertTrue(stage.has("This Mac only"))
        XCTAssertTrue(stage.has("PassRat takes in the newest changes and saves a copy of the vault on this Mac first."))
        stage.press("Cancel")
        XCTAssertEqual(closed, 1, "cancel only closes the sheet")
        XCTAssertEqual(share.state.home, .cloud, "cancelled, so still in R2")

        let again = Stage(MoveFromCloudView(model: share, people: false, close: { closed += 1 }))
        again.press("This Mac only")
        again.press("Move")
        XCTAssertTrue(again.wait { share.state.home == nil })
        XCTAssertEqual(closed, 2)
        XCTAssertFalse(share.state.isOn)
        XCTAssertNil(share.place)
    }

    func testMovingToR2NeedsAValidAddressBeforeTheButtonWorks() throws {
        var closed = 0
        let stage = Stage(MoveToCloudView(model: share, app: model, close: { closed += 1 }))
        XCTAssertTrue(stage.has("Make the bucket and key in Cloudflare"))
        XCTAssertFalse(stage.isEnabled("Move"))

        // A bad address says what is wrong and keeps Move off.
        stage.type("https://example.com", in: 0)
        XCTAssertTrue(stage.wait { stage.has(StoreProblem.badAddress.localizedDescription) })
        XCTAssertFalse(stage.isEnabled("Move"))

        // A good address with a bucket and an id still needs the secret, so Move stays off.
        stage.type("https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com", in: 0)
        stage.type("made-up-bucket", in: 1)
        stage.type("made-up-id", in: 2)
        XCTAssertTrue(stage.wait { !stage.has(StoreProblem.badAddress.localizedDescription) })
        XCTAssertFalse(stage.isEnabled("Move"), "the secret is still missing")
        XCTAssertTrue(stage.has("PassRat saves a copy of the vault on this Mac first"))
        stage.press("Cancel")
        XCTAssertEqual(closed, 1)
        XCTAssertNil(share.place)
    }

    func testTheMoveFormListsWhatCanMoveAndOffersTidyingInAFolder() throws {
        // The bucket is made up, so the form's Move button is checked but never pressed.
        share.share(in: dir.appendingPathComponent("cloud"))
        let stage = Stage(MoveToCloudView(model: share, app: model, close: {}))
        XCTAssertTrue(stage.has("Delete this Mac's files from iCloud Drive once all your Macs have moved"))
        XCTAssertTrue(stage.has("Logins (2)"))
        XCTAssertTrue(stage.has("Backend (2 secrets, 0 files)"))
        XCTAssertFalse(stage.isEnabled("Move"))
    }

    func testWhileTheVaultMovesTheWindowIsBusyAndThenWorks() throws {
        // A made-up R2 on this Mac answers once the window was looked at.
        Surroundings.bucket = Self.real.bucket; let looked = DispatchGroup(); looked.enter()
        let cloud = StandInBucket(), server = try StandInServer { looked.wait(); return cloud.answer($0) }
        defer { server.stop() }
        let place = R2Place(endpoint: server.url, bucket: "passrat"), key = R2Key(id: "made-up-id", secret: "made-up-secret")
        defer { R2Keychain.delete(place) }
        var done: Bool?
        share.moveToCloud(place, key, leaveOut: [], tidy: false) { done = $0 }
        XCTAssertTrue(share.busy)
        let stage = Stage(StorageView(model: share, app: model))
        XCTAssertTrue(stage.wait(5) { !stage.isEnabled("Save Backup…") }, "the window is off while busy"); looked.leave()
        wait { done != nil }
        XCTAssertEqual(done, true)
        XCTAssertTrue(stage.wait { stage.isEnabled("Save Backup…") })
        XCTAssertTrue(stage.has("Your R2 bucket passrat, with a full copy on this Mac"))
    }

    // MARK: What slides out of the window

    func testMovingToR2AndBackThroughTheSheets() throws {
        let stage = Stage(StorageView(model: share, app: model)); stage.press("Move to R2…"); var form = try stage.sheet()
        for (index, text) in ["https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", "", "made-up-id", "made-up-secret"].enumerated() { form.type(text, in: index) }
        form.close(with: "Move"); XCTAssertEqual(share.state.home, .cloud); let place = try XCTUnwrap(share.place); defer { R2Keychain.delete(place) }
        XCTAssertEqual(R2Keychain.load(place)?.id, "made-up-id")

        stage.press("Replace Key…"); form = try stage.sheet(); XCTAssertFalse(form.isEnabled("Save")); form.type("other-id", in: 0); form.type("other-secret", in: 1); form.close(with: "Save")
        XCTAssertEqual(R2Keychain.load(place)?.id, "other-id")

        stage.press("Choose What Is Shared…"); form = try stage.sheet(); form.press("Logins (2)"); form.close(with: "Save")
        XCTAssertTrue(stage.wait { stage.has("Only on this Mac: all logins.") })
        stage.press("Choose What Is Shared…"); form = try stage.sheet(); form.press("Logins (2)"); form.close(with: "Save"); XCTAssertTrue(stage.wait { self.share.state.leaveOut.isEmpty })

        stage.press("Move Out of R2…"); form = try stage.sheet(); form.press("This Mac only"); form.close(with: "Move"); XCTAssertNil(share.state.home); XCTAssertNil(R2Keychain.load(place))
    }

    func testBackupsOpenFromStorage() throws {
        let stage = Stage(StorageView(model: share, app: model))
        for name in ["Save Backup…", "Restore Backup…"] { stage.press(name); try stage.sheet().close(with: "Close") }
    }

    // MARK: What it says about other Macs

    func testWhatIsStillGoingOnIsSaid() throws {
        try moveToCloud(); let air = Mac(id: "made-up", name: "Air", publicKey: Data(), syncKey: nil), stage = Stage(StorageView(model: share, app: model)); var state = share.state
        func shows(_ words: String, line: UInt = #line) { sharing.tell { $0 = state }; share.refresh(); XCTAssertTrue(stage.wait { stage.has(words) }, words, line: line) }
        state.problem = "Made-up problem"; shows("Made-up problem"); share.note = "Made-up note"; XCTAssertTrue(stage.wait { stage.has("Made-up note") })
        state.leaveOut = [Sharing.logins, project.id]; shows("Only on this Mac: all logins, Backend.")
        state.moving = true; state.waitingFor = [air]; shows("Your other Mac uses iCloud Drive"); shows("Waiting for Air")
        state.home = .folder; shows("Your other Mac still uses R2")
        stage.press("Remove…"); XCTAssertTrue(stage.has("Remove Air?")); stage.press("Cancel")
        state.waitingFor = []; state.sharedWith = [air]; state.looking = false; shows("Shared with Air"); shows("Add Another Mac")
        let out = Stage(MoveFromCloudView(model: share, people: true, close: {})); XCTAssertTrue(out.has("Devices with a serial key get no more changes")); out.press("This Mac only"); XCTAssertTrue(out.has("the two no longer share changes"))
    }

    func testLookingAgainAndCancellingAPanel() throws {
        cloudDrive = nil; let stage = Stage(StorageView(model: share, app: model)); stage.press("Choose Folder…"); XCTAssertFalse(share.state.isOn)
        cloudDrive = dir.appendingPathComponent("iCloud"); share.share(in: ShareModel.usual); XCTAssertTrue(wait { self.share.state.isOn && !self.share.busy })
        var state = share.state; state.looking = false; sharing.tell { $0 = state }; share.refresh(); stage.settle(); stage.press("Look Again"); XCTAssertTrue(stage.wait { self.share.state.looking })
    }
}

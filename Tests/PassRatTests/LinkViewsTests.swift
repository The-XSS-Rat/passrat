import XCTest
@testable import PassRat
@testable import PassRatCore

/// One-time links: the Worker's box, the list of links, and making one.
final class LinkViewsTests: AppCase {
    func testWithoutAWorkerTheLinksWindowAsksForIt() throws {
        // A vault that is still on this Mac has no Worker, so the box says what to do first.
        let stage = Stage(LinksView(model: share, app: model))
        XCTAssertTrue(stage.has("This needs your vault to be in R2. Move it there under Storage first."))
        XCTAssertFalse(stage.isEnabled("Send Text…"))
        XCTAssertFalse(stage.isEnabled("Send File…"))
    }

    func testTheWorkerBoxAcceptsOnlyAnAddressAndDoesNotConnectWithoutOne() throws {
        // In R2 without a Worker yet. The address is only checked here, never used.
        try moveToCloud()
        try sharing.setWorker(nil)
        share = ShareModel(sharing)
        let stage = Stage(WorkerBox(model: share))
        XCTAssertTrue(stage.has("One-time links and devices with a serial key go through a small Worker in your own Cloudflare account."))
        XCTAssertTrue(stage.has("Ask Claude to deploy the PassRat Worker"))
        XCTAssertFalse(stage.isEnabled("Connect"))
        stage.type("not an address", in: 0)
        XCTAssertFalse(stage.isEnabled("Connect"), "a plain word is not an address")
        stage.type("https://passrat.example.workers.dev/", in: 0)
        XCTAssertTrue(stage.isEnabled("Connect"), "the address is checked, the Worker is not asked here")
    }

    func testTheListShowsEachLinkAndItsState() throws {
        try moveToCloud()
        // Links as they were kept on this Mac: one open, one opened, one cancelled, one run out.
        let now = Date()
        let kept = [SentLink(id: "aaaaaa1", label: "Open text", made: now, expires: now.addingTimeInterval(3600)),
                    SentLink(id: "bbbbbb2", label: "Opened file", made: now, expires: now.addingTimeInterval(3600), opened: now),
                    SentLink(id: "cccccc3", label: "Cancelled text", made: now, expires: now.addingTimeInterval(3600), cancelled: true),
                    SentLink(id: "dddddd4", label: "Old text", made: now.addingTimeInterval(-7200), expires: now.addingTimeInterval(-3600))]
        try JSONEncoder().encode(kept).write(to: dir.appendingPathComponent("links.json"))
        // The bucket still has the open link's file, so it is open there; without it, the link counts as cancelled on the admin page.
        bucket.files["link-aaaaaa1.json"] = Data("{}".utf8)
        share.loadLinks()
        XCTAssertTrue(wait { self.share.links.count == 4 })

        let stage = Stage(LinksView(model: share, app: model))
        // The list fills in a moment after the window shows.
        XCTAssertTrue(stage.wait { stage.has("Old text") })
        for text in ["Open text", "Opened file", "Cancelled text", "Old text", "Not opened yet. Works until", "Expired, never opened", "Opened ", "· code AAAAAA"] {
            XCTAssertTrue(stage.wait { stage.has(text) }, text)
        }
        // Only the open one can still be cancelled.
        XCTAssertTrue(stage.wait { stage.buttons.filter { $0.words.contains("Cancel Link") }.count == 1 })
        stage.press("Cancel Link")
        XCTAssertTrue(stage.wait { self.share.links.first { $0.id == "aaaaaa1" }?.cancelled == true })
    }

    func testAnEmptyListOffersSendingTextOrAFile() throws {
        try moveToCloud()
        var sent: [LinkSource] = []
        model.sendOnce = { sent.append($0) }
        let stage = Stage(LinksView(model: share, app: model))
        XCTAssertTrue(stage.has("No links yet"))
        stage.press("Send Text…")
        let file = dir.appendingPathComponent("made-up.txt")
        try Data("made up".utf8).write(to: file)
        picks = [file]
        stage.press("Send File…")
        XCTAssertEqual(sent.count, 2)
        guard case .typed = sent[0], case .disk(let url) = sent[1] else { return XCTFail("the text and the file are sent as asked") }
        XCTAssertEqual(url, file)
    }

    func testSendingTextMakesALinkThatCanBeCopied() throws {
        try moveToCloud()
        var closed = 0
        let stage = Stage(SendOnceView(model: share, vault: service.vault, source: .typed, close: { closed += 1 }))
        XCTAssertTrue(stage.has("Send once: Text"))
        XCTAssertTrue(stage.has("It is encrypted on this Mac. The key is only in the link, so PassRat can't show the link again."))
        XCTAssertFalse(stage.isEnabled("Make Link"), "nothing to send yet")
        stage.write("made-up text to send")
        XCTAssertTrue(stage.wait { stage.isEnabled("Make Link") })
        stage.pick("7 days", from: "1 day")
        stage.press("Make Link")
        XCTAssertTrue(stage.wait { stage.has("The link is ready") })
        XCTAssertTrue(wait { self.share.links.count == 1 })
        XCTAssertTrue(stage.has("Whoever opens it first gets the content."))
        XCTAssertTrue(stage.has("https://passrat.example.workers.dev/l/"))

        stage.press("Copy Link")
        XCTAssertTrue(stage.has("Copied"))
        XCTAssertTrue(Surroundings.board.string(forType: .string)?.hasPrefix("https://passrat.example.workers.dev/l/") ?? false); XCTAssertEqual(copied, [.currentHostOnly])
        stage.press("Close")
        XCTAssertEqual(closed, 1)
    }

    func testAStoredFileNeedsApprovalBeforeItIsSent() throws {
        try moveToCloud()
        let id = try service.vault.addFile(Data("made up file".utf8), name: "certificate.p12", project: project.id)
        let stored = try XCTUnwrap(service.vault.files(project: project.id).first { $0.id == id })
        let stage = Stage(SendOnceView(model: share, vault: service.vault, source: .stored(stored), close: {}))
        XCTAssertTrue(stage.has("Send once: certificate.p12"))
        stage.press("Make Link")
        XCTAssertTrue(stage.wait { stage.has("The link is ready") })
        XCTAssertEqual(asked, ["send certificate.p12 in a one-time link"])

        // Refused on the Mac: no link.
        approves = false
        let refused = Stage(SendOnceView(model: share, vault: service.vault, source: .stored(stored), close: {}))
        refused.press("Make Link")
        XCTAssertTrue(refused.wait { refused.has(PassRatError.notApproved.localizedDescription) })
        XCTAssertFalse(refused.has("The link is ready"))
    }

    func testAValueFromTheVaultIsReadOnlyAfterApproval() throws {
        try moveToCloud()
        var reads = 0
        let stage = Stage(SendOnceView(model: share, vault: service.vault, source: .value(title: "api key", read: { _ in reads += 1; return "made-up-value" }), close: {}))
        XCTAssertTrue(stage.has("Send once: Api key"))
        stage.press("Make Link")
        XCTAssertTrue(stage.wait { stage.has("The link is ready") })
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(asked, ["send api key in a one-time link"])
    }

    func testAFileThatCannotBeReadIsSaidNotSent() throws {
        try moveToCloud()
        let missing = dir.appendingPathComponent("not-there.txt")
        let stage = Stage(SendOnceView(model: share, vault: service.vault, source: .disk(missing), close: {}))
        XCTAssertTrue(stage.has("Send once: not-there.txt"))
        stage.press("Make Link")
        XCTAssertTrue(stage.wait { !share.note.isEmpty })
        XCTAssertTrue(stage.has(share.note))
        XCTAssertFalse(stage.has("The link is ready"))
    }

    func testAWorkerIsConnected() throws {
        try moveToCloud(worker: false); answer = Data("{\"error\":\"cut_off\"}".utf8); let stage = Stage(LinksView(model: share, app: model)); stage.type("made-up.example.workers.dev", in: 0); stage.press("Connect")
        XCTAssertTrue(stage.wait { self.share.worker == "made-up.example.workers.dev" })
    }

    func testTheListKeepsItselfFreshAndSaysWhatWentWrong() throws {
        try moveToCloud(); hurry(); let stage = Stage(LinksView(model: share, app: model)); share.note = "Made up"; XCTAssertTrue(stage.wait { stage.has("Made up") })
        _ = try sharing.makeLink(.text("blue"), label: "Later", lasts: 3600); XCTAssertTrue(stage.wait { stage.has("Later") })
    }

    func testAFileIsSentUnlessItIsTooLarge() throws {
        try moveToCloud(); let file = dir.appendingPathComponent("notes.txt"); try Data("blue".utf8).write(to: file)
        let stage = Stage(SendOnceView(model: share, vault: service.vault, source: .disk(file), close: {})); stage.press("Make Link"); XCTAssertTrue(stage.wait { stage.has("https://") })
        let large = dir.appendingPathComponent("large.bin"); FileManager.default.createFile(atPath: large.path, contents: nil); let handle = try FileHandle(forWritingTo: large); try handle.truncate(atOffset: UInt64(Vault.largestFile) + 1); try handle.close()
        let other = Stage(SendOnceView(model: share, vault: service.vault, source: .disk(large), close: {})); other.press("Make Link"); XCTAssertTrue(other.wait { other.has(PassRatError.fileTooLarge.localizedDescription) })
    }
}

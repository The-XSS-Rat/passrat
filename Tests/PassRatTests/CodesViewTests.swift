import AppKit
import AVFoundation
import CoreImage
import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

/// Sign-in codes: the page with the accounts, and the window that brings them over.
final class CodesViewTests: AppCase {
    private let shop = "otpauth://totp/Shop:rat%40example.com?secret=GEZDGNBVGY3TQOJQ&issuer=Shop"
    private func page() -> Stage { model.reload(); return Stage(CodesView(model: model)) }
    private func picture(_ text: String, _ name: String) throws -> URL {
        let code = try XCTUnwrap(qrCode(text)?.cgImage(forProposedRect: nil, context: nil, hints: nil)), big = CIImage(cgImage: code).samplingNearest().transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let url = dir.appendingPathComponent(name)
        try CIContext().writePNGRepresentation(of: big.composited(over: CIImage.white.cropped(to: big.extent.insetBy(dx: -40, dy: -40))), to: url, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return url
    }

    func testThePage() throws {
        var added = 0; model.addCodes = { added += 1 }
        let empty = page(); XCTAssertTrue(empty.has("No sign-in codes yet")); empty.press("Add From Authenticator…"); XCTAssertEqual(added, 1)
        _ = try vault.addCodes([XCTUnwrap(CodeScan(shop)?.keys.first), XCTUnwrap(CodeKey(name: "Bank", typed: "GEZDGNBV")), XCTUnwrap(CodeKey(name: "Bank", typed: "GEZDGNBA"))], context: LAContext())
        let full = page(); XCTAssertTrue(full.has("rat@example.com")); XCTAssertTrue(full.has("Another one has the same name"))
        full.type("shop", in: 0); XCTAssertTrue(full.wait { !full.has("Bank") })
        full.press("Copy Code…"); wait { self.asked.count == 1 }; XCTAssertTrue(asked[0].contains("the sign-in code for Shop, rat@example.com")); wait { Surroundings.board.string(forType: .string)?.count == 6 }
        var shown = ""; model.reveal = { shown = $1 }; full.press("Show Code…"); wait { !shown.isEmpty }; XCTAssertTrue(shown.contains("after that"))
        full.press("Delete…"); XCTAssertTrue(full.wait { full.has("on all your Macs") }); full.press("Cancel"); XCTAssertEqual(vault.codes.count, 3)
        full.press("Delete…"); XCTAssertTrue(full.wait { full.has("on all your Macs") }); full.press("Delete"); wait { self.vault.codes.count == 2 }
        // From another Mac, before that one approved this one.
        try vault.change { next in next.codes = next.codes?.map { var code = $0; code.seals = [:]; return code } }
        let waiting = page(); XCTAssertTrue(waiting.has("Waiting for approval on your other Mac.")); XCTAssertFalse(waiting.has("Copy Code…"))
    }

    func testFromAnotherDevice() throws {
        let item = SealedCode(id: "made-up", issuer: "Shop", account: "rat", savedOn: "Mac", savedAt: Date(), seals: ["here": Seal(encapsulatedKey: Data([1]), ciphertext: Data([1]))])
        var file = Vault.Shared(logins: [], retired: []); file.kind = "member"; file.format = 1; file.at = Date(); file.codes = [item]; XCTAssertTrue(try vault.receive(file, as: "here"))
        let stage = page(); XCTAssertTrue(stage.has("Shared by another device.")); XCTAssertTrue(stage.has("Copy Code…")); XCTAssertFalse(stage.has("Delete…"))
    }

    /// The extension's own window. The process that asks was checked before this.
    func testCodesForChrome() throws {
        _ = try vault.addCodes([XCTUnwrap(CodeScan(shop)?.keys.first), XCTUnwrap(CodeKey(name: "Bank", typed: "GEZDGNBV")), XCTUnwrap(CodeScan("otpauth://totp/me?secret=GEZDGNBA")?.keys.first)], context: LAContext())
        func ask(_ action: String, id: String? = nil, from: String? = "Chrome", real: Bool = true) -> Reply { away { [service] in service!.handle(Request(action: action, id: id, from: from), fromChrome: real) } }
        // Not for an agent, nor for a program that only says it is Chrome.
        for reply in [ask("codes", real: false), ask("codes", from: nil), ask("code", id: vault.codes[0].id, real: false)] { XCTAssertFalse(reply.ok); XCTAssertEqual(reply.code, "none"); XCTAssertNil(reply.codes); XCTAssertNil(reply.digits) }
        XCTAssertEqual(asked, [])
        let list = try XCTUnwrap(ask("codes").codes); XCTAssertEqual(list.map { "\($0.title)|\($0.account)" }, ["Bank|", "me|", "Shop|rat@example.com"]); XCTAssertEqual(asked, [], "names need no approval")
        approves = false; XCTAssertEqual(ask("code", id: list[2].id).code, "notApproved"); XCTAssertEqual(service.log.all.last?.ok, false)
        approves = true; let digits = try XCTUnwrap(ask("code", id: list[2].id).digits); XCTAssertEqual(digits.now.count, 6); XCTAssertEqual(digits.next.count, 6); XCTAssertTrue((1...30).contains(digits.seconds))
        XCTAssertTrue(asked.last?.contains("the sign-in code for Shop, rat@example.com in Google Chrome") == true); XCTAssertEqual(service.log.all.last?.what, "Sign-in code for Shop, rat@example.com")
        let before = asked.count; XCTAssertTrue(ask("code", id: list[0].id).ok); XCTAssertEqual(asked.count, before, "one approval lasts, like for a fill")
        XCTAssertEqual(ask("code", id: "none").code, "notFound"); XCTAssertEqual(ask("code").code, "notFound")
        service.filling.lock(); XCTAssertEqual(ask("code", id: list[0].id).code, "busy"); service.filling.unlock()
    }

    private func chrome(_ action: String, _ site: String?, id: String? = nil, real: Bool = true) -> Reply {
        away { [service] in service!.handle(Request(action: action, site: site, id: id, from: real ? "Chrome" : nil), fromChrome: real) }
    }

    func testLinkingACodeToASite() throws {
        _ = try vault.addCodes([XCTUnwrap(CodeScan(shop)?.keys.first)], context: LAContext())
        let id = vault.codes[0].id, site = "https://shop.example"
        XCTAssertNil(chrome("match", site).codes); XCTAssertEqual(chrome("siteCode", site, id: id).code, "notFound", "nothing before it is linked"); XCTAssertEqual(chrome("codes", site).codes?.map(\.here), [false])
        XCTAssertEqual(chrome("linkCode", site, id: id, real: false).code, "none"); XCTAssertEqual(chrome("linkCode", "http://shop.example", id: id).code, "badSite"); XCTAssertEqual(chrome("linkCode", site, id: "none").code, "notFound")
        approves = false; XCTAssertEqual(chrome("linkCode", site, id: id).code, "notApproved"); XCTAssertFalse(service.codeSites.has(id, site)); XCTAssertEqual(service.log.all.last?.what, "Link the sign-in code for Shop, rat@example.com to \(site) (not linked)")
        // Also when something was approved a moment ago.
        approves = true; XCTAssertTrue(chrome("code", nil, id: id).ok); let before = asked.count
        XCTAssertTrue(chrome("linkCode", site + "/login", id: id).ok); XCTAssertEqual(asked.count, before + 1); XCTAssertTrue(asked.last!.contains("always fill in the sign-in code for Shop, rat@example.com on \(site)"))
        XCTAssertEqual(chrome("codes", site).codes?.map(\.here), [true]); XCTAssertEqual(chrome("codes", nil).codes?.map(\.here), [false])
        XCTAssertEqual(chrome("match", site).codes?.map(\.title), ["Shop"]); XCTAssertNil(chrome("match", site, real: false).codes, "no agent hears about it")
        // A click on the key. Only on that exact site, and only for Chrome.
        XCTAssertEqual(chrome("siteCode", site, id: id).digits?.now.count, 6); XCTAssertEqual(service.log.all.last?.what, "Sign-in code for Shop, rat@example.com on \(site)")
        for other in ["https://shop.example.evil.test", "https://www.shop.example", "https://shop.example:8443"] { XCTAssertEqual(chrome("siteCode", other, id: id).code, "notFound", other) }
        XCTAssertEqual(chrome("siteCode", nil, id: id).code, "badSite"); XCTAssertEqual(chrome("siteCode", site, id: id, real: false).code, "none")
        service.unlock.close(); approves = false; XCTAssertEqual(chrome("siteCode", site, id: id).code, "notApproved"); XCTAssertTrue(asked.last!.contains("fill in the sign-in code for Shop, rat@example.com on \(site) in Google Chrome"))

        let again = CodeSites(directory: dir); XCTAssertEqual(again.sites(for: id), [site]); XCTAssertThrowsError(try again.link(id, to: "shop.example")); try again.link(id, to: site); XCTAssertEqual(again.sites(for: id), [site])
        let stage = page(); XCTAssertTrue(stage.has("Chrome fills it in on \(site)")); stage.press("Stop"); XCTAssertTrue(stage.wait { !stage.has("Chrome fills it in") }); XCTAssertEqual(CodeSites(directory: dir).sites(for: id), [])
    }

    /// Without a click, a code only goes in after the person filled in the password there, and once.
    func testTheCodeAfterAPassword() throws {
        let made = MadeUpPage(), site = "https://mail.example", next = "https://login.mail.example"
        mayFill = true; browserPID = 42; Surroundings.filler = { _ in made.filler }; made.show(made.page(site, made.box()))
        var clock: UInt64 = 1; service.unlock.now = { clock }
        _ = try vault.addCodes([XCTUnwrap(CodeScan("otpauth://totp/Mail:rat%40example.com?secret=GEZDGNBV")?.keys.first), XCTUnwrap(CodeScan("otpauth://totp/Mail:other%40example.com?secret=GEZDGNBA")?.keys.first)], context: LAContext())
        let mine = vault.codes.first { $0.account == "rat@example.com" }!, other = vault.codes.first { $0.account != "rat@example.com" }!, login = vault.list().first { $0.site == site }!
        func fill(person: Bool = true) { XCTAssertTrue(away { [service] in service!.handle(Request(action: "fill", site: site, id: login.id, browser: "chrome", from: person ? "Chrome" : nil), fromChrome: person) }.ok) }
        func code(_ site: String) -> Bool { let reply = chrome("siteCode", site); XCTAssertEqual(reply.ok, reply.digits != nil); return reply.ok }

        fill(); XCTAssertFalse(code(site), "nothing is linked"); try service.codeSites.link(mine.id, to: site)
        XCTAssertTrue(code(site)); XCTAssertFalse(code(site), "only once")
        fill(person: false); XCTAssertFalse(code(site), "Claude filled it in"); fill(); fill(person: false); XCTAssertFalse(code(site))
        fill(); clock += Service.codeWait; XCTAssertFalse(code(site), "too long ago")
        // The one with the login's username, and nothing when that doesn't tell them apart.
        try service.codeSites.link(other.id, to: site); fill(); XCTAssertTrue(code(site)); XCTAssertEqual(service.log.all.last?.what, "Sign-in code for Mail, rat@example.com on \(site)")
        try service.codeSites.unlink(mine.id, from: site); let third = try XCTUnwrap(CodeScan("otpauth://totp/Mail:third?secret=GEZDGNBX")?.keys.first); _ = try vault.addCodes([third], context: LAContext()); try service.codeSites.link(vault.codes.first { $0.account == "third" }!.id, to: site)
        fill(); XCTAssertFalse(code(site), "it isn't clear which")
        // On another address than the password only when both are linked.
        try service.codeSites.link(mine.id, to: next); fill(); XCTAssertFalse(code(next)); try service.codeSites.link(mine.id, to: site); XCTAssertTrue(code(next))
    }

    /// Chrome itself, the extension, the program Chrome starts and this service together. Only the page's login box is made up.
    /// BROWSER=… PLAYWRIGHT=… swift test --filter testInARealBrowser
    func testInARealBrowser() throws {
        let given = ProcessInfo.processInfo.environment
        guard given["BROWSER"] != nil else { throw XCTSkip("Needs Chrome for Testing in BROWSER.") }
        let program = Bundle(for: CodesViewTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("PassRat"), home = Socket.folder; defer { try? FileManager.default.removeItem(at: home) }
        Socket.folder = home.appendingPathComponent("Library/Application Support/PassRat"); try FileManager.default.createDirectory(at: Socket.folder, withIntermediateDirectories: true)
        let host = home.appendingPathComponent("host.sh"); try Data("#!/bin/sh\nCFFIXED_USER_HOME='\(home.path)' exec '\(program.path)' \"$@\"\n".utf8).write(to: host); try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: host.path)
        let site = "http://localhost:47831", made = MadeUpPage(); mayFill = true; browserPID = 42; Surroundings.filler = { _ in made.filler }; made.show(made.page(site, made.box()))
        try vault.save(site: site, username: "rat@example.com", password: "pw-3")
        _ = try vault.addCodes([XCTUnwrap(CodeScan(shop)?.keys.first)], context: LAContext()); let id = vault.codes[0].id
        // The same as the app does, but this isn't Google Chrome itself.
        XCTAssertTrue(Socket.serve { [service] request, _ in service!.handle(request, fromChrome: request.from == "Chrome") })
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent(), process = Process(), log = home.appendingPathComponent("said"); FileManager.default.createFile(atPath: log.path, contents: nil)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = ["node", root.appendingPathComponent("extension/codes.js").path]
        process.environment = given.merging(["HOST": host.path]) { $1 }; process.standardOutput = try FileHandle(forWritingTo: log); process.standardError = process.standardOutput
        try process.run(); let end = Date().addingTimeInterval(120); while process.isRunning && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        if process.isRunning { process.terminate() }
        let said = try String(contentsOf: log, encoding: .utf8); print(said); XCTAssertTrue(said.contains("DONE 0"), said)
        XCTAssertEqual(service.codeSites.sites(for: id), [site]); XCTAssertEqual(made.filled.last, "pw-3")
    }

    private func window(_ close: @escaping () -> Void = {}) -> Stage { Stage(AddCodesView(vault: vault, unlock: service.unlock, close: close)) }

    func testAddsFromPicturesAndByHand() throws {
        var closed = 0; let stage = window { closed += 1 }
        XCTAssertFalse(stage.isEnabled("Save…")); stage.press("Choose Picture…") // nothing picked
        let plain = dir.appendingPathComponent("plain.txt"); try Data("no picture".utf8).write(to: plain); picks = [plain]; stage.press("Choose Picture…"); XCTAssertTrue(stage.wait { stage.has("There is no QR code in that picture") })
        picks = [try picture(shop, "a.png"), try picture("otpauth://hotp/Old:rat?secret=GEZDGNBV&counter=1", "b.png")]; stage.press("Choose Picture…")
        XCTAssertTrue(stage.wait { stage.has("Found 1") && stage.has("Leave them in your authenticator app: Old:rat") })
        stage.press("Type a Key"); stage.type("Bank", in: 0); stage.type("not a key 01", in: 1); stage.press("Add"); XCTAssertTrue(stage.wait { stage.has("That key isn't complete") })
        stage.type("GEZDGNBV", in: 1); stage.press("Add"); XCTAssertTrue(stage.wait { stage.has("Found 2") })
        stage.type("otpauth://totp/x", in: 1); stage.press("Add"); XCTAssertTrue(stage.wait { stage.has("That isn't a QR code from an authenticator app") })
        stage.type("otpauth://totp/Mail:rat?secret=GEZDGNBV", in: 1); stage.press("Add"); XCTAssertTrue(stage.wait { stage.has("Found 3") }); stage.press("Don't Type a Key")
        approves = false; stage.press("Save…"); XCTAssertTrue(stage.wait { stage.has("not approved") || stage.has(PassRatError.notApproved.localizedDescription) }); XCTAssertEqual(vault.codes.count, 0)
        approves = true; stage.press("Save…"); XCTAssertTrue(stage.wait { stage.has("Added ") }); XCTAssertGreaterThan(vault.codes.count, 0); stage.press("Done"); XCTAssertEqual(closed, 1)
        // The same picture again.
        let again = window { closed += 1 }; picks = [picks[0]]; again.press("Choose Picture…"); XCTAssertTrue(again.wait { again.has("Found 1") }); again.press("Save…"); XCTAssertTrue(again.wait { again.has("Added 0. Already there: 1.") })
        window { closed += 1 }.press("Cancel"); XCTAssertEqual(closed, 2)
    }

    func testCamera() {
        for (allowed, text) in [(nil, "No camera"), (false, "PassRat can't use the camera"), (true, "Stop Camera")] as [(Bool?, String)] {
            camera = allowed; let stage = window(); stage.press("Use Camera"); XCTAssertTrue(stage.wait { stage.has(text) }, text); stage.settle(0.2); stage.press("Stop Camera"); stage.settle(0.1)
        }
        var read: [String] = []; let reader = CameraPicture.Reader { read.append($0) }
        reader.saw(["a", "a"]); reader.saw(["a"]); reader.saw(["b"]); XCTAssertEqual(read, ["a", "b"], "one code is seen many times a second")
    }

    func testTheCameraReadsACode() throws {
        camera = true; let stage = window(); stage.press("Use Camera"); XCTAssertTrue(stage.wait { !self.films.isEmpty })
        let reader = try XCTUnwrap(films.first?.reader as? CameraPicture.Reader); reader.saw(["otpauth://totp/Made%20up:rat?secret=JBSWY3DPEHPK3PXP&issuer=Made%20up"])
        XCTAssertTrue(stage.wait { stage.has("Made up") })
        // What the camera hands over: something that isn't a code is skipped.
        let output = AVCaptureMetadataOutput(); let code = try XCTUnwrap(NSClassFromString("AVMetadataMachineReadableCodeObject") as? NSObject.Type).init() as! AVMetadataObject
        reader.metadataOutput(output, didOutput: [code], from: AVCaptureConnection(inputPorts: [], output: output))
    }
}

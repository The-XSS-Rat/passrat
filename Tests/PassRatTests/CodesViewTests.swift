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

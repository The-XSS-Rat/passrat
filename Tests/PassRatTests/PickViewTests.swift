import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

final class PickViewTests: AppCase {
    private func view(_ closes: @escaping () -> Void = {}) -> Stage {
        Stage(PickView(model: model, project: project, environment: "dev", close: closes, picked: [:]))
    }
    private func secrets() -> [String] { vault.secrets(project: project.id, environment: "dev").map(\.name).sorted() }

    func testPickedLoginIsCopiedUnderItsName() throws {
        var closes = 0
        let stage = view { closes += 1 }
        stage.press("https://mail.example  rat@example.com")
        XCTAssertTrue(stage.has("MAIL_EXAMPLE_PASSWORD"), "the name is filled in, and can be changed")
        stage.press("Add…")
        XCTAssertTrue(stage.wait { closes == 1 })
        XCTAssertEqual(asked, ["copy a password into Backend, dev"])
        XCTAssertEqual(secrets(), ["API_KEY", "DB_URL", "MAIL_EXAMPLE_PASSWORD", "MAIL_EXAMPLE_USERNAME"])
        XCTAssertEqual(try vault.openSecrets(ids: vault.secrets(project: project.id, environment: "dev").filter { $0.name == "MAIL_EXAMPLE_USERNAME" }.map(\.id), context: .init())["MAIL_EXAMPLE_USERNAME"], "rat@example.com")
    }

    func testUsernameCanBeLeftOut() {
        var closes = 0
        let stage = view { closes += 1 }
        stage.press("Also add the username")
        stage.press("https://bank.example  rat"); stage.press("Add…")
        XCTAssertTrue(stage.wait { closes == 1 })
        XCTAssertEqual(secrets(), ["API_KEY", "BANK_EXAMPLE_PASSWORD", "DB_URL"])
    }

    func testSearchNarrowsTheList() {
        let stage = view()
        XCTAssertTrue(stage.has("https://bank.example")); XCTAssertTrue(stage.has("https://mail.example"))
        stage.type("bank", in: 0)
        XCTAssertTrue(stage.has("https://bank.example")); XCTAssertFalse(stage.has("https://mail.example"))
    }

    /// A name with a space, or one the project already has, keeps Add off and says why.
    func testBadOrTakenNamesKeepAddOff() {
        let stage = view()
        stage.press("https://mail.example  rat@example.com")
        stage.type("bad name", in: 1)
        XCTAssertTrue(stage.has(PassRatError.badSecretName.localizedDescription)); XCTAssertFalse(stage.isEnabled("Add…"))
        stage.type("API_KEY", in: 1)
        XCTAssertTrue(stage.has(PassRatError.secretExists.localizedDescription)); XCTAssertFalse(stage.isEnabled("Add…"))
        stage.type("MAIL_OK_PASSWORD", in: 1)
        XCTAssertFalse(stage.has(PassRatError.secretExists.localizedDescription)); XCTAssertTrue(stage.isEnabled("Add…"))
    }

    func testTwoPicksCannotShareAName() {
        let stage = view()
        stage.press("https://mail.example  rat@example.com"); stage.press("https://bank.example  rat")
        XCTAssertTrue(stage.isEnabled("Add 2…"))
        stage.type("SAME_PASSWORD", in: 1); stage.type("SAME_PASSWORD", in: 2)
        XCTAssertTrue(stage.has(PassRatError.secretExists.localizedDescription)); XCTAssertFalse(stage.isEnabled("Add 2…"))
    }

    func testDecliningTouchIDCopiesNothing() {
        var closes = 0
        approves = false
        let stage = view { closes += 1 }
        stage.press("https://mail.example  rat@example.com"); stage.press("Add…")
        XCTAssertTrue(stage.wait { stage.has(PassRatError.notApproved.localizedDescription) })
        XCTAssertEqual(closes, 0); XCTAssertEqual(secrets(), ["API_KEY", "DB_URL"])
    }

    func testLoginsThatCameFromAnotherMac() throws {
        try vault.change { next in
            let first = next.logins[0]
            next.logins.append(SealedLogin(id: UUID().uuidString.lowercased(), site: first.site, username: first.username, savedOn: "Air", savedAt: Date(), seals: [:]))
        }
        model.reload(); let stage = Stage(PickView(model: model, project: project, environment: "dev", close: {}))
        XCTAssertTrue(stage.has("Waiting for approval on your other Mac.")); XCTAssertTrue(stage.has("Two passwords exist."))
    }
}

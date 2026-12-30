import XCTest
@testable import PassRat
@testable import PassRatCore

final class PasskeyViewsTests: AppCase {
    private let page = "https://github.example"
    private func ask(_ user: String) -> PasskeyAsk { PasskeyAsk(site: "github.example", challenge: "AAAA", account: user == "rat" ? "cmF0" : "b3RoZXI", username: user) }
    private func make(_ user: String) throws { _ = try vault.makePasskey(ask(user), page: page) }
    private func log() -> String? { service.log.all.last?.what }

    func testWithoutAPasskeyForThePageNobodyIsAsked() throws {
        var asked = 0
        service.askPasskey = { _ in asked += 1; return .yes(nil) }
        let use = Request(action: "passkeyGet", site: page, from: "Chrome", passkey: PasskeyAsk(site: "github.example", challenge: "AAAA"))
        XCTAssertEqual(service.handle(use, fromChrome: true).code, "none"); XCTAssertEqual(asked, 0)
        // With one there, the same request does ask, so the first answer means something.
        try make("rat")
        XCTAssertNotEqual(service.handle(use, fromChrome: true).code, "none"); XCTAssertEqual(asked, 1)
    }

    func testSavingAPasskeyNeedsTouchID() throws {
        approves = false
        service.askPasskey = { _ in .yes(nil) }
        let save = Request(action: "passkeyCreate", site: page, from: "Chrome", passkey: ask("rat"))
        XCTAssertEqual(service.handle(save, fromChrome: true).code, "cancelled")
        XCTAssertEqual(service.vault.passkeys, []); XCTAssertEqual(log(), "Passkey on github.example not saved")
        XCTAssertEqual(asked, ["save a passkey for rat on github.example"])
    }

    func testSigningInNeedsTouchID() throws {
        try make("rat")
        approves = false
        service.askPasskey = { _ in .yes(self.service.vault.passkeys[0].id) }
        let use = Request(action: "passkeyGet", site: page, from: "Chrome", passkey: PasskeyAsk(site: "github.example", challenge: "AAAA"))
        XCTAssertEqual(service.handle(use, fromChrome: true).code, "cancelled")
        XCTAssertEqual(log(), "Passkey on github.example not used")
    }

    func testSaveQuestionAnswersWhatThePersonPressed() {
        var answers: [PasskeyChoice] = []
        let stage = Stage(PasskeyView(question: PasskeyQuestion(kind: .save, page: page, site: "github.example", username: "rat", choices: [])) { answers.append($0) })
        XCTAssertTrue(stage.has("Save a passkey for github.example?")); XCTAssertTrue(stage.has("Account: rat"))
        XCTAssertTrue(stage.has("You then sign in there with Touch ID instead of a password."))
        stage.press("Another Way"); stage.press("Cancel"); stage.press("Save…")
        XCTAssertEqual(answers, [.another, .cancel, .yes(nil)])
    }

    func testAlreadyHavingOneOnlyOffersOK() {
        var answers: [PasskeyChoice] = []
        let stage = Stage(PasskeyView(question: PasskeyQuestion(kind: .already, page: page, site: "github.example", username: "rat", choices: [])) { answers.append($0) })
        XCTAssertTrue(stage.has("You already have a passkey for github.example")); XCTAssertTrue(stage.has("PassRat already has a passkey for this account, so it doesn't need another one."))
        XCTAssertFalse(stage.buttons.contains { $0.words.contains("Cancel") }, "nothing to cancel")
        stage.press("OK")
        XCTAssertEqual(answers, [.yes(nil)])
    }

    /// The first account is chosen to begin with, and the person can pick another before signing in.
    func testSignInWithTheAccountThePersonChooses() throws {
        try make("rat"); try make("other")
        let choices = vault.passkeys
        var answers: [PasskeyChoice] = []
        let stage = Stage(PasskeyView(question: PasskeyQuestion(kind: .use, page: page, site: "github.example", username: "", choices: choices)) { answers.append($0) })
        XCTAssertTrue(stage.has("Sign in to github.example with a passkey?"))
        stage.press("Sign In…")
        let other = try XCTUnwrap(choices.first { $0.username == "other" })
        stage.press("other, saved " + other.savedAt.formatted(date: .abbreviated, time: .omitted))
        stage.press("Sign In…")
        stage.press("Cancel")
        XCTAssertEqual(answers, [.yes(choices[0].id), .yes(other.id), .cancel])
    }
}

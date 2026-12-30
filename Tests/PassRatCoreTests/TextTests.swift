import XCTest
@testable import PassRatCore

/// What the person or an agent reads when something can't be done.
final class TextTests: XCTestCase {
    /// Every problem has its own sentence. macOS would otherwise show "The operation couldn't be completed".
    private func check(_ problems: [LocalizedError], file: StaticString = #filePath, line: UInt = #line) {
        let texts = problems.map { $0.errorDescription ?? "" }
        XCTAssertEqual(Set(texts).count, problems.count, "two problems say the same", file: file, line: line)
        for (problem, text) in zip(problems, texts) {
            XCTAssertGreaterThan(text.count, 15, "\(problem)", file: file, line: line); XCTAssertTrue(text.hasSuffix("."), text, file: file, line: line)
            XCTAssertEqual(problem.localizedDescription, text, file: file, line: line)
        }
    }

    func testVault() {
        check([.badSite, .badLoginName, .badUsername, .loginExists, .tooManyChanges, .emptyPassword, .vaultDamaged("Why."), .keyMissing, .notFound, .notReady, .twoVersions, .notPaired, .notApproved,
               .fromElsewhere, .wasRemoved, .shortPassphrase, .wrongPassphrase, .badBackup, .badProjectName, .projectExists, .badEnvironment, .badSecretName, .emptySecret, .secretExists,
               .secretNotFound, .badPersonName, .badFileName, .fileTooLarge, .fileNotHere, .badPasskey, .badRegistration, .badCode, .codeNotFound] as [PassRatError])
        XCTAssertTrue(PassRatError.vaultDamaged("Made-up reason.").localizedDescription.hasSuffix("Made-up reason."))
    }

    func testStorageAndDevices() {
        check([.badAddress, .noKey, .refused, .noBucket, .unreachable, .failed(500), .notArrived, .keychain, .filesMissing, .needsCloud, .noWorker, .emptyLink] as [StoreProblem])
        XCTAssertTrue(StoreProblem.failed(507).localizedDescription.contains("507"))
        check([.badSerial, .refused, .already, .cutOff, .slowDown, .unreachable, .failed(500), .oldWorker, .wrongOwner, .tooEarly, .tooNew, .keychain] as [MemberProblem])
        check([.badName, .tooOld, .badAnswer, .gone, .unreachable, .refused(410)] as [PhoneProblem])
        XCTAssertEqual(Set([Refusal.scope, .off, .name, .damaged].map(\.words)).count, 4)
    }

    func testGitHub() {
        let all: [GitHubProblem] = [.noToken, .badToken, .refused, .notFound, .busy, .unreachable, .failed(500), .tooLarge, .unexpected, .keychain]
        check(all); XCTAssertTrue(GitHubProblem.failed(502).localizedDescription.contains("502"))
        XCTAssertEqual(all.filter(\.isFinal), [.noToken, .badToken, .busy, .unreachable])
    }

    func testFilesAndCommands() {
        check([.tooLarge, .notText, .encrypted, .nothingFound, .line(3), .nested("A"), .noColumns(["a", "b"])] as [Importer.Problem])
        check([.noFile, .tooLarge, .notText, .noKey, .twice, .notOneValue, .offLimits] as [Pointer.Problem])
        check([.noFolder, .notFound("made-up"), .tooLong] as [Command.Problem])
        check([.notSigned, .wrongApp, .cantReplace] as [Update.Problem])
    }
}

import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// A device that may add, change and delete, against the code of the Mac app.
final class ChangeTests: MemberCase {
    private func logins(_ vault: Vault) throws -> [String] { try vault.list().map { "\($0.title) \($0.username) \(try vault.openPassword(id: $0.id, context: ok).password)" } }
    private func allow(_ sharing: Sharing, _ vault: Vault, _ edits: Bool = true, shared: Set<String>? = nil) throws {
        let person = try XCTUnwrap(vault.people.first)
        try sharing.edit(person: person.id, name: person.name, shared: shared ?? person.shared, edits: edits, context: ok)
    }
    /// There and back.
    private func round(_ phone: Phone, _ sharing: Sharing) throws { try phone.sync(); sharing.sync(); XCTAssertNil(sharing.state.problem); try phone.sync() }
    private var file: String { "\(line.token!.device).passrat-changes" }

    func testReadOnlyUnlessAllowed() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins])
        XCTAssertNil(phone.vault.edits)
        XCTAssertThrowsError(try phone.vault.sendLogin(site: "two.example", username: "rat", password: "2")) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }
        XCTAssertThrowsError(try phone.vault.sendDelete(id: phone.logins[0].id)) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }

        // Not even with an app that sends changes anyway: made while it was allowed, read after it was taken away.
        try allow(sharing, vault); try phone.sync()
        try phone.vault.sendLogin(site: "two.example", username: "rat", password: "2")
        try phone.vault.sendDelete(id: try XCTUnwrap(phone.logins.first { $0.site == "https://one.example" }).id)
        try phone.sync()
        XCTAssertNotNil(bucket.files[file])
        try allow(sharing, vault, false)
        XCTAssertEqual(try logins(vault), ["https://one.example rat 1"])
        XCTAssertEqual(vault.people[0].edits, false)
        // Changing what it may open leaves the permission as it is.
        try allow(sharing, vault)
        try sharing.edit(person: vault.people[0].id, name: "Mine", shared: [Sharing.logins], context: ok)
        XCTAssertEqual(vault.people[0].edits, true)
    }

    func testAddEditAndDeleteLogins() throws {
        let (vault, sharing) = try mac()
        var phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins])
        try allow(sharing, vault); try phone.sync()

        // Usable on the phone at once, also after the app was closed, and before the Mac has it.
        try phone.vault.sendLogin(site: "two.example", username: " rat ", password: "2")
        phone = try self.phone()
        XCTAssertEqual(try logins(phone.vault), ["https://one.example rat 1", "https://two.example rat 2"])
        let new = try XCTUnwrap(phone.logins.last)
        XCTAssertTrue(new.received); XCTAssertTrue(phone.vault.isWaiting(id: new.id))
        XCTAssertThrowsError(try phone.vault.sendLogin(site: "two.example", username: "rat", password: "3")) { XCTAssertEqual($0 as? PassRatError, .loginExists) }
        try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://one.example rat 1", "https://two.example rat 2"])
        XCTAssertEqual(vault.contents.logins.last?.savedOn, "My iPhone")
        XCTAssertEqual(phone.vault.waitingChanges, []); XCTAssertFalse(phone.vault.isWaiting(id: new.id))
        XCTAssertEqual(try logins(phone.vault), try logins(vault))
        XCTAssertFalse(String(decoding: bucket.files[file]!, as: UTF8.self).contains("two.example"), "the Worker sees nothing")

        // Two edits and a new username before the Mac is back, then a delete.
        for password in ["3", "4"] { try phone.vault.sendLogin(site: "two.example", username: "rat", password: password, replacing: try XCTUnwrap(phone.logins.last).id) }
        try phone.vault.sendLogin(site: "two.example", username: "mouse", password: "5", replacing: phone.logins.last!.id)
        XCTAssertThrowsError(try phone.vault.sendLogin(site: "one.example", username: "rat", password: "5", replacing: phone.logins.last!.id)) { XCTAssertEqual($0 as? PassRatError, .loginExists) }
        try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://one.example rat 1", "https://two.example mouse 5"])
        try phone.vault.sendDelete(id: try XCTUnwrap(phone.logins.first).id)
        XCTAssertEqual(phone.logins.count, 1)
        try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://two.example mouse 5"])
        XCTAssertEqual(try logins(phone.vault), ["https://two.example mouse 5"])
        XCTAssertEqual(phone.vault.waitingChanges, [])
    }

    func testDoingItTwiceOrPuttingAnOldFileBackDoesNothing() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "2", replacing: phone.logins[0].id)
        try phone.vault.sendLogin(site: "two.example", username: "rat", password: "2")
        try phone.sync()
        let old = bucket.files[file]
        sharing.sync(); sharing.sync(); try phone.sync()
        // The answered ones are gone from the file, and nothing is left to answer.
        sharing.sync(); try phone.sync()
        XCTAssertEqual(phone.vault.edits?.done, [])
        try vault.save(site: "one.example", username: "rat", password: "3")
        try vault.delete(id: try XCTUnwrap(vault.list().first { $0.site == "https://two.example" }).id)
        bucket.files[file] = old
        sharing.sync()
        XCTAssertEqual(try logins(vault), ["https://one.example rat 3"])
        // Something else in its place is ignored, and one device's file doesn't count as another's.
        bucket.files[file] = Data("nonsense".utf8); sharing.sync()
        XCTAssertNil(sharing.state.problem)
    }

    func testBothChangedTheSameLogin() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "phone", replacing: phone.logins[0].id)
        try vault.save(site: "one.example", username: "rat", password: "mac")
        try round(phone, sharing)
        XCTAssertEqual(Set(try logins(vault)), ["https://one.example rat phone", "https://one.example rat mac"], "nothing is lost")
        XCTAssertEqual(phone.logins.compactMap(\.version).count, 2)
        // Editing one of them settles it.
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "both", replacing: phone.logins[0].id)
        try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://one.example rat both"])
    }

    func testOnlyWhatIsShared() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "hidden.example", username: "rat", password: "never")])
        let work = try vault.addProject(name: "work"), home = try vault.addProject(name: "home")
        try vault.saveSecrets([.init(name: "KEY", value: "k"), .init(name: "HIDDEN", value: "h")], project: home.id, environment: "dev")
        try join(phone, sharing, ["login/https://one.example/rat", work.id, Secret.scope(home.id, "dev", "KEY")])
        try allow(sharing, vault); try phone.sync()
        XCTAssertEqual(phone.vault.edits?.projects, [work.id])

        // A login that is there but not shared isn't replaced, and doesn't become visible.
        try phone.vault.sendLogin(site: "hidden.example", username: "rat", password: "guess")
        try phone.vault.sendDelete(id: try XCTUnwrap(phone.logins.first { $0.site.contains("hidden") }).id)
        try round(phone, sharing)
        XCTAssertEqual(phone.vault.waitingChanges.map(\.refusal), [.exists], "the delete of what never got there is dropped")
        XCTAssertEqual(phone.logins.map(\.site), ["https://one.example"])
        XCTAssertTrue(try logins(vault).contains("https://hidden.example rat never"))
        XCTAssertFalse(vault.people[0].shared.contains("login/https://hidden.example/rat"))
        try phone.vault.forgetChange(id: phone.vault.waitingChanges[0].id)
        XCTAssertEqual(phone.vault.waitingChanges, [])

        // A new one comes back to the phone, although not all logins are shared.
        try phone.vault.sendLogin(site: "name:Home Wi-Fi", username: "", password: "w")
        try round(phone, sharing)
        XCTAssertEqual(phone.logins.map(\.title), ["https://one.example", "Home Wi-Fi"])
        XCTAssertFalse(phone.vault.isWaiting(id: phone.logins[1].id))

        // Secrets: anything in a whole project, only the value of a single one.
        try phone.vault.sendSecret(name: "NEW", value: "n", project: work.id, environment: "dev")
        XCTAssertThrowsError(try phone.vault.sendSecret(name: "NEW", value: "n", project: home.id, environment: "dev")) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }
        let key = phone.vault.secrets(project: home.id)[0].id
        XCTAssertThrowsError(try phone.vault.sendSecret(name: "OTHER", value: "n", project: home.id, environment: "dev", replacing: key))
        try phone.vault.sendSecret(name: "KEY", value: "k2", project: home.id, environment: "dev", replacing: key)
        try round(phone, sharing)
        XCTAssertEqual(try vault.openSecrets(ids: vault.secrets(project: home.id).map(\.id), context: ok), ["KEY": "k2", "HIDDEN": "h"])
        XCTAssertEqual(try vault.openSecrets(ids: vault.secrets(project: work.id).map(\.id), context: ok), ["NEW": "n"])
        XCTAssertEqual(phone.vault.waitingChanges, [])
        try phone.vault.sendDelete(id: phone.vault.secrets(project: work.id)[0].id)
        try round(phone, sharing)
        XCTAssertEqual(vault.secrets(project: work.id), [])
    }

    /// What an altered app could send.
    func testForgedChanges() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "hidden.example", username: "rat", password: "never")])
        let work = try vault.addProject(name: "work")
        try vault.saveSecrets([.init(name: "HIDDEN", value: "h")], project: work.id, environment: "dev")
        try join(phone, sharing, ["login/https://one.example/rat"]); try allow(sharing, vault); try phone.sync()
        let device = line.token!.device, before = vault.contents, hidden = try XCTUnwrap(vault.list().first { $0.site.contains("hidden") }).id, secret = vault.secrets(project: work.id)[0].id
        func id() -> String { UUID().uuidString.lowercased() }
        func take(_ change: Change) throws -> [Edits.Answer] { try vault.take([change], from: device) }

        for target in [hidden, secret] { let change = Change(id: id(), replaces: [target]); XCTAssertEqual(try take(change), [.init(id: change.id, refusal: .scope)]) }
        // A project, a device or an id from nowhere can't be retired.
        for target in [work.id, device, before.mac, id()] { XCTAssertEqual(try take(Change(id: id(), replaces: [target])), []) }
        XCTAssertEqual(vault.contents, before)

        let seal = try XCTUnwrap(before.logins[0].seals[before.mac])
        func login(_ seals: [String: Seal], _ id: String = UUID().uuidString.lowercased(), site: String = "https://new.example") -> SealedLogin { SealedLogin(id: id, site: site, username: "rat", savedOn: "Someone", savedAt: .distantFuture, seals: seals) }
        for bad in [login([device: seal, before.mac: seal], "not-an-id"), login([device: seal, before.mac: seal], site: "http://new.example/path"), login([before.mac: seal])] {
            XCTAssertEqual(try take(Change(id: id(), login: bad)).map(\.refusal), [.scope])
        }
        XCTAssertEqual(try take(Change(id: id(), login: login([device: seal]))), [], "one this Mac couldn't open waits")
        let new = SealedSecret(id: id(), project: work.id, environment: "dev", name: "NEW", savedOn: "", savedAt: Date(), seals: [device: seal, before.mac: seal])
        XCTAssertEqual(try take(Change(id: id(), secret: new)).map(\.refusal), [.scope])
        XCTAssertEqual(vault.contents, before)

        // Seals for others are dropped, and the date and device are the Mac's own words.
        XCTAssertEqual(try take(Change(id: id(), login: login([device: seal, before.mac: seal, id(): seal]))).map(\.refusal), [nil])
        let saved = try XCTUnwrap(vault.contents.logins.last)
        XCTAssertEqual(Set(saved.seals.keys), [device, before.mac]); XCTAssertEqual(saved.savedOn, "My iPhone"); XCTAssertLessThanOrEqual(saved.savedAt, Date())
        XCTAssertEqual(try vault.take([Change(id: id(), replaces: [saved.id])], from: id()), [], "someone unknown")
    }

    func testTwoMacs() throws {
        let (vault, sharing) = try mac(), air = try mac("Air"), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        try sharing.share(in: root); try air.sharing.share(in: root)
        for _ in 0..<6 { sharing.sync(); air.sharing.sync() }
        for one in [sharing, air.sharing] { if let found = one.state.found.first { try one.approve(found, context: ok) } }
        for _ in 0..<4 { sharing.sync(); air.sharing.sync() }
        XCTAssertEqual(try logins(air.vault), ["https://one.example rat 1"])
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault)
        air.sharing.sync(); try phone.sync()
        XCTAssertEqual(air.vault.people.first?.edits, true)

        // Only the other Mac is on. The one that comes later doesn't do it again.
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "2", replacing: phone.logins[0].id)
        try round(phone, air.sharing)
        XCTAssertEqual(phone.vault.waitingChanges, [])
        XCTAssertEqual(try logins(air.vault), ["https://one.example rat 2"])
        for _ in 0..<2 { sharing.sync(); air.sharing.sync(); try phone.sync() }
        for one in [vault, air.vault, phone.vault] { XCTAssertEqual(try logins(one), ["https://one.example rat 2"]) }
    }

    func testRemovingTheDeviceTakesItsFileAway() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        try phone.vault.sendLogin(site: "two.example", username: "rat", password: "2"); try phone.sync()
        let name = file
        XCTAssertNotNil(bucket.files[name])
        try sharing.remove(person: vault.people[0].id)
        XCTAssertNil(bucket.files[name])
        XCTAssertThrowsError(try phone.sync())
        XCTAssertEqual(phone.logins, []); XCTAssertEqual(phone.vault.waitingChanges, [])
        XCTAssertEqual(vault.list(), [])
    }
}

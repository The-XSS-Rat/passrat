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
        XCTAssertEqual(vault.people[0].mayEdit, false)
        // What was waiting isn't done either when it is turned on again.
        try allow(sharing, vault); try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://one.example rat 1"])
        XCTAssertEqual(phone.vault.waitingChanges.map(\.refusal), [.off, .off])
        for change in phone.vault.waitingChanges { try phone.vault.forgetChange(id: change.id) }
        try phone.vault.sendLogin(site: "three.example", username: "rat", password: "3")
        try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://one.example rat 1", "https://three.example rat 3"])
        // Another name keeps the permission as it is.
        let grant = vault.people[0].edits
        try sharing.edit(person: vault.people[0].id, name: "Mine", shared: [Sharing.logins], edits: true, context: ok)
        XCTAssertEqual(vault.people[0].edits, grant)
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
        XCTAssertEqual(phone.vault.edits?.answers, [])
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
        XCTAssertEqual(phone.vault.edits?.projects, [work.id]); XCTAssertEqual(phone.vault.edits?.logins, false)

        // Of a login that is shared by itself, only the password.
        XCTAssertThrowsError(try phone.vault.sendLogin(site: "new.example", username: "rat", password: "2")) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }
        XCTAssertThrowsError(try phone.vault.sendLogin(site: "one.example", username: "mouse", password: "2", replacing: phone.logins[0].id)) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "2", replacing: phone.logins[0].id)
        try round(phone, sharing)
        XCTAssertEqual(try logins(vault), ["https://hidden.example rat never", "https://one.example rat 2"])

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
        let work = try vault.addProject(name: "work"), home = try vault.addProject(name: "home")
        try vault.saveSecrets([.init(name: "HIDDEN", value: "h")], project: work.id, environment: "dev")
        try join(phone, sharing, ["login/https://one.example/rat", home.id]); try allow(sharing, vault); try phone.sync()
        let device = line.token!.device, before = vault.contents, hidden = try XCTUnwrap(vault.list().first { $0.site.contains("hidden") }).id, secret = vault.secrets(project: work.id)[0].id
        let grant = try XCTUnwrap(vault.people[0].edits), one = try XCTUnwrap(vault.list().first { $0.site.contains("one") }).id
        func id() -> String { UUID().uuidString.lowercased() }
        func take(login: SealedLogin? = nil, secret: SealedSecret? = nil, _ replaces: [String] = [], from: String? = nil) throws -> [Refusal?] {
            let given = vault.content(for: vault.people[0], from: vault.shared, me: vault.thisMac(syncKey: Data()))
            return try vault.take([Change(id: id(), login: login, secret: secret, replaces: replaces, grant: grant)], from: from ?? device, given: given).map(\.refusal)
        }

        for target in [hidden, secret] { XCTAssertEqual(try take([target]), [.scope]) }
        // A project, a device or an id from nowhere can't be retired.
        for target in [work.id, device, before.mac, id()] { XCTAssertEqual(try take([target]), []) }
        XCTAssertEqual(try take(), [.damaged])

        let seal = try XCTUnwrap(before.logins[0].seals[before.mac]), broken = Seal(encapsulatedKey: Data("x".utf8), ciphertext: seal.ciphertext), huge = Seal(encapsulatedKey: seal.encapsulatedKey, ciphertext: Data(count: 70000))
        func login(_ seals: [String: Seal], _ id: String = UUID().uuidString.lowercased(), site: String = "https://one.example", _ username: String = "rat") -> SealedLogin { SealedLogin(id: id, site: site, username: username, savedOn: "Someone", savedAt: .distantFuture, seals: seals) }
        let both = [device: seal, before.mac: seal]
        for bad in [login(both, "not-an-id"), login(both, site: "http://one.example/path"), login([before.mac: seal]), login([device: seal, before.mac: broken]), login([device: seal, before.mac: huge])] {
            XCTAssertEqual(try take(login: bad, [one]), [.damaged])
        }
        XCTAssertEqual(try take(login: login([device: seal]), [one]), [], "without a seal for this Mac it waits")
        for bad in [login(both, site: "https://new.example"), login(both, site: "https://hidden.example"), login(both, "rat2")] { XCTAssertEqual(try take(login: bad, [one]).first, bad.id == "rat2" ? .damaged : .scope) }
        XCTAssertEqual(try take(login: login(both, id(), "mouse"), [one]), [.scope])
        func key(_ project: String, _ environment: String = "dev", _ name: String = "NEW") -> SealedSecret { SealedSecret(id: id(), project: project, environment: environment, name: name, savedOn: "", savedAt: Date(), seals: both) }
        XCTAssertEqual(try take(secret: key(work.id)), [.scope])
        XCTAssertEqual(try take(secret: key(home.id, "elsewhere")), [.scope])
        XCTAssertEqual(try take(secret: key(home.id, "dev", "DYLD_INSERT_LIBRARIES")), [.name])
        XCTAssertEqual(try take(login: login(both), [one], from: id()), [], "someone unknown")
        XCTAssertEqual(vault.contents, before)
        XCTAssertEqual(try copies(), [])

        // Seals for others are dropped, and the date and device are the Mac's own words. Nothing about the device changes.
        XCTAssertEqual(try take(login: login(both.merging([id(): seal]) { $1 }), [one]), [nil])
        let saved = try XCTUnwrap(vault.contents.logins.last)
        XCTAssertEqual(Set(saved.seals.keys), [device, before.mac]); XCTAssertEqual(saved.savedOn, "My iPhone"); XCTAssertLessThanOrEqual(saved.savedAt, Date())
        XCTAssertEqual(vault.people, before.people)
        // An id that was used and deleted never comes back.
        try vault.delete(id: saved.id)
        XCTAssertEqual(try take(login: login(both, saved.id)), [nil])
        XCTAssertFalse(vault.list().contains { $0.id == saved.id })

        // That seal was for another item, so nobody can open it. The old password is in the copy.
        let copy = try JSONDecoder().decode(Vault.File.self, from: Data(contentsOf: try XCTUnwrap(copies().first)))
        XCTAssertEqual(try vault.open(try XCTUnwrap(copy.logins.first { $0.id == one }), copy.mac, ok), "1")
    }
    private func copies() throws -> [URL] { try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Pro"), includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("vault-before-phone-") } }

    func testCopiesAreKeptForAWhile() throws {
        let (vault, _) = try mac(), folder = root.appendingPathComponent("Pro")
        for (index, days) in ([Int](repeating: 40, count: 25) + [Int](repeating: 10, count: 5)).enumerated() {
            let url = folder.appendingPathComponent("vault-before-phone-old-\(index).json")
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double(-days * 86400 - index))], ofItemAtPath: url.path)
        }
        try vault.saveCopy()
        let other = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("vault-copy-") })
        XCTAssertFalse(other.isEmpty)
        try vault.saveCopy(vault.contents, "vault-before-phone")
        XCTAssertEqual(try copies().count, 20)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("vault-copy-") }), other, "other copies are never deleted")
    }

    func testRefusedStaysRefused() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "two.example", username: "rat", password: "2")])
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        let two = try XCTUnwrap(phone.logins.last).id
        try phone.vault.sendDelete(id: two); try phone.sync()
        try sharing.edit(person: vault.people[0].id, name: "Mine", shared: ["login/https://one.example/rat"], edits: true, context: ok)
        XCTAssertEqual(vault.list().count, 2)
        // The Worker still has the same file when more is shared again.
        try sharing.edit(person: vault.people[0].id, name: "Mine", shared: [Sharing.logins], edits: true, context: ok)
        sharing.sync(); XCTAssertEqual(vault.list().count, 2)
        let old = bucket.files[file]
        try phone.sync()
        XCTAssertEqual(phone.vault.waitingChanges.map(\.refusal), [.scope])
        XCTAssertEqual(phone.logins.count, 2)
        // The phone took it out of its file. The old file put back is older than that, also for a Mac that was started again.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Pro/changes.json")); sharing.sync()
        bucket.files[file] = old; sharing.sync()
        XCTAssertEqual(vault.list().count, 2)
    }

    func testLoginsThatStayOnTheMac() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        let work = try vault.addProject(name: "work")
        try join(phone, sharing, [Sharing.logins, work.id]); try allow(sharing, vault); try phone.sync()
        try phone.vault.sendDelete(id: phone.logins[0].id); try phone.vault.sendLogin(site: "two.example", username: "rat", password: "2")
        try phone.sync()
        try sharing.setLeaveOut([Sharing.logins])
        XCTAssertEqual(try logins(vault), ["https://one.example rat 1"])
        try phone.sync()
        XCTAssertEqual(phone.vault.edits?.logins, false)
        XCTAssertEqual(phone.vault.waitingChanges.map(\.refusal), [.scope, .scope])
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
        XCTAssertEqual(air.vault.people.first?.mayEdit, true)

        // Only the other Mac is on. The one that comes later doesn't do it again.
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "2", replacing: phone.logins[0].id)
        try round(phone, air.sharing)
        XCTAssertEqual(phone.vault.waitingChanges, [])
        XCTAssertEqual(try logins(air.vault), ["https://one.example rat 2"])
        for _ in 0..<2 { sharing.sync(); air.sharing.sync(); try phone.sync() }
        for one in [vault, air.vault, phone.vault] { XCTAssertEqual(try logins(one), ["https://one.example rat 2"]) }
    }

    /// Both Macs read the same file before they hear from each other.
    func testTwoMacsAtOnceAndOneAddedLater() throws {
        let (vault, sharing) = try mac(), air = try mac("Air"), phone = try phone()
        try vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "two.example", username: "rat", password: "2")])
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        // Made when the phone knew only one Mac.
        try phone.vault.sendLogin(site: "one.example", username: "rat", password: "phone", replacing: phone.logins[0].id)
        let id = phone.logins[0].id, change = phone.vault.waitingChanges[0].id
        try sharing.share(in: root); try air.sharing.share(in: root)
        for _ in 0..<6 { sharing.sync(); air.sharing.sync() }
        for one in [sharing, air.sharing] { if let found = one.state.found.first { try one.approve(found, context: ok) } }
        for _ in 0..<4 { sharing.sync(); air.sharing.sync() }
        try round(phone, sharing)
        XCTAssertTrue(try logins(vault).contains("https://one.example rat 1"), "it waits, because the other Mac couldn't open it")
        XCTAssertEqual(phone.vault.waitingChanges.map(\.id), [change]); XCTAssertNil(phone.vault.waitingChanges[0].refusal)
        try phone.vault.resealChanges(context: ok)
        XCTAssertEqual(phone.vault.waitingChanges.map(\.id), [change]); XCTAssertEqual(phone.logins[0].id, id)
        try phone.sync()

        // At the same time, from the same file.
        let name = file, box = bucket.files[name]!, files = bucket.files
        sharing.sync()
        let mine = bucket.files
        bucket.files = files; air.sharing.sync()
        bucket.files.merge(mine) { theirs, _ in theirs }
        for (key, value) in mine where key.hasPrefix(vault.contents.mac) { bucket.files[key] = value }
        XCTAssertEqual(bucket.files[name], box)
        for _ in 0..<3 { sharing.sync(); air.sharing.sync(); try phone.sync() }
        for one in [vault, air.vault, phone.vault] {
            XCTAssertEqual(try logins(one), ["https://one.example rat phone", "https://two.example rat 2"])
            XCTAssertEqual(one.list()[0].id, id)
        }
        XCTAssertEqual(phone.vault.waitingChanges, [])
        XCTAssertEqual(vault.contents.logins.map(\.savedOn), air.vault.contents.logins.map(\.savedOn))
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

    /// A device picks the id of what it adds. With the id of a Mac or a project, deleting it again would take that away too.
    func testAnAddCannotTakeSomeoneElsesId() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        let work = try vault.addProject(name: "work")
        try vault.saveSecrets([.init(name: "KEY", value: "k")], project: work.id, environment: "dev")
        let file = try vault.addFile(Data("x".utf8), name: "made-up.txt", project: work.id)
        try join(phone, sharing, [Sharing.logins, work.id]); try allow(sharing, vault); try phone.sync()
        let device = line.token!.device, me = vault.contents.mac, grant = try XCTUnwrap(vault.people[0].edits), before = vault.contents
        let given = vault.content(for: vault.people[0], from: vault.shared, me: sharing.me)
        let seal = try XCTUnwrap(before.logins[0].seals[me])
        for id in [me, device, work.id, file] {
            let login = SealedLogin(id: id, site: "https://new.example", username: "rat", savedOn: "", savedAt: Date(), seals: [device: seal, me: seal])
            let secret = SealedSecret(id: id, project: work.id, environment: "dev", name: "NEW", savedOn: "", savedAt: Date(), seals: [device: seal, me: seal])
            for add in [Change(id: UUID().uuidString.lowercased(), login: login, grant: grant), Change(id: UUID().uuidString.lowercased(), secret: secret, grant: grant)] {
                let answers = try vault.take([add, Change(id: UUID().uuidString.lowercased(), replaces: [id], grant: grant)], from: device, given: given)
                XCTAssertEqual(answers.first?.refusal, .damaged)
            }
        }
        XCTAssertEqual(vault.contents, before)
    }

    private func id() -> String { UUID().uuidString.lowercased() }
    /// What a sync does with the changes of a device, without hearing from other Macs first.
    private func take(_ changes: [Change], _ vault: Vault, _ device: String) throws -> [Edits.Answer] {
        let person = try XCTUnwrap(vault.people.first { $0.id == device })
        return try vault.take(changes, from: device, given: vault.content(for: person, from: vault.shared, me: vault.thisMac(syncKey: Data())))
    }
    private func pair() throws -> (a: (vault: Vault, sharing: Sharing), b: (vault: Vault, sharing: Sharing)) {
        let a = try mac(), b = try mac("Air")
        try a.vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "two.example", username: "rat", password: "2")])
        try a.sharing.share(in: root); try b.sharing.share(in: root)
        for _ in 0..<6 { a.sharing.sync(); b.sharing.sync() }
        for one in [a.sharing, b.sharing] { if let found = one.state.found.first { try one.approve(found, context: ok) } }
        for _ in 0..<4 { a.sharing.sync(); b.sharing.sync() }
        return ((a.vault, a.sharing), (b.vault, b.sharing))
    }

    func testR1NarrowingOnOneMacIsNotUndoneByAnAdd() throws {
        let (a, b) = try pair(), phone = try phone()
        try join(phone, a.sharing, [Sharing.logins]); try allow(a.sharing, a.vault)
        b.sharing.sync(); try phone.sync()
        try phone.vault.sendLogin(site: "new.example", username: "rat", password: "n"); try phone.sync()
        // The owner takes all but one login and the permission away on the Air. The other Mac hasn't heard yet and does the add.
        let device = b.vault.people[0].id
        try b.vault.setPerson(id: device, name: "My iPhone", publicKey: b.vault.people[0].publicKey, syncKey: b.vault.people[0].syncKey, shared: ["login/https://one.example/rat"], edits: false, context: ok)
        let c = try JSONDecoder().decode(ChangeFile.self, from: XCTUnwrap(bucket.files[file])); XCTAssertNotNil(c.boxes[a.vault.contents.mac])
        XCTAssertEqual(try take(phone.vault.changesToSend(as: device), a.vault, device).map(\.refusal), [nil])
        for _ in 0..<3 { a.sharing.sync(); b.sharing.sync() }
        for vault in [a.vault, b.vault] { XCTAssertFalse(vault.people[0].mayEdit); XCTAssertEqual(vault.people[0].shared, ["login/https://one.example/rat"]) }
    }

    func testR2AGarbageSealDoesNotLoseThePassword() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        func copies() throws -> Set<String> { Set(try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.contains("vault-copy") || $0.contains("vault-before-phone") }) }
        let before = try copies(), device = line.token!.device, old = vault.contents.logins[0], grant = vault.people[0].edits
        // One that can be seen to be wrong, and one that only opening it would show.
        for bad in [Seal(encapsulatedKey: Data([1]), ciphertext: Data([2])), Seal(encapsulatedKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, ciphertext: Data(count: 40))] {
            _ = try take([Change(id: id(), login: SealedLogin(id: id(), site: old.site, username: "rat", savedOn: "", savedAt: Date(), seals: [device: bad, vault.contents.mac: bad]), replaces: [old.id], grant: grant)], vault, device)
            let kept = vault.contents.logins.contains { $0.id == old.id }
            XCTAssertTrue(try kept || copies() != before, "the old password is gone everywhere")
        }
        XCTAssertFalse(vault.contents.logins.contains { $0.id == old.id }, "the second one is done, so the copy counts")
    }

    func testR3EveryMacCanOpenAnAdd() throws {
        let (a, b) = try pair(), phone = try phone()
        try join(phone, a.sharing, [Sharing.logins]); try allow(a.sharing, a.vault); b.sharing.sync(); try phone.sync()
        try phone.vault.sendLogin(site: "new.example", username: "rat", password: "n")
        let device = line.token!.device; var changes = phone.vault.changesToSend(as: device)
        changes[0].login!.seals[b.vault.contents.mac] = nil // the phone hadn't heard of the Air
        let answers = try take(changes, a.vault, device)
        XCTAssertEqual(answers, [], "says done, but the Air can never open it")
    }

    func testR5RefusedOrOldChangesDoNotComeBack() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        try vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "two.example", username: "rat", password: "2")])
        try join(phone, sharing, [Sharing.logins]); try allow(sharing, vault); try phone.sync()
        try phone.vault.sendDelete(id: try XCTUnwrap(phone.logins.first { $0.site.contains("two") }).id); try phone.sync()
        let old = bucket.files[file]
        try allow(sharing, vault, false); sharing.sync()
        XCTAssertEqual(vault.list().count, 2)
        // Weeks later the owner turns it on again. The old file is still there, or was put back.
        bucket.files[file] = old
        try allow(sharing, vault); sharing.sync()
        XCTAssertEqual(vault.list().count, 2, "a change from before it was turned off was done")
    }
}

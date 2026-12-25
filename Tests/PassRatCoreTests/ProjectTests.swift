import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// A bucket in memory that can be switched off.
final class MemoryStore: SyncStore {
    var files: [String: Data] = [:], down = false, corrupt = false
    private func up() throws { if down { throw StoreProblem.unreachable } }
    func names() throws -> [String] { try up(); return files.keys.sorted() }
    func read(_ name: String) throws -> Data? { try up(); return corrupt ? files[name].map { Data($0.reversed()) } : files[name] }
    func write(_ name: String, _ data: Data) throws { try up(); files[name] = data }
    func delete(_ name: String) throws { try up(); files[name] = nil }
    func has(_ name: String) throws -> Bool { try up(); return files[name] != nil }
}

final class ProjectTests: XCTestCase {
    struct TestMac { let vault: Vault; let sharing: Sharing; let key: SoftKey; let syncKey: P256.KeyAgreement.PrivateKey }
    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!
    var folder: URL { root.appendingPathComponent("cloud") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func mac(_ name: String, key: SoftKey = SoftKey(), syncKey: P256.KeyAgreement.PrivateKey = .init()) throws -> TestMac {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: key, name: name)
        return TestMac(vault: vault, sharing: Sharing(vault: vault, directory: dir, syncKey: syncKey) { _ in self.bucket }, key: key, syncKey: syncKey)
    }
    func again(_ m: TestMac, _ name: String) throws -> TestMac { try mac(name, key: m.key, syncKey: m.syncKey) }
    func settle(_ macs: TestMac...) { for _ in 0..<4 { macs.forEach { $0.sharing.sync() } } }

    func everything(_ m: TestMac) throws -> [String] {
        let logins = try m.vault.list().map { "\($0.site) \(try m.vault.openPassword(id: $0.id, context: ok).password)" }
        return try logins + m.vault.projects.flatMap { project in
            try ["\(project.name)[\(project.environments.joined(separator: ","))]"] + m.vault.secrets(project: project.id).map {
                "\(project.name)/\($0.environment)/\($0.name)=\(try m.vault.openSecrets(ids: [$0.id], context: ok)[$0.name]!)\($0.twoVersions ? " (two)" : "")"
            }
        }
    }

    func fill(_ m: TestMac) throws -> Project {
        try m.vault.save(site: "a.example", username: "rat", password: "made-up-login")
        let project = try m.vault.addProject(name: "backend", environments: ["dev", "prod"])
        try m.vault.saveSecrets([.init(name: "API_KEY", value: "made-up-dev")], project: project.id, environment: "dev")
        try m.vault.saveSecrets([.init(name: "API_KEY", value: "made-up-prod")], project: project.id, environment: "prod")
        return project
    }

    func testProjects() throws {
        let m = try mac("Pro"), project = try fill(m)
        XCTAssertEqual(m.key.opens, 0, "saving must not need the private key")
        let raw = String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/vault.json")), as: UTF8.self)
        XCTAssertFalse(raw.contains("made-up"))
        XCTAssertEqual(try everything(again(m, "Pro")), ["https://a.example made-up-login", "backend[dev,prod]", "backend/dev/API_KEY=made-up-dev", "backend/prod/API_KEY=made-up-prod"])
        try m.vault.saveSecrets([.init(name: "API_KEY", value: "new")], project: project.id, environment: "dev")
        XCTAssertEqual(m.vault.secrets(project: project.id, environment: "dev").count, 1)
        XCTAssertThrowsError(try m.vault.addProject(name: " Backend "))
        for bad in ["", "1A", "A B", "A=B", "é"] { XCTAssertThrowsError(try m.vault.saveSecrets([.init(name: bad, value: "x")], project: project.id, environment: "dev"), bad) }
        XCTAssertThrowsError(try m.vault.saveSecrets([.init(name: "OK", value: "x"), .init(name: "EMPTY", value: "")], project: project.id, environment: "dev"))
        XCTAssertEqual(m.vault.secrets(project: project.id).count, 2, "all or none")
        try m.vault.deleteProject(id: project.id)
        XCTAssertEqual(try everything(m), ["https://a.example made-up-login"])
    }

    /// Moving a sealed value to another name, environment or project in the file must not work.
    func testASecretStaysWithItsProject() throws {
        let m = try mac("Pro"), project = try fill(m)
        let other = try m.vault.addProject(name: "other")
        let url = root.appendingPathComponent("Pro/vault.json"), good = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for (from, to) in [("\"environment\":\"prod\"", "\"environment\":\"dev2\""), ("\"project\":\"\(project.id)\"", "\"project\":\"\(other.id)\""), ("\"name\":\"API_KEY\"", "\"name\":\"OTHER\"")] {
            XCTAssertTrue(good.contains(from), from)
            try Data(good.replacingOccurrences(of: from, with: to).utf8).write(to: url)
            let changed = try again(m, "Pro")
            let moved = changed.vault.contents.secrets.first { $0.environment == "dev2" || $0.project == other.id || $0.name == "OTHER" }!
            XCTAssertThrowsError(try changed.vault.openSecrets(ids: [moved.id], context: ok))
        }
    }

    func testUpgradeKeepsLoginsAndTheOldFile() throws {
        let m = try mac("Pro")
        try m.vault.save(site: "a.example", username: "rat", password: "made-up")
        let url = root.appendingPathComponent("Pro/vault.json")
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        old["version"] = 2; old["projects"] = nil; old["secrets"] = nil
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        let next = try again(m, "Pro")
        XCTAssertEqual(try everything(next), ["https://a.example made-up"])
        let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Pro/vault-before-0.6.json"))) as! [String: Any]
        XCTAssertEqual(kept["version"] as? Int, 2)
        XCTAssertEqual(try JSONDecoder().decode(Vault.Shared.self, from: Data(#"{"logins":[],"retired":["x"]}"#.utf8)).projects, nil, "what 0.5 sends")
    }

    func pair(_ a: TestMac, _ b: TestMac) throws {
        for m in [a, b] { try m.sharing.share(in: folder) }
        settle(a, b)
        XCTAssertEqual(a.sharing.state.found.map(\.number), b.sharing.state.found.map(\.number))
        for m in [a, b] { try m.sharing.approve(try XCTUnwrap(m.sharing.state.found.first), context: ok) }
        settle(a, b)
        XCTAssertEqual(a.sharing.state.sharedWith.count, 1); XCTAssertEqual(b.sharing.state.sharedWith.count, 1)
    }

    func testTwoMacsShareProjects() throws {
        let a = try mac("Pro"), b = try mac("Air"), project = try fill(a)
        try pair(a, b)
        XCTAssertEqual(try everything(a), try everything(b))
        // Both change the same secret, the same project and different secrets at the same time.
        try a.vault.saveSecrets([.init(name: "API_KEY", value: "from-a"), .init(name: "ONLY_A", value: "1")], project: project.id, environment: "dev")
        try b.vault.saveSecrets([.init(name: "API_KEY", value: "from-b"), .init(name: "ONLY_B", value: "2")], project: project.id, environment: "eu")
        try b.vault.saveSecrets([.init(name: "API_KEY", value: "from-b")], project: project.id, environment: "dev")
        try b.vault.editProject(id: project.id, name: "renamed", environments: ["dev", "prod", "eu"])
        settle(a, b)
        XCTAssertEqual(try everything(a), try everything(b))
        XCTAssertEqual(a.vault.projects.map(\.name), ["renamed"])
        let two = a.vault.secrets(project: project.id, environment: "dev").filter(\.twoVersions)
        XCTAssertEqual(two.count, 2)
        try a.vault.keepSecret(id: two[0].id, context: ok)
        settle(a, b)
        XCTAssertEqual(b.vault.secrets(project: project.id, environment: "dev").map(\.name), ["API_KEY", "ONLY_A"])
        // A deleted project takes along what the other Mac adds to it later.
        try a.vault.deleteProject(id: project.id)
        try b.vault.saveSecrets([.init(name: "LATE", value: "x")], project: project.id, environment: "dev")
        settle(a, b)
        XCTAssertTrue(a.vault.projects.isEmpty && b.vault.projects.isEmpty)
        XCTAssertTrue(a.vault.contents.secrets.isEmpty && b.vault.contents.secrets.isEmpty)
    }

    func testBackupHoldsProjects() throws {
        let m = try mac("Pro"); _ = try fill(m)
        let file = try Backup.export(m.vault, passphrase: "a long made-up phrase", context: ok), fresh = try mac("New")
        XCTAssertEqual(try Backup.restore(file, passphrase: "a long made-up phrase", into: fresh.vault).added, 3)
        XCTAssertEqual(try everything(fresh), try everything(m))
        XCTAssertEqual(try Backup.restore(file, passphrase: "a long made-up phrase", into: fresh.vault).skipped, 3)
    }

    // MARK: R2

    func testMoveOneMacToR2AndBack() throws {
        let m = try mac("Pro"), project = try fill(m)
        let secret = try m.vault.addProject(name: "private")
        try m.vault.saveSecrets([.init(name: "K", value: "stays")], project: secret.id, environment: "dev")
        let report = try m.sharing.moveToCloud(place, store: bucket, leaveOut: [secret.id], tidy: false)
        XCTAssertEqual(report, .init(logins: 1, projects: 1, secrets: 2))
        XCTAssertEqual(m.sharing.state.home, .cloud); XCTAssertEqual(m.sharing.state.bucket, "passrat"); XCTAssertNil(m.sharing.state.problem)
        for (name, data) in bucket.files {
            for word in ["example", "backend", "API_KEY", "private", "Pro", "logins", "dev"] { XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(word), "\(word) in \(name)") }
        }
        // Without internet everything still works here, and it catches up later.
        bucket.down = true
        try m.vault.saveSecrets([.init(name: "OFFLINE", value: "1")], project: project.id, environment: "dev")
        m.sharing.sync()
        XCTAssertEqual(m.sharing.state.problem, StoreProblem.unreachable.localizedDescription)
        let before = bucket.files
        bucket.down = false
        let next = try again(m, "Pro"); next.sharing.sync()
        XCTAssertNil(next.sharing.state.problem); XCTAssertNotEqual(bucket.files, before)
        try next.sharing.moveFromCloud(to: nil, tidy: true)
        XCTAssertFalse(next.sharing.state.isOn); XCTAssertEqual(bucket.files.keys.filter { $0.hasSuffix("sync") }, [])
        XCTAssertEqual(next.vault.secrets(project: project.id).count, 3); XCTAssertEqual(next.vault.projects.count, 2)
    }

    func testNothingSwitchesWhenTheUploadIsBad() throws {
        let m = try mac("Pro"); _ = try fill(m)
        bucket.corrupt = true
        XCTAssertThrowsError(try m.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: true)) { XCTAssertEqual($0 as? StoreProblem, .notArrived) }
        XCTAssertFalse(m.sharing.state.isOn); XCTAssertFalse(try again(m, "Pro").sharing.state.isOn)
        XCTAssertEqual(try everything(m).count, 4)
    }

    func testTwoMacsMoveOneAfterTheOther() throws {
        for tidy in [false, true] {
            root = root.appendingPathComponent("\(tidy)"); bucket.files = [:]
            var a = try mac("Pro"), b = try mac("Air"), project = try fill(a)
            try pair(a, b)
            _ = try a.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: tidy)
            settle(a, b)
            // The Air is still on iCloud. Changes go both ways.
            try a.vault.saveSecrets([.init(name: "FROM_A", value: "1")], project: project.id, environment: "dev")
            try b.vault.saveSecrets([.init(name: "FROM_B", value: "2")], project: project.id, environment: "dev")
            a = try again(a, "Pro"); settle(a, b)
            XCTAssertTrue(a.sharing.state.moving); XCTAssertEqual(try everything(a), try everything(b)); XCTAssertEqual(a.vault.secrets(project: project.id).count, 4)
            _ = try b.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: tidy)
            settle(a, b)
            for m in [a, b] { XCTAssertFalse(m.sharing.state.moving); XCTAssertNil(m.sharing.state.folder); XCTAssertEqual(m.sharing.state.sharedWith.count, 1); XCTAssertNil(m.sharing.state.problem) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix("passrat-sync") }.count, tidy ? 0 : 2)
            try b.vault.saveSecrets([.init(name: "IN_R2", value: "3")], project: project.id, environment: "dev")
            settle(b, a)
            XCTAssertEqual(try everything(a), try everything(b)); XCTAssertEqual(a.vault.secrets(project: project.id).count, 5)
            // And back to iCloud, where old files may still be.
            try a.sharing.moveFromCloud(to: folder, tidy: tidy)
            settle(a, b)
            XCTAssertTrue(a.sharing.state.moving)
            try b.vault.editProject(id: project.id, name: "last", environments: ["dev"]); settle(a, b)
            XCTAssertEqual(a.vault.projects[0].name, "last")
            try b.sharing.moveFromCloud(to: folder, tidy: tidy)
            settle(a, b)
            for m in [a, b] { XCTAssertFalse(m.sharing.state.moving); XCTAssertEqual(m.sharing.state.home, .folder); XCTAssertNil(m.sharing.state.bucket) }
            XCTAssertEqual(bucket.files.count, tidy ? 0 : 4)
            project = a.vault.projects[0]
            try a.vault.deleteProject(id: project.id); settle(a, b)
            XCTAssertTrue(b.vault.projects.isEmpty)
        }
    }

    func testPairThroughR2() throws {
        let a = try mac("Wesley Pro"), b = try mac("Wesley Air"); _ = try fill(a)
        for m in [a, b] { _ = try m.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false) }
        settle(a, b)
        for data in bucket.files.values { XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Wesley")) }
        XCTAssertEqual(a.sharing.state.found.map(\.number), b.sharing.state.found.map(\.number))
        for m in [a, b] { try m.sharing.approve(try XCTUnwrap(m.sharing.state.found.first), context: ok) }
        settle(a, b)
        XCTAssertEqual(a.sharing.state.sharedWith.map(\.name), ["Wesley Air"]); XCTAssertFalse(a.sharing.state.looking)
        XCTAssertEqual(try everything(a), try everything(b))
        XCTAssertEqual(bucket.files.count, 4)
    }

    /// The vault of the first Mac is in R2, the second one never heard of R2. One click on each has to be enough.
    func testAMacInR2FindsOneThatUsesTheFolder() throws {
        var a = try mac("Wesley Pro"); let b = try mac("Air"), project = try fill(a)
        _ = try a.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        a = try again(a, "Wesley Pro"); a.sharing.sync()
        XCTAssertFalse(a.sharing.state.looking)
        try a.sharing.share(in: folder); try b.sharing.share(in: folder)
        settle(a, b)
        XCTAssertFalse(String(decoding: try Data(contentsOf: folder.appendingPathComponent("\(a.sharing.me.id).passrat-mac")), as: UTF8.self).contains("Wesley"))
        XCTAssertEqual(a.sharing.state.found.map(\.mac.name), ["Air"]); XCTAssertEqual(a.sharing.state.found.map(\.number), b.sharing.state.found.map(\.number))
        for m in [a, b] { try m.sharing.approve(try XCTUnwrap(m.sharing.state.found.first), context: ok) }
        settle(a, b)
        XCTAssertEqual(try everything(a), try everything(b)); XCTAssertEqual(try everything(b).count, 4)
        for m in [a, b] { XCTAssertEqual(m.sharing.state.sharedWith.count, 1); XCTAssertFalse(m.sharing.state.looking); XCTAssertNil(m.sharing.state.problem) }
        XCTAssertEqual(a.sharing.state.home, .cloud); XCTAssertEqual(b.sharing.state.home, .folder)
        // It stays that way after a restart, in both directions.
        a = try again(a, "Wesley Pro")
        try a.vault.saveSecrets([.init(name: "FROM_A", value: "1")], project: project.id, environment: "dev")
        try b.vault.saveSecrets([.init(name: "FROM_B", value: "2")], project: project.id, environment: "dev")
        settle(a, b)
        XCTAssertEqual(try everything(a), try everything(b)); XCTAssertEqual(a.vault.secrets(project: project.id).count, 4)
        // Without the other Mac nothing is left in the folder, and the first is in R2 only.
        try a.sharing.remove(mac: b.sharing.me.id); a.sharing.sync()
        XCTAssertFalse(a.sharing.state.moving); XCTAssertNil(a.sharing.state.folder); XCTAssertEqual(a.sharing.state.home, .cloud)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains(a.sharing.me.id) && !$0.hasPrefix(b.sharing.me.id) }, [])
    }

    func testLookingInTheFolderFromR2EndsByItself() throws {
        let a = try mac("Pro"); _ = try fill(a)
        _ = try a.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        _ = try a.vault.addFile(Data("made-up".utf8), name: "a.txt", project: a.vault.projects[0].id)
        try a.sharing.share(in: folder); settle(a)
        XCTAssertTrue(a.sharing.state.looking)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["\(a.sharing.me.id).passrat-mac"], "only the card, no files")
        a.sharing.stopLooking(); a.sharing.sync()
        XCTAssertFalse(a.sharing.state.looking); XCTAssertNil(a.sharing.state.folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        // R2 goes on without the folder.
        try FileManager.default.removeItem(at: folder); try Data().write(to: folder)
        XCTAssertThrowsError(try a.sharing.share(in: folder)); a.sharing.sync()
        XCTAssertNil(a.sharing.state.problem); XCTAssertEqual(a.sharing.state.home, .cloud)
    }

    func testAddresses() {
        let id = "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(R2Place(address: " https://\(id).eu.r2.cloudflarestorage.com/my-vault/ ", bucket: "")?.bucket, "my-vault")
        XCTAssertEqual(R2Place(address: "https://\(id).r2.cloudflarestorage.com", bucket: "my-vault")?.endpoint.absoluteString, "https://\(id).r2.cloudflarestorage.com")
        for bad in ["http://\(id).r2.cloudflarestorage.com/x-y", "https://evil.example/\(id).r2.cloudflarestorage.com", "https://\(id).r2.cloudflarestorage.com.evil.example/abc", "https://\(id).r2.cloudflarestorage.com", "https://\(id).r2.cloudflarestorage.com/a/b", "https://u@\(id).r2.cloudflarestorage.com/abc"] {
            XCTAssertNil(R2Place(address: bad, bucket: ""), bad)
        }
    }
}

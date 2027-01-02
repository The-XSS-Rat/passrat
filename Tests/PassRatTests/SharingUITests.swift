import CryptoKit
import LocalAuthentication
import SwiftUI
import XCTest
@testable import PassRat
@testable import PassRatCore

/// A web server on this Mac that gives the answers a test wants, so the real R2 code runs without leaving the Mac. Copied from the core tests.
final class StandInServer {
    struct Request { let method, path, query: String; let headers: [String: String]; let body: Data }
    struct Answer {
        var status = 200, headers: [String: String] = [:], body = Data()
        static func json(_ text: String, status: Int = 200) -> Answer { Answer(status: status, body: Data(text.utf8)) }
    }

    let url: URL
    private let lock = NSLock(), answer: (Request) -> Answer
    private var stopped = false

    init(_ answer: @escaping (Request) -> Answer) throws {
        self.answer = answer
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var place = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        place.sin_family = sa_family_t(AF_INET); place.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        guard status else { throw POSIXError(.EADDRNOTAVAIL) }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: place.sin_port))")!
        Thread.detachNewThread { [weak self] in
            defer { close(listener) }
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                self.serve(client)
            }
        }
    }
    func stop() {
        lock.withLock { stopped = true }
        let visit = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var place = sockaddr_in()
        place.sin_family = sa_family_t(AF_INET); place.sin_addr.s_addr = inet_addr("127.0.0.1"); place.sin_port = in_port_t(url.port!).bigEndian
        withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = connect(visit, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        close(visit)
    }

    private func serve(_ client: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        func more() -> Bool { let count = read(client, &chunk, chunk.count); if count > 0 { data.append(contentsOf: chunk[0..<count]) }; return count > 0 }
        while data.range(of: Data("\r\n\r\n".utf8)) == nil { guard more() else { return } }
        let end = data.range(of: Data("\r\n\r\n".utf8))!.upperBound
        let lines = String(decoding: data[..<end], as: UTF8.self).components(separatedBy: "\r\n"), first = lines[0].components(separatedBy: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() { if let cut = line.firstIndex(of: ":") { headers[line[..<cut].lowercased()] = line[line.index(after: cut)...].trimmingCharacters(in: .whitespaces) } }
        while data.count - end < Int(headers["content-length"] ?? "0")! { guard more() else { return } }
        let target = first[1].components(separatedBy: "?")
        let request = Request(method: first[0], path: target[0], query: target.dropFirst().joined(separator: "?"), headers: headers, body: Data(data[end...]))
        let answer = answer(request)
        var out = Data("HTTP/1.1 \(answer.status) Made up\r\nConnection: close\r\nContent-Length: \(answer.body.count)\r\n".utf8)
        for (name, value) in answer.headers { out.append(Data("\(name): \(value)\r\n".utf8)) }
        out.append(Data("\r\n".utf8))
        if first[0] != "HEAD" { out.append(answer.body) }
        out.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count { let count = write(client, bytes.baseAddress! + sent, bytes.count - sent); if count <= 0 { return }; sent += count }
        }
    }
}

/// R2 as far as PassRat uses it, for `StandInServer`. Objects live in `passrat/`, and the listing shows one name on each page.
final class StandInBucket {
    var files: [String: Data] = [:], broken = false
    func answer(_ request: StandInServer.Request) -> StandInServer.Answer {
        let name = String(request.path.dropFirst("/passrat/passrat/".count))
        guard request.path != "/passrat" else {
            let names = files.keys.sorted(), at = Int(request.query.components(separatedBy: "&").first { $0.hasPrefix("continuation-token=") }?.components(separatedBy: "=")[1] ?? "0")!
            let next = at + 1 < names.count ? "<NextContinuationToken>\(at + 1)</NextContinuationToken>" : ""
            return .json("<R>" + (names.isEmpty ? "" : "<Key>passrat/\(names[at])</Key>") + "<Key>else/where</Key>\(next)</R>")
        }
        switch request.method {
        case "PUT": files[name] = broken ? Data("other".utf8) : request.body; return .init()
        case "DELETE": files[name] = nil; return .init(status: 204)
        default:
            guard let data = files[name] else { return .init(status: 404) }
            let tag = "\"\(data.hashValue)\""
            return request.headers["if-none-match"] == tag ? .init(status: 304) : .init(headers: ["ETag": tag], body: data)
        }
    }
}

/// The Worker and the bucket as a device sees them. Copied from the core tests' MemberCase, on the made-up bucket of the app tests.
final class DeviceLine: MemberLine {
    let bucket: MemoryBucket
    var token: (text: String, serial: String, device: String)?, reads = 0, liar = false
    init(_ bucket: MemoryBucket) { self.bucket = bucket }

    private struct Serial: Decodable { let owner: String; let proof: Data }
    func redeem(access: Data, device: String) throws -> (token: String, owner: String, proof: Data) {
        let id = SHA256.hash(data: access).map { String(format: "%02x", $0) }.joined()
        guard let data = bucket.files["serial-\(id).json"], token == nil || token!.device == device else { throw MemberProblem.refused }
        let serial = try JSONDecoder().decode(Serial.self, from: data)
        bucket.files["used-\(id).json"] = Data("{\"device\":\"\(device)\"}".utf8)
        token = (UUID().uuidString, id, device)
        return (token!.text, serial.owner, liar ? Data(serial.proof.reversed()) : serial.proof)
    }
    /// Something else that goes wrong at the Worker.
    var problem: Error?
    private func check(_ text: String) throws -> String {
        if let problem { throw problem }
        guard let token, token.text == text, bucket.files["serial-\(token.serial).json"] != nil else { throw MemberProblem.cutOff }
        return token.device
    }
    func files(token: String) throws -> [(name: String, tag: String, at: Double)] {
        let device = try check(token)
        return bucket.files.filter { $0.key.hasSuffix("_\(device).passrat-sync") || ($0.key.hasPrefix("mail-") && $0.key.hasSuffix("-\(device).bin")) }.map { ($0.key, SHA256.hash(data: $0.value).description, 0) }
    }
    func file(_ name: String, token: String) throws -> Data? { _ = try check(token); reads += 1; return bucket.files[name] }
    func put(card: Data, token: String) throws { bucket.files["\(try check(token)).passrat-pc"] = card }
    func put(changes: Data, token: String) throws { bucket.files["\(try check(token)).passrat-changes"] = changes }
}

final class DeviceTokens: TokenPlace {
    var token: String?
    func load() -> String? { token }
    func save(_ token: String) { self.token = token }
    func delete() { token = nil }
}

/// A device of the person that uses a serial key: it joins, the Mac sees it, and both sides sync until the device has what the Mac shares.
func joinDevice(_ serial: String, on sharing: Sharing, line: DeviceLine, directory: URL) throws -> (vault: Vault, member: Member) {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let vault = try Vault(directory: directory, key: SoftKey(), name: "iPhone")
    let member = Member(directory: directory, vault: vault, syncKey: P256.KeyAgreement.PrivateKey(), tokens: DeviceTokens(), files: true) { _ in line }
    try member.join(serial)
    for _ in 0..<6 { sharing.sync(); try member.sync() }
    return (vault, member)
}

final class SharingUITests: AppCase {
    private var place: R2Place!, server: StandInServer!, cloud: StandInBucket!
    private var attention: [PassRat.Section] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // A made-up iCloud Drive, so nothing finds the real one.
        cloudDrive = dir.appendingPathComponent("iCloud")
        share.wantsAttention = { [unowned self] in attention.append($0) }
        cloud = StandInBucket(); Surroundings.bucket = Self.real.bucket
        server = try StandInServer(cloud.answer)
        place = R2Place(endpoint: server.url, bucket: "passrat")
    }
    override func tearDown() {
        if let place { R2Keychain.delete(place) }
        server?.stop()
        super.tearDown()
    }

    /// Another Mac of the person, named Air, in the same folder that this one uses. Both sides have been approved.
    private func pairedInFolder() throws -> (vault: Vault, sharing: Sharing) {
        let folder = dir.appendingPathComponent("cloud"), other = dir.appendingPathComponent("Air")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let vault = try Vault(directory: other, key: SoftKey(), name: "Air"), sharing = Sharing(vault: vault, directory: other, syncKey: P256.KeyAgreement.PrivateKey())
        share.share(in: folder)
        try sharing.share(in: folder)
        wait { share.sync(); sharing.sync(); return !asked.isEmpty }
        XCTAssertTrue(asked.first?.hasPrefix("share your passwords with Air.") ?? false, "asked once, with the name of the other Mac")
        wait { sharing.sync(); return !sharing.state.found.isEmpty }
        try sharing.approve(sharing.state.found[0], context: LAContext())
        wait { share.sync(); sharing.sync(); return share.state.sharedWith.count == 1 }
        return (vault, sharing)
    }

    func testNothingIsSharedBeforeAFolderOrCloudIsChosen() throws {
        XCTAssertFalse(share.state.isOn); XCTAssertFalse(share.isAsking); XCTAssertNil(share.place)
        XCTAssertThrowsError(try share.placeForPhones(), "no Worker without the bucket")
        share.share(in: nil)
        wait { !share.note.isEmpty }
        XCTAssertTrue(share.note.hasPrefix("PassRat can't use that folder."))
        XCTAssertFalse(share.busy); XCTAssertFalse(share.state.isOn)
        // Without a worker there are no links to ask for.
        share.loadLinks(); pump()
        XCTAssertTrue(share.links.isEmpty)
    }

    /// Lets queued work on the sharing queue finish.
    private func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }

    func testTheIcloudFolderIsOnlyUsedWhenThereIsOne() {
        XCTAssertEqual(ShareModel.usual?.path, dir.appendingPathComponent("iCloud/PassRat").path)
        cloudDrive = nil
        XCTAssertNil(ShareModel.usual, "no iCloud Drive, no folder offered")
    }

    func testAnotherMacInTheFolderIsAskedOnceAndSharesAfterBothApprove() throws {
        _ = try pairedInFolder()
        XCTAssertEqual(attention, [.storage], "the window comes to the front once")
        XCTAssertEqual(share.state.sharedWith.map(\.name), ["Air"])
        XCTAssertTrue(share.state.isOn); XCTAssertFalse(share.isAsking)
    }

    func testRemovingAMacAndStoppingSharingTakesEffect() throws {
        _ = try pairedInFolder()
        let mac = try XCTUnwrap(share.state.sharedWith.first)
        share.remove(mac)
        wait { share.state.sharedWith.isEmpty }
        XCTAssertEqual(share.note, "Air is removed.")
        share.stop()
        wait { !share.state.isOn }
        XCTAssertEqual(share.note, "")
        XCTAssertFalse(share.state.isOn)
    }

    func testMovingToR2AndBackKeepsTheKeyInTheKeychain() throws {
        let key = R2Key(id: "made-up-id", secret: "made-up-secret")
        var done: Bool?
        share.moveToCloud(place, key, leaveOut: [], tidy: false) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, true)
        XCTAssertTrue(share.note.hasPrefix("Done. 2 logins"), share.note)
        XCTAssertTrue(share.note.hasSuffix("are in R2, and PassRat read them back to check."), share.note)
        XCTAssertEqual(R2Keychain.load(place), key)
        XCTAssertEqual(share.state.home, .cloud); XCTAssertEqual(share.place?.bucket, "passrat")
        XCTAssertFalse(cloud.files.isEmpty, "the vault is in the bucket")

        share.setLeaveOut([Sharing.logins])
        wait { share.state.leaveOut == [Sharing.logins] }
        XCTAssertEqual(share.note, "")

        // Moving out to this Mac alone takes the key away again.
        done = nil
        share.moveFromCloud(to: nil, tidy: false) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, true)
        XCTAssertEqual(share.note, "Done. The vault is on this Mac only.")
        XCTAssertNil(R2Keychain.load(place))
        XCTAssertFalse(share.state.isOn)
    }

    func testMovingOutOfR2IntoAFolderKeepsTheKey() throws {
        let key = R2Key(id: "made-up-id", secret: "made-up-secret")
        var done: Bool?
        share.moveToCloud(place, key, leaveOut: [], tidy: false) { done = $0 }
        wait { done != nil }
        done = nil
        let folder = dir.appendingPathComponent("again")
        share.moveFromCloud(to: folder, tidy: false) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, true)
        XCTAssertEqual(share.note, "Done. The vault is shared through iCloud Drive again.")
        XCTAssertEqual(share.state.home, .folder)
        XCTAssertEqual(R2Keychain.load(place), key, "a move into a folder keeps the key for later")
    }

    func testAFailedMoveToR2LeavesTheOldKeyAsItWas() throws {
        // Nothing before: the key that was tried is taken away again.
        cloud.broken = true
        var done: Bool?
        share.moveToCloud(place, R2Key(id: "new-id", secret: "new-secret"), leaveOut: [], tidy: false) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, false)
        XCTAssertTrue(share.note.hasPrefix("That did not work. Nothing was switched, and your vault is still where it was."), share.note)
        XCTAssertNil(R2Keychain.load(place)); XCTAssertEqual(share.state.home, nil)

        // Before: the old key comes back.
        let old = R2Key(id: "old-id", secret: "old-secret")
        try R2Keychain.save(old, for: place)
        done = nil
        share.moveToCloud(place, R2Key(id: "new-id", secret: "new-secret"), leaveOut: [], tidy: false) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, false)
        XCTAssertEqual(R2Keychain.load(place), old)
    }

    func testReplacingTheKeyNeedsAPlaceAndWorks() throws {
        var done: Bool?
        share.replaceKey(R2Key(id: "x", secret: "y")) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, false)
        XCTAssertTrue(share.note.hasPrefix("That did not work. The old key is still in use."), share.note)

        let key = R2Key(id: "made-up-id", secret: "made-up-secret")
        done = nil
        share.moveToCloud(place, key, leaveOut: [], tidy: false) { done = $0 }
        wait { done != nil }
        let newKey = R2Key(id: "other-id", secret: "other-secret")
        done = nil
        share.replaceKey(newKey) { done = $0 }
        wait { done != nil }
        XCTAssertEqual(done, true)
        XCTAssertEqual(share.note, "The new key works.")
        XCTAssertEqual(R2Keychain.load(place), newKey)
    }

    func testTheKeychainOpensTheStoreOnlyWhenThereIsAKey() throws {
        XCTAssertThrowsError(try R2Keychain.open(place)) { XCTAssertEqual($0 as? StoreProblem, .noKey) }
        try R2Keychain.save(R2Key(id: "a", secret: "b"), for: place)
        XCTAssertTrue(try R2Keychain.open(place) is R2Store)
        R2Keychain.delete(place)
        XCTAssertNil(R2Keychain.load(place))
    }

    func testLinksAreMadeListedAndCancelled() throws {
        try moveToCloud()
        var made = ""
        share.makeLink("Text", hours: 24, { made = $0 }) { .text("made-up text") }
        wait { !made.isEmpty }
        XCTAssertTrue(made.hasPrefix("https://passrat.example.workers.dev/l/"))
        wait { share.links.count == 1 }
        XCTAssertEqual(share.links.first?.label, "Text")
        share.loadLinks()
        wait { share.links.count == 1 }

        // When the bucket can't be asked, the list keeps what it has.
        bucket.problem = StoreProblem.unreachable
        share.loadLinks(); pump()
        XCTAssertEqual(share.links.count, 1)
        XCTAssertNil(share.links.first?.opened)
        bucket.problem = nil

        share.cancel(share.links[0])
        wait { share.links.first?.cancelled == true }

        // Nothing to send is refused, and nothing is listed for it.
        var second = ""
        share.makeLink("Empty", hours: 1, { second = $0 }) { .text("") }
        wait { !share.note.isEmpty }
        XCTAssertEqual(share.note, "The link could not be made. " + StoreProblem.emptyLink.localizedDescription)
        XCTAssertEqual(second, "")
        XCTAssertEqual(share.links.count, 1)
    }

    func testLinksFromTheVaultNeedApprovalFirst() throws {
        try moveToCloud()
        var made = ""
        share.makeLink("API_KEY", hours: 1, approve: "send API_KEY in a one-time link", { made = $0 }) { _ in .text("made-up-value") }
        wait { !made.isEmpty }
        XCTAssertEqual(asked, ["send API_KEY in a one-time link"])
        XCTAssertTrue(made.hasPrefix("https://passrat.example.workers.dev/l/"))

        approves = false
        var refused = ""
        share.makeLink("API_KEY", hours: 1, approve: "send API_KEY in a one-time link", { refused = $0 }) { _ in .text("made-up-value") }
        wait { !share.note.isEmpty }
        XCTAssertEqual(share.note, PassRatError.notApproved.localizedDescription)
        XCTAssertEqual(refused, "")

        // Something from the vault that can't be read is not sent.
        approves = true
        var broken = ""
        share.makeLink("Broken", hours: 1, approve: "send it", { broken = $0 }) { _ in throw StoreProblem.noKey }
        wait { share.note == StoreProblem.noKey.localizedDescription }
        XCTAssertEqual(broken, "")
    }

    func testSerialKeysAreMadeAndCancelled() throws {
        try moveToCloud()
        var serial = ""
        share.makeSerial("My iPhone", [Sharing.logins], edits: false) { serial = $0 }
        wait { !serial.isEmpty }
        XCTAssertTrue(serial.hasPrefix("PR1"))
        wait { share.state.serials.count == 1 }
        XCTAssertEqual(share.state.serials.first?.name, "My iPhone")
        // Nothing to approve before a device showed its number.
        share.allow(try XCTUnwrap(share.state.serials.first))
        XCTAssertTrue(asked.isEmpty)

        var none = ""
        share.makeSerial("", [Sharing.logins], edits: false) { none = $0 }
        wait { !share.note.isEmpty }
        XCTAssertTrue(share.note.hasPrefix("The serial key could not be made."), share.note)
        XCTAssertEqual(none, "")

        share.cancel(try XCTUnwrap(share.state.serials.first))
        wait { share.state.serials.isEmpty }
    }

    func testAJoiningDeviceIsAskedAboutAndApprovedWithItsNumber() throws {
        try moveToCloud()
        share.wantsAttention = { [unowned self] in attention.append($0) }
        var serial = ""
        share.makeSerial("My iPhone", [Sharing.logins], edits: false) { serial = $0 }
        wait { !serial.isEmpty }
        let line = DeviceLine(bucket)
        let device = try joinDevice(serial, on: sharing, line: line, directory: dir.appendingPathComponent("iphone"))
        wait { share.sync(); return share.state.serials.contains { $0.number != nil } }
        XCTAssertTrue(share.isAsking)
        wait { attention.contains(.people) }
        let waiting = try XCTUnwrap(share.state.serials.first)

        share.allow(waiting)
        wait { !service.vault.people.isEmpty }
        XCTAssertTrue(asked.last?.hasPrefix("let My iPhone open what you share with it. Both should show ") ?? false, asked.last ?? "")
        try device.member.sync()
        XCTAssertEqual(device.member.state, .joined)

        // Changing what the device may open, and giving it the right to change things.
        let person = try XCTUnwrap(service.vault.people.first)
        XCTAssertFalse(person.mayEdit)
        var saved: Bool?
        share.edit(person, name: "My iPhone", shared: [Sharing.logins], edits: true) { saved = $0 }
        wait { saved != nil }
        XCTAssertEqual(saved, true)
        XCTAssertTrue(asked.last?.hasPrefix("let My iPhone add, change and delete what you share with it") ?? false)
        XCTAssertTrue(try XCTUnwrap(service.vault.people.first).mayEdit)

        // A refused approval changes nothing.
        approves = false
        saved = nil
        share.edit(person, name: "Renamed", shared: [], edits: false) { saved = $0 }
        wait { !share.note.isEmpty }
        XCTAssertEqual(saved, false)
        XCTAssertEqual(share.note, PassRatError.notApproved.localizedDescription)
        XCTAssertEqual(service.vault.people.first?.name, "My iPhone")
        approves = true

        // Removing it deletes its access.
        share.remove(person)
        wait { service.vault.people.isEmpty }
        XCTAssertEqual(share.note, "")
    }

    func testTheWorkerAddressMustLookLikeAnAddress() {
        share.connectWorker("not an address")
        wait { !share.note.isEmpty }
        XCTAssertEqual(share.note, "That isn't an address.")
        XCTAssertNil(share.worker)
    }

    func testSetupShowsWhatIsReadyAndOpensTheExtensionFolder() throws {
        let setup = SetupModel(Installer(app: dir.appendingPathComponent("PassRat.app"), home: dir))
        var allowed = 0, shared = 0
        mayFill = false
        func view() -> Stage { Stage(SetupView(model: share, setup: setup, allowFilling: { allowed += 1 }, share: { shared += 1 })) }

        setup.claude = nil; setup.chrome = nil
        var stage = view()
        XCTAssertTrue(stage.has("Connecting…")); XCTAssertTrue(stage.has("Preparing…"))
        stage.press("Allow…"); XCTAssertEqual(allowed, 1)
        stage.press("Share"); XCTAssertEqual(shared, 1)

        setup.claude = true; setup.chrome = true
        stage = view()
        XCTAssertTrue(stage.has("Connected. New Claude Code sessions can use it."))
        XCTAssertTrue(stage.has("To add it, open chrome://extensions in Chrome"))
        stage.press("Show Folder")
        XCTAssertEqual(opened.last, dir.appendingPathComponent("Applications/PassRat Chrome Extension"))

        setup.claude = false; setup.chrome = false
        stage = view()
        XCTAssertTrue(stage.has("Claude Code was not found on this Mac."))
        XCTAssertTrue(stage.has("PassRat couldn't write the extension folder."))
        XCTAssertFalse(stage.has("Show Folder"), "nothing to show without the folder")
    }

    func testPageFillingShowsItIsOnWithoutAButton() throws {
        mayFill = true
        let stage = Stage(SetupView(model: share, setup: SetupModel(Installer(app: dir.appendingPathComponent("PassRat.app"), home: dir)), allowFilling: {}, share: {}))
        XCTAssertTrue(stage.has("On.")); XCTAssertFalse(stage.has("Allow…"))
    }

    func testPageFillingIsRecheckedWhileTheWindowIsOpen() {
        mayFill = false
        let stage = Stage(SetupView(model: share, setup: SetupModel(Installer(app: dir.appendingPathComponent("PassRat.app"), home: dir)), allowFilling: {}, share: {}))
        XCTAssertTrue(stage.has("Lets PassRat put a password in a login page"))
        // The person turns it on in System Settings while the window is open.
        mayFill = true
        stage.settle(1.3)
        XCTAssertTrue(stage.has("On."), "the page follows the setting without a reopen")
    }

    func testOnlyAPassRatWorkerIsTaken() throws {
        try moveToCloud(); share.connectWorker("nope"); wait { !self.share.note.isEmpty }; XCTAssertEqual(share.note, "That isn't an address."); XCTAssertEqual(requests, [])
        for said in [nil, Data("hello".utf8)] {
            answer = said; share.note = ""; share.connectWorker("made-up.example.workers.dev"); wait { !self.share.note.isEmpty }; XCTAssertEqual(share.note, "There is no PassRat Worker at that address.")
        }
        answer = Data("{\"error\":\"cut_off\"}".utf8); share.connectWorker("made-up.example.workers.dev"); wait { self.share.worker == "made-up.example.workers.dev" }
        XCTAssertEqual(requests.last?.url?.absoluteString, "https://made-up.example.workers.dev/v1/files"); XCTAssertEqual(share.note, "")
    }

    func testAskingAServer() throws {
        let server = try StandInServer { _ in .json("{}") }; defer { server.stop() }
        XCTAssertEqual(Self.real.ask(URLRequest(url: server.url)), Data("{}".utf8))
        XCTAssertNil(Self.real.ask(URLRequest(url: URL(string: "http://127.0.0.1:1")!)))
    }

    /// A Keychain that is locked keeps nothing, and that is said.
    func testALockedKeychainIsSaid() {
        Surroundings.keychain.update = { _, _ in errSecInteractionNotAllowed }; Surroundings.keychain.find = { _, _ in errSecInteractionNotAllowed }
        XCTAssertThrowsError(try R2Keychain.save(R2Key(id: "a", secret: "b"), for: place)); XCTAssertNil(R2Keychain.load(place))
        XCTAssertThrowsError(try MemberKeychain().save("a")); XCTAssertThrowsError(try MemberKeychain().load())
        XCTAssertThrowsError(try GitHubKeychain.save("a")); XCTAssertNil(GitHubKeychain.load())
    }
}

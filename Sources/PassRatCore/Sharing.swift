import CryptoKit
import Foundation
import LocalAuthentication

/// Locks the sync files. It works without asking, because syncing runs by itself.
/// It can't open a password: those are sealed with the vault's own key.
public protocol SyncKey {
    var publicKey: P256.KeyAgreement.PublicKey { get }
    func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret
}
extension P256.KeyAgreement.PrivateKey: SyncKey {}
extension SecureEnclave.P256.KeyAgreement.PrivateKey: SyncKey {}

/// Keeps the vault in a place that all the person's Macs can reach: a folder that syncs, such as iCloud
/// Drive, or a bucket in their own Cloudflare R2.
///
/// Each Mac writes one file for each Mac it approved, encrypted with a key that only those two can work
/// out from their security chips. No key is ever in that place, and no two Macs write the same file, so
/// changes made at the same time can't overwrite each other. Passwords and values inside are sealed once
/// more, to a key that needs Touch ID.
public final class Sharing {
    public enum Home: String, Codable { case folder, cloud }

    struct Settings: Codable {
        var folder: String?
        var cloud: R2Place?
        /// The place in use. Version 0.5 had only folders and doesn't write this.
        var home: Home?
        /// Still using the other place too, until every Mac has moved.
        var leaving: Bool?
        /// Delete this Mac's files from the old place once everyone has left it.
        var tidy: Bool?
        /// Ids of projects that stay on this Mac, or `Sharing.logins`.
        var leaveOut: [String]?
        /// The host name of the person's Worker, for one-time links and other people's PCs.
        var worker: String?

        var now: Home { home ?? .folder }
        var other: Home { now == .folder ? .cloud : .folder }
        var places: [Home] { leaving == true ? [now, other] : [now] }
    }
    /// Stands for all logins in the list of what stays on this Mac.
    public static let logins = "logins"
    /// All sign-in codes, also later ones, for a device with a serial key.
    public static let codes = "codes"
    /// Takes a device with a serial key off the list of those that read the sign-up inbox. Unlike the others, it shares nothing.
    public static let noMailbox = "no-mailbox"
    private static let cardEnding = "passrat-mac", syncEnding = "passrat-sync", fileEnding = "passrat-file"
    /// How long a click on Share keeps looking for another Mac.
    static let patience: TimeInterval = 30 * 60

    public struct State: Equatable {
        public var home: Home?
        public var folder: String?
        public var bucket: String?
        /// Some Macs still have to move to the new place.
        public var moving = false
        public var leaveOut: Set<String> = []
        public var looking = false
        /// Macs that also clicked Share, with the number both should show.
        public var found: [Found] = []
        /// Approved here, but this Mac is not approved there yet.
        public var waitingFor: [Mac] = []
        public var sharedWith: [Mac] = []
        /// Serial keys that were made here and aren't finished.
        public var serials: [SerialState] = []
        public var problem: String?
        public var isOn: Bool { home != nil }
        public init() {}
    }
    public struct Found: Equatable, Identifiable {
        public let mac: Mac
        public let number: String
        public var id: String { mac.id + number }
    }
    public struct Report: Equatable { public let logins, projects, secrets: Int; public var files = 0 }

    let vault: Vault
    private let syncKey: SyncKey
    let me: Mac
    let settingsURL: URL
    private let openCloud: (R2Place) throws -> SyncStore
    /// Held for a whole operation, which can wait for the network or for Touch ID.
    let lock = NSLock()
    private(set) var settings: Settings?
    private var stores: [Home: SyncStore] = [:]
    private(set) var pairing: Pairing?
    /// Set while looking for this person's own Macs. Pairing with a PC goes on without it.
    private var lookingSince: Date?
    /// This Mac's card may be in the shared place.
    private var cardOut = true
    /// What became of the changes from each device that may make them.
    private var answers: [String: [Edits.Answer]] = [:]
    /// What each PC sent to show that it has its serial key.
    var proofs: [String: Data] = [:]
    private var allowed: [Pairing.Match] = []
    private var linkedBefore: [Mac] = []
    private var pairKeys: [Data: SymmetricKey] = [:]
    private var written: [String: Vault.Shared] = [:]
    private var cleaned: [Home: Set<String>] = [:]
    /// Files whose content is here and in that place.
    private var stored: [Home: Set<String>] = [:]

    private let stateLock = NSLock()
    private var current = State()
    /// What a window shows. Reading it never waits.
    public var state: State { stateLock.withLock { current } }
    func tell(_ edit: (inout State) -> Void) { stateLock.withLock { edit(&current) } }

    /// `openCloud` gets the key for a bucket, normally from the Keychain.
    public init(vault: Vault, directory: URL, syncKey: SyncKey, openCloud: @escaping (R2Place) throws -> SyncStore = { _ in throw StoreProblem.noKey }) {
        self.vault = vault
        self.syncKey = syncKey
        self.openCloud = openCloud
        me = vault.thisMac(syncKey: syncKey.publicKey.x963Representation)
        settingsURL = directory.appendingPathComponent("sharing.json")
        settings = (try? Data(contentsOf: settingsURL)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        // Sharing from 0.3.0, which used a typed code, never reached a second Mac.
        if settings?.now == .folder, vault.macs.allSatisfy({ $0.syncKey == nil }) { settings = nil }
        show()
        tell { $0.waitingFor = settings == nil ? [] : vault.macs }
    }

    /// The key for the sync files, in this device's security chip. Made the first time.
    public static func chipKey(directory: URL) throws -> SyncKey {
        let url = directory.appendingPathComponent("sync.bin")
        if !FileManager.default.fileExists(atPath: url.path) {
            let access = try EnclaveKey.access(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage)
            try Vault.writePrivate(SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access).dataRepresentation, to: url)
        }
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: Data(contentsOf: url))
    }

    public static func openOnThisMac(vault: Vault, directory: URL, openCloud: @escaping (R2Place) throws -> SyncStore) throws -> Sharing {
        Sharing(vault: vault, directory: directory, syncKey: try chipKey(directory: directory), openCloud: openCloud)
    }

    private func show() {
        let settings = settings
        tell {
            $0.home = settings?.now
            $0.folder = settings?.folder
            $0.bucket = settings?.cloud?.bucket
            $0.moving = settings?.leaving == true
            $0.leaveOut = Set(settings?.leaveOut ?? [])
            $0.looking = lookingSince != nil
            if settings == nil { $0 = State() }
        }
    }

    func set(_ next: Settings?) throws {
        if let next { try Vault.writePrivate(try JSONEncoder().encode(next), to: settingsURL) } else if FileManager.default.fileExists(atPath: settingsURL.path) {
            try FileManager.default.removeItem(at: settingsURL)
        }
        settings = next
        written = [:]; cleaned = [:]; stored = [:]
        show()
    }

    func store(_ home: Home) throws -> SyncStore {
        if let store = stores[home] { return store }
        let store: SyncStore
        switch home {
        case .folder: store = FolderStore(folder: URL(fileURLWithPath: settings?.folder ?? "/nonexistent"))
        case .cloud:
            guard let place = settings?.cloud else { throw StoreProblem.noKey }
            store = try openCloud(place)
        }
        stores[home] = store
        return store
    }

    // MARK: Sharing

    /// The one click. Starts looking for other Macs where the person clicked it too.
    /// A Mac in R2 looks in the folder too, because a new Mac knows nothing of the bucket. While that Mac stays
    /// there, both places are used. Without one, the folder is left again when looking ends.
    public func share(in folder: URL?) throws {
        try lock.withLock {
            if var next = settings, next.now == .cloud, next.leaving != true, let folder {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                next.folder = folder.path; next.leaving = true
                // What PassRat puts there now goes away with it, but not files that someone chose to keep there.
                next.tidy = try !FolderStore(folder: folder).names().contains { $0.hasSuffix(".\(Self.fileEnding)") }
                stores[.folder] = nil
                try set(next)
            }
            if settings == nil {
                guard let folder else { throw StoreProblem.unreachable }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                stores = [:]
                try set(Settings(folder: folder.path, home: .folder))
            }
            startLooking()
        }
        sync()
    }

    func stopLooking() { lock.withLock { lookingSince = nil } }

    private func startLooking() {
        pairing = newPairing()
        lookingSince = Date(); allowed = []
        linkedBefore = vault.macs.filter { mac in settings!.places.contains { (try? read(from: mac, in: $0)) != nil } }
        tell { $0.looking = true; $0.found = [] }
    }

    /// Other people can't read a bucket, but Cloudflare can, so this Mac's name isn't written there.
    private func newPairing() -> Pairing {
        Pairing(me: Mac(id: me.id, name: settings?.now == .cloud ? "Mac" : me.name, publicKey: me.publicKey, syncKey: me.syncKey))
    }

    /// Lets a found Mac open the passwords on this one. The person has compared the number and approved.
    public func approve(_ found: Found, context: LAContext) throws {
        try lock.withLock {
            let match = Pairing.Match(mac: found.mac, number: found.number)
            // Someone else's device never gets everything.
            guard pairing?.matches.contains(match) == true, !vault.people.contains(where: { $0.id == found.mac.id }) else { throw PassRatError.notPaired }
            try vault.approve([found.mac], context: context)
            for place in settings?.places ?? [] { if let theirs = try? read(from: found.mac, in: place) { try vault.merge(theirs, from: found.mac) } }
            try vault.dropEqualCopies(context: context)
            allowed.append(match)
        }
        sync()
    }

    /// Lets a found device of someone else open only what is shared with them. They can't change anything.
    public func approve(_ found: Found, name: String, shared: Set<String>, context: LAContext) throws {
        try lock.withLock {
            let match = Pairing.Match(mac: found.mac, number: found.number)
            guard pairing?.matches.contains(match) == true, let syncKey = found.mac.syncKey, !vault.macs.contains(where: { $0.id == found.mac.id }) else { throw PassRatError.notPaired }
            try vault.setPerson(id: found.mac.id, name: name, publicKey: found.mac.publicKey, syncKey: syncKey, shared: shared, edits: false, context: context)
            allowed.append(match)
        }
        sync()
    }

    /// Changes what someone may open, and with `edits` whether their device may change it. More needs approval, because those secrets are opened and sealed again.
    public func edit(person id: String, name: String, shared: Set<String>, edits: Bool, context: LAContext) throws {
        try lock.withLock {
            guard let person = vault.people.first(where: { $0.id == id }) else { throw PassRatError.notFound }
            try vault.setPerson(id: id, name: name, publicKey: person.publicKey, syncKey: person.syncKey, shared: shared, edits: edits, context: context)
        }
        sync()
    }

    /// They get nothing new from now on. What they opened before can't be taken back.
    public func remove(person id: String) throws {
        try vault.removePerson(id: id)
        // The next sync takes away what was shared, also when this can't be reached now.
        defer { sync() }
        try lock.withLock { try cutOff(id) }
    }

    /// Stops sharing with one of this person's own Macs. It keeps what it has, but gets nothing new, and nothing from it is taken in.
    public func remove(mac id: String) throws {
        // The next sync takes away its files, also when the shared place can't be reached now.
        defer { sync() }
        try lock.withLock {
            guard let mac = vault.macs.first(where: { $0.id == id }) else { return }
            // Its last changes first, so nothing that was only there is lost.
            for place in settings?.places ?? [] { if let theirs = try? read(from: mac, in: place) { try vault.merge(theirs, from: mac) } }
            try vault.removeMac(id: id)
            for place in settings?.places ?? [] {
                let store = try store(place)
                for name in try store.names() where name == "\(id).\(Self.cardEnding)" || (name.hasPrefix("\(id)_") && name.hasSuffix(".\(Self.syncEnding)")) { try store.delete(name) }
            }
        }
    }

    /// Takes in changes from the other Macs and hands out this one's.
    public func sync() {
        lock.withLock {
            guard let settings else { return }
            var problem: String?
            func attempt(_ work: () throws -> Void) {
                do { try work() } catch let error as StoreProblem { problem = problem ?? error.localizedDescription } catch {
                    problem = problem ?? "The shared folder can't be used right now. Changes stay on this Mac until it can."
                }
            }
            var linked: [Mac] = [], moved = true
            for mac in vault.macs {
                var newest: Vault.Shared?
                for place in settings.places {
                    attempt {
                        guard let theirs = try read(from: mac, in: place) else { return }
                        try vault.merge(theirs, from: mac)
                        if newest == nil || (theirs.at ?? .distantPast) > (newest!.at ?? .distantPast) { newest = theirs }
                    }
                }
                if newest != nil { linked.append(mac) }
                if newest?.home != settings.now { moved = false }
            }
            // Before publishing, so the answer goes along with the result.
            for person in vault.people where person.mayEdit { attempt { try takeChanges(from: person) } }
            attempt { try look(linked: linked) }
            // Content first, so nobody hears of a file before it can be fetched.
            for place in settings.places where place == settings.now || !vault.macs.isEmpty { attempt { try moveFiles(in: place) } }
            for place in settings.places { attempt { try publish(in: place) } }
            if settings.leaving == true, moved, lookingSince == nil, problem == nil { attempt { try leaveOldPlace(settings) } }
            let pcs = Set(waitingSerials.compactMap(\.device)), matches = (pairing?.matches ?? []).filter { !pcs.contains($0.mac.id) }, macs = vault.macs
            linked = macs.filter(linked.contains)
            tell {
                $0.looking = lookingSince != nil
                $0.found = matches.filter { !allowed.contains($0) }.map { Found(mac: $0.mac, number: $0.number) }
                $0.sharedWith = linked
                $0.waitingFor = macs.filter { !linked.contains($0) }
                $0.problem = problem
            }
            showSerials()
        }
    }

    /// Stops sharing at once, also when the shared place can't be reached.
    public func stop() throws {
        try lock.withLock {
            guard let settings else { return }
            for place in settings.places { try? removeFiles(in: place) }
            try backToThisMac()
        }
    }

    private func backToThisMac() throws {
        pairing = nil; lookingSince = nil
        try set(nil)
        stores = [:]
        try vault.forgetMacs()
    }

    // MARK: Moving

    /// Moves to R2. Nothing is switched until everything was read back from the bucket. The vault on this Mac stays
    /// complete, and the old shared folder keeps working until every approved Mac has moved.
    public func moveToCloud(_ place: R2Place, store cloud: SyncStore, leaveOut: Set<String>, tidy: Bool) throws -> Report {
        let report = try lock.withLock { () -> Report in
            if let cloud = cloud as? R2Store { try cloud.check() }
            try vault.saveCopy()
            let hadFolder = settings?.now == .folder && settings?.folder != nil
            let next = Settings(folder: settings?.folder, cloud: place, home: .cloud, leaving: hadFolder, tidy: tidy, leaveOut: leaveOut.sorted(), worker: settings?.worker)
            let report = try deliver(to: cloud, next)
            stores[.cloud] = cloud
            try set(next)
            if vault.macs.isEmpty { startLooking() }
            return report
        }
        sync()
        return report
    }

    /// Moves out of R2, to a synced folder or to this Mac alone. First takes in the last changes of the other Macs.
    public func moveFromCloud(to folder: URL?, tidy: Bool) throws {
        try lock.withLock {
            guard var next = settings, next.now == .cloud else { return }
            for mac in vault.macs { if let theirs = try read(from: mac, in: .cloud) { try vault.merge(theirs, from: mac) } }
            try moveFiles(in: .cloud)
            guard vault.filesMissing.isEmpty else { throw StoreProblem.filesMissing }
            try vault.saveCopy()
            guard let folder else {
                if tidy { try removeFiles(in: .cloud, content: vault.macs.isEmpty) }
                return try backToThisMac()
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            next.folder = folder.path; next.home = .folder; next.leaving = true; next.tidy = tidy
            let store = FolderStore(folder: folder)
            _ = try deliver(to: store, next)
            stores[.folder] = store
            pairing = nil; lookingSince = nil
            try set(next)
        }
        sync()
    }

    /// Uses another key for the same bucket, after trying it.
    public func useCloud(_ store: SyncStore) throws {
        try lock.withLock { if let store = store as? R2Store { try store.check() }; stores[.cloud] = store }
        sync()
    }
    public var place: R2Place? { lock.withLock { settings?.cloud } }

    /// Changes what stays on this Mac from now on. What was sent before is replaced at the next sync.
    public func setLeaveOut(_ ids: Set<String>) throws {
        try lock.withLock { guard var next = settings else { return }; next.leaveOut = ids.sorted(); try set(next) }
        sync()
    }

    /// Everyone who gets a file from this Mac in that place, and what is in it. A bucket also holds a copy that
    /// only this Mac can open, so the vault is there with one Mac too.
    private func outbox(_ settings: Settings, _ place: Home) -> [(Mac, Vault.Shared)] {
        let mine = content(settings)
        return (vault.macs + (place == .cloud ? [me] : [])).filter { $0.syncKey != nil }.map { ($0, mine) }
            + (place == settings.now ? vault.people.map { ($0.device, content(for: $0, from: mine, settings)) } : [])
    }

    private func content(for person: Person, from mine: Vault.Shared, _ settings: Settings) -> Vault.Shared {
        var content = vault.content(for: person, from: mine, me: me)
        if settings.leaveOut?.contains(Self.logins) == true { content.edits?.logins = false }
        content.edits?.answers = answers[person.id] ?? []
        return content
    }

    private func deliver(to store: SyncStore, _ next: Settings) throws -> Report {
        for (mac, content) in outbox(next, next.now) {
            let data = try lockUp(content, for: mac), name = file(from: me.id, to: mac.id)
            try store.write(name, data)
            guard try store.read(name) == data, try mac != me || same(unlock(data, from: me), content) else {
                try? store.delete(name)
                throw StoreProblem.notArrived
            }
        }
        let content = content(next)
        for file in content.files ?? [] {
            // One this Mac doesn't have yet comes later, from the Mac that has it.
            guard let data = vault.content(of: file.id) else { continue }
            let name = "\(file.id).\(Self.fileEnding)"
            try store.write(name, data)
            guard try store.read(name) == data else { try? store.delete(name); throw StoreProblem.notArrived }
        }
        return Report(logins: content.logins.count, projects: content.projects?.count ?? 0, secrets: content.secrets?.count ?? 0, files: content.files?.count ?? 0)
    }

    private func leaveOldPlace(_ settings: Settings) throws {
        var next = settings
        let old = next.other
        if next.tidy == true { try removeFiles(in: old, content: true) }
        if old == .folder { next.folder = nil } else { next.cloud = nil }
        next.leaving = nil; next.tidy = nil
        stores[old] = nil
        try set(next)
    }

    private func removeFiles(in place: Home, content: Bool = false) throws {
        let store = try store(place)
        if content { for name in try store.names() where name.hasSuffix(".\(Self.fileEnding)") { try store.delete(name) } }
        // Files another Mac wrote stay, because that Mac may still use them.
        for name in try store.names() where name == "\(me.id).\(Self.cardEnding)" || (name.hasPrefix("\(me.id)_") && name.hasSuffix(".\(Self.syncEnding)")) { try store.delete(name) }
    }

    // MARK: Finding the other Mac

    private func look(linked: [Mac]) throws {
        let now = try store(settings!.now), mine = "\(me.id).\(Self.cardEnding)"
        let pcs = try lookForPCs(in: now)
        // The other place may be out of reach. That is no reason to stop here.
        let places = [now] + settings!.places.dropFirst().compactMap { try? store($0) }
        var macs: [Card] = []
        if let since = lookingSince {
            for (index, store) in places.enumerated() {
                do { macs += try cards(in: store, mine).filter { card in !macs.contains { $0.id == card.id } } } catch { if index == 0 { throw error } }
            }
            let known = vault.people, removed = vault.contents.retired
            macs.removeAll { card in removed.contains(card.id) || linked.contains { $0.id == card.id } || known.contains { $0.id == card.id } || pcs.contains { $0.id == card.id } }
            // Done once a new Mac was approved on both sides and no other one is still looking.
            if (macs.isEmpty && !linked.allSatisfy(linkedBefore.contains)) || Date().timeIntervalSince(since) > Self.patience { lookingSince = nil; macs = [] }
        }
        if lookingSince != nil || !pcs.isEmpty {
            let pairing = pairing ?? newPairing(), before = pairing.card
            self.pairing = pairing
            pairing.step(macs + pcs)
            for (index, store) in places.enumerated() where index == 0 || lookingSince != nil {
                do { if try pairing.card != before || !store.has(mine) { try store.write(mine, try JSONEncoder().encode(pairing.card)) } } catch { if index == 0 { throw error } }
            }
            cardOut = true
            return
        }
        pairing = nil
        // Once is enough after looking ended. A folder is checked each time, because that costs nothing.
        for store in places where store is FolderStore || cardOut { try store.delete(mine) }
        cardOut = false
    }

    private func cards(in store: SyncStore, _ mine: String) throws -> [Card] {
        try store.names().filter { $0.hasSuffix(".\(Self.cardEnding)") && $0 != mine }.compactMap { name -> Card? in
            guard let data = try store.read(name), data.count < 1_000_000, let card = try? JSONDecoder().decode(Card.self, from: data),
                  card.id != me.id, "\(card.id).\(Self.cardEnding)" == name, UUID(uuidString: card.id) != nil,
                  !card.name.isEmpty, card.name.count <= 80, Vault.isShowable(card.name) else { return nil }
            return card
        }
    }

    // MARK: Sync files

    private func file(from: String, to: String) -> String { "\(from)_\(to).\(Self.syncEnding)" }

    private func key(for mac: Mac) throws -> SymmetricKey {
        guard let data = mac.syncKey else { throw PassRatError.notPaired }
        if let known = pairKeys[data] { return known }
        let key = try syncKey.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: data))
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
        pairKeys[data] = key
        return key
    }

    private func lockUp(_ content: Vault.Shared, for mac: Mac) throws -> Data {
        var content = content
        content.at = Date()
        return try AES.GCM.seal(try JSONEncoder().encode(content), using: key(for: mac), authenticating: Data("\(me.id)>\(mac.id)".utf8)).combined!
    }

    /// Nil when it wasn't made by that Mac for this one.
    private func unlock(_ data: Data, from mac: Mac) -> Vault.Shared? {
        open(data, from: mac, Data("\(mac.id)>\(me.id)".utf8)).flatMap { try? JSONDecoder().decode(Vault.Shared.self, from: $0) }
    }
    private func open(_ data: Data, from mac: Mac, _ context: Data) -> Data? {
        guard let box = try? AES.GCM.SealedBox(combined: data), let key = try? key(for: mac) else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: context)
    }

    /// Takes in what a device changed, when its owner allows that. Only the Worker brings changes, so only a bucket has them.
    private func takeChanges(from person: Person) throws {
        guard let settings, settings.now == .cloud else { return }
        let device = person.device, all = seenChanges
        guard let data = try store(.cloud).read("\(device.id).\(ChangeFile.ending)"), data.count <= ChangeFile.size,
              let box = (try? JSONDecoder().decode(ChangeFile.self, from: data))?.boxes[me.id], let plain = open(box, from: device, ChangeFile.context(from: device.id, to: me.id)),
              let file = try? JSONDecoder().decode(ChangeFile.Content.self, from: plain), file.format == 1 else { return }
        // Someone put an older one back.
        if let last = all[device.id]?.at, file.at < last { return }
        let before = all[device.id]?.refused.filter { old in file.changes.contains { $0.id == old.id } } ?? []
        let given = content(for: person, from: content(settings), settings)
        let new = try vault.take(file.changes.filter { change in !before.contains { $0.id == change.id } }, from: device.id, given: given)
        answers[device.id] = before + new
        var next = all
        next[device.id] = SeenChanges(at: file.at, refused: before + new.filter { $0.refusal != nil })
        if next != all { try Vault.writePrivate(try JSONEncoder().encode(next), to: seenURL) }
    }
    private var seenURL: URL { settingsURL.deletingLastPathComponent().appendingPathComponent("changes.json") }
    private var seenChanges: [String: SeenChanges] { (try? Data(contentsOf: seenURL)).flatMap { try? JSONDecoder().decode([String: SeenChanges].self, from: $0) } ?? [:] }

    private func read(from mac: Mac, in place: Home) throws -> Vault.Shared? { try store(place).read(file(from: mac.id, to: me.id)).flatMap { unlock($0, from: mac) } }

    private func content(_ settings: Settings) -> Vault.Shared {
        let all = vault.shared, out = Set(settings.leaveOut ?? [])
        return Vault.Shared(logins: out.contains(Self.logins) ? [] : all.logins, retired: all.retired,
                            projects: all.projects?.filter { !out.contains($0.id) }, secrets: all.secrets?.filter { !out.contains($0.project) },
                            name: me.name, people: all.people, exposed: all.exposed, files: all.files?.filter { !out.contains($0.project) }, home: settings.now,
                            passkeys: out.contains(Self.logins) ? nil : all.passkeys, registrations: out.contains(Self.logins) ? nil : all.registrations,
                            wanted: all.wanted.map { $0.filter { !out.contains($0.project) } }.flatMap { $0.isEmpty ? nil : $0 },
                            codes: out.contains(Self.logins) ? nil : all.codes)
    }

    private func same(_ a: Vault.Shared?, _ b: Vault.Shared) -> Bool { var a = a; a?.at = nil; return a == b }

    /// Sends the content of new files, fetches what this Mac doesn't have, and deletes what was deleted.
    private func moveFiles(in place: Home) throws {
        let store = try store(place), wanted = (content(settings!).files ?? []).map(\.id), first = stored[place] == nil
        var done = stored[place] ?? []
        if first || !done.isSubset(of: wanted) {
            let ending = ".\(Self.fileEnding)", retired = vault.shared.retired
            let there = first ? Set(try store.names().filter { $0.hasSuffix(ending) }.map { String($0.dropLast(ending.count)) }) : done.subtracting(wanted)
            // With one Mac, also what the person chose to leave out. With more, another Mac may still need it.
            for id in there where retired.contains(id) || (!first && vault.macs.isEmpty) {
                try store.delete("\(id).\(Self.fileEnding)")
            }
            done.formIntersection(wanted)
        }
        defer { stored[place] = done }
        for id in wanted where !done.contains(id) {
            let name = "\(id).\(Self.fileEnding)"
            if let data = vault.content(of: id) {
                if try !store.has(name) { try store.write(name, data) }
                done.insert(id)
            } else if let data = try store.read(name), try vault.keep(content: data, of: id) { done.insert(id) }
        }
    }

    private func publish(in place: Home) throws {
        let store = try store(place), outbox = outbox(settings!, place)
        for (mac, now) in outbox {
            let name = file(from: me.id, to: mac.id), mark = "\(place) \(name)"
            if written[mark] == now, try store.has(name) { continue }
            try store.write(name, try lockUp(now, for: mac))
            written[mark] = now
        }
        // Files for someone who was removed.
        let names = Set(outbox.map { file(from: me.id, to: $0.0.id) })
        guard cleaned[place] != names else { return }
        for name in try store.names() where name.hasPrefix("\(me.id)_") && name.hasSuffix(".\(Self.syncEnding)") && !names.contains(name) { try store.delete(name) }
        cleaned[place] = names
    }
}

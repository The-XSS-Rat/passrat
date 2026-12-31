import PassRatCore
import SwiftUI

/// This Mac as a device that joined another one with a serial key. What it gets goes into the vault here.
final class JoinModel: ObservableObject {
    @Published private(set) var state: Member.State
    @Published private(set) var busy = false
    @Published var note = ""
    /// The mails in the other Mac's sign-up inbox.
    @Published private(set) var mails: [Mail] = []

    private let member: Member
    private let queue = DispatchQueue(label: "joining")
    private var ticks = 0

    init(_ member: Member) {
        self.member = member
        state = member.state
        Timer.scheduledTimer(withTimeInterval: Surroundings.pause(3), repeats: true) { [weak self] _ in self?.tick() }
        sync()
    }

    static func member(_ vault: Vault, _ directory: URL) throws -> Member {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return Member(directory: directory, vault: vault, syncKey: try Sharing.chipKey(directory: directory), tokens: MemberKeychain(), files: true) { Surroundings.line($0, version) }
    }

    private var isJoining: Bool { if case .joining = state { return true }; return false }

    private func tick() {
        ticks += 1
        if isJoining || ticks % 10 == 0 { sync() }
    }

    func sync() {
        guard isJoining || state == .joined, !busy else { return }
        queue.async { [weak self, member] in
            var problem = ""
            do { try member.sync() } catch MemberProblem.cutOff {} catch { problem = error.localizedDescription }
            DispatchQueue.main.async { self?.refresh(problem) }
        }
    }
    func join(_ serial: String, done: @escaping (Bool) -> Void) { run(done) { try $0.join(serial) } }
    func leave() { run { try $0.leave() } }

    private func run(_ done: @escaping (Bool) -> Void = { _ in }, _ work: @escaping (Member) throws -> Void) {
        busy = true; note = ""
        queue.async { [weak self, member] in
            var problem = ""
            do { try work(member) } catch let error as MemberProblem { problem = error.localizedDescription } catch { problem = "That did not work." }
            DispatchQueue.main.async { self?.busy = false; self?.refresh(problem); done(problem.isEmpty) }
        }
    }

    private func refresh(_ problem: String) {
        if state != member.state { state = member.state }
        if mails != member.mails { mails = member.mails }
        if note != problem { note = problem }
    }
}

/// The token for the Worker, in this Mac's login Keychain. It only fetches files that are encrypted for this Mac.
struct MemberKeychain: TokenPlace {
    /// Test copies use another name, so they never touch the real one.
    private var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: (Bundle.main.bundleIdentifier ?? "PassRat") + ".device", kSecAttrAccount: "token"] }

    func load() throws -> String? {
        var found: CFTypeRef?
        let status = Surroundings.keychain.find(query.and([kSecReturnData: true]) as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw MemberProblem.keychain }
        return String(decoding: data, as: UTF8.self)
    }
    func save(_ token: String) throws {
        let data = Data(token.utf8)
        var status = Surroundings.keychain.update(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound { status = Surroundings.keychain.add(query.and([kSecValueData: data, kSecAttrLabel: "PassRat device token"]) as CFDictionary, nil) }
        guard status == errSecSuccess else { throw MemberProblem.keychain }
    }
    func delete() { _ = Surroundings.keychain.delete(query as CFDictionary) }
}

/// Uses a serial key on this Mac, and shows how that goes.
struct JoinBox: View {
    @ObservedObject var join: JoinModel
    @State private var typing = false
    @State private var leaving = false
    @State private var serial = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                switch join.state {
                case .none, .cutOff:
                    if join.state == .cutOff { words("The access of this Mac was removed, so what was shared with it is deleted here. Your own items are still here.").foregroundStyle(.orange) }
                    if typing {
                        TextField("Serial key", text: $serial, prompt: Text("PR1-…@…")).font(.body.monospaced()).textFieldStyle(.roundedBorder)
                        HStack {
                            Button("Use Key") { join.join(serial) { if $0 { serial = ""; typing = false } } }.disabled(serial.isEmpty)
                            Button("Cancel") { serial = ""; typing = false; join.note = "" }
                        }
                    } else {
                        HStack {
                            words("Got a serial key from another device? Use it here to get what is shared with this Mac.").foregroundStyle(.secondary)
                            Spacer()
                            Button("Use a Serial Key…") { typing = true }
                        }
                    }
                case .joining(let number):
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            if let number {
                                Text(number).font(.title.monospacedDigit())
                                words("Open Devices in PassRat on the Mac that made the key. Choose Allow there when it shows this same number.")
                            } else { HStack { ProgressView().controlSize(.small); words("The key works. Waiting for the Mac that made it. Keep PassRat open there.") } }
                        }
                        Spacer()
                        Button("Stop") { join.leave() }
                    }
                case .joined:
                    HStack {
                        Label("Gets what another device shares with it", systemImage: "checkmark.circle.fill")
                        Spacer()
                        Button("Leave…") { leaving = true }
                    }
                }
                if !join.note.isEmpty { words(join.note).foregroundStyle(.red) }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("This Mac").font(.headline) }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .disabled(join.busy)
        .alert("Stop using what is shared with this Mac?", isPresented: $leaving) {
            Button("Leave", role: .destructive) { join.leave() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("It is deleted here and stays on the device that shares it. Your own items stay. Coming back takes a new serial key.") }
    }
}

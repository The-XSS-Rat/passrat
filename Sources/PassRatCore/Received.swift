import Foundation

/// What another device shared with this one, as it was in the newest file. It can be used here like everything else,
/// but is changed only through its owner, see `Changes.swift`, never sent on, and gone when the other device takes it back.
struct Received: Codable, Equatable {
    let at: Date
    let logins: [SealedLogin]; let projects: [Project]; let secrets: [SealedSecret]; let files: [SealedFile]
    /// Set when this device may change things, and the Macs to seal them for.
    var edits: Edits?; var owners: [Owner]?
    /// Left out when none are shared.
    var codes: [SealedCode]?
}

extension Vault.File {
    func isReceived(_ id: String) -> Bool {
        guard let received else { return false }
        return receivedLogins.contains { $0.id == id } || receivedSecrets.contains { $0.id == id } || received.files.contains { $0.id == id } || (received.codes ?? []).contains { $0.id == id }
            || (received.projects.contains { $0.id == id } && !projects.contains { $0.id == id })
    }
}

extension Vault {
    func refuseReceived(_ id: String) throws { if contents.isReceived(id) { throw PassRatError.fromElsewhere } }

    /// Replaces what was received before. `device` is the id this device joined with.
    /// False when the file is older than the last one, or isn't meant for a device that joined.
    @discardableResult
    func receive(_ shared: Shared, as device: String) throws -> Bool {
        guard shared.kind == "member", shared.format == 1, let at = shared.at else { return false }
        var taken = false
        try change { next in
            if let last = next.received?.at, at < last { return }
            taken = true
            // Sealed to this vault's own key, so from here on it is found under this vault's own id.
            func mine<T: Sealed>(_ items: [T], not own: [T]) -> [T] {
                var seen = Set(own.map(\.id))
                return items.filter { $0.isValid && $0.seals[device] != nil && seen.insert($0.id).inserted }.map { item in
                    var item = item
                    item.seals = [next.mac: item.seals[device]!]
                    return item
                }
            }
            var seen: Set<String> = []
            let codes = mine(shared.codes ?? [], not: next.allCodes)
            next.received = Received(at: at, logins: mine(shared.logins, not: next.logins), projects: (shared.projects ?? []).filter { $0.isValid && seen.insert($0.id).inserted },
                                     secrets: mine(shared.secrets ?? [], not: next.secrets), files: mine(shared.files ?? [], not: next.files), edits: shared.edits, owners: shared.owners, codes: codes.isEmpty ? nil : codes)
            next.settle(shared.edits?.answers ?? [])
        }
        return taken
    }

    /// Deletes everything that was received, the content of files included.
    func forgetReceived() throws { try change { $0.received = nil; $0.changes = nil } }

    /// Ids of received files whose content isn't here yet.
    var receivedFilesMissing: [String] { (contents.received?.files ?? []).map(\.id).filter { content(of: $0) == nil } }
}

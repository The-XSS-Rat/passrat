import CryptoKit
import Foundation
import LocalAuthentication

/// What a window may show about a saved file.
public struct StoredFile: Equatable, Identifiable {
    public let id, project, name: String
    public let size: Int
    public let savedAt: Date
    public let ready, here, twoVersions, exposed: Bool
    /// Shared with this device by another one.
    public var received = false
    /// Stands for this one file when it is shared by itself.
    public var scope: String { "\(project)//\(id)" }
}

/// A file in a project. What is sealed is a random key for this file only. The content is encrypted with that key
/// and kept next to the vault, so the vault itself stays small.
struct SealedFile: Sealed {
    let id, project, name: String
    let size: Int
    /// SHA-256 of the encrypted content, so a swapped or damaged copy is noticed before it's kept.
    let hash: Data
    let savedOn: String
    let savedAt: Date
    var seals: [String: Seal]

    var scopes: [String] { [project, "\(project)//\(id)"] }
    var boundParts: [String] { ["file", id, project, name, String(size), hash.base64EncodedString()] }
    // The id becomes a file name, so nothing but a UUID will do.
    var isValid: Bool { UUID(uuidString: id) != nil && id == id.lowercased() && Self.isName(name) && Vault.isShowable(savedOn) && Vault.isShowable(project) && size >= 0 && hash.count == 32 }
    func isSame(as other: SealedFile) -> Bool { project == other.project && name == other.name }

    /// It is used as a file name again later, so it can't point to another folder.
    static func isName(_ text: String) -> Bool { !text.isEmpty && Vault.isShowable(text) && !text.contains("/") && !text.contains("\\") && !text.contains(":") && !text.hasPrefix(".") && text.utf8.count <= 240 }
}

extension Vault {
    public static let largestFile = 45_000_000

    public func files(project: String) -> [StoredFile] {
        let file = contents, all = file.allFiles.filter { $0.project == project }
        return all.map { item in
            StoredFile(id: item.id, project: item.project, name: item.name, size: item.size, savedAt: item.savedAt, ready: item.seals[file.mac] != nil,
                       here: FileManager.default.fileExists(atPath: contentURL(item.id).path), twoVersions: all.contains { $0.id != item.id && $0.isSame(as: item) }, exposed: file.exposed.contains(item.id), received: file.isReceived(item.id))
        }.sorted { ($0.name.lowercased(), $0.savedAt, $0.id) < ($1.name.lowercased(), $1.savedAt, $1.id) }
    }

    /// A file with the same name in the same project is replaced.
    @discardableResult
    public func addFile(_ data: Data, name: String, project: String) throws -> String {
        guard SealedFile.isName(name) else { throw PassRatError.badFileName }
        guard data.count <= Self.largestFile else { throw PassRatError.fileTooLarge }
        try refuseReceived(project)
        let id = UUID().uuidString.lowercased(), key = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(data, using: key, authenticating: Self.fileMark(id)).combined!
        let item = SealedFile(id: id, project: project, name: name, size: data.count, hash: Data(SHA256.hash(data: box)), savedOn: self.name, savedAt: Date(), seals: [:])
        do {
            try change { next in
                guard next.projects.contains(where: { $0.id == project }) else { throw PassRatError.notFound }
                try write(box, id)
                try add([(item, key.withUnsafeBytes { Data($0) }.base64EncodedString())], to: &next, \.files)
            }
        } catch { try? FileManager.default.removeItem(at: contentURL(id)); throw error }
        return id
    }

    public func deleteFile(id: String) throws {
        try refuseReceived(id)
        try change { next in retire(&next, \.files) { $0.id == id } }
    }

    /// Needs the person's approval, like a password.
    public func openFile(id: String, context: LAContext) throws -> (name: String, data: Data) {
        let file = contents
        guard let item = file.allFiles.first(where: { $0.id == id }) else { throw PassRatError.notFound }
        guard let box = content(of: id) else { throw PassRatError.fileNotHere }
        guard let key = Data(base64Encoded: try open(item, file.mac, context)), let sealed = try? AES.GCM.SealedBox(combined: box),
              let data = try? AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: Self.fileMark(id)) else { throw PassRatError.vaultDamaged("The content of \(item.name) is damaged.") }
        return (item.name, data)
    }

    private static func fileMark(_ id: String) -> Data { Data("passrat-file-v1 \(id)".utf8) }

    // MARK: Encrypted content

    func contentURL(_ id: String) -> URL { filesFolder.appendingPathComponent("\(id).bin") }

    private func write(_ box: Data, _ id: String) throws {
        try FileManager.default.createDirectory(at: filesFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.writePrivate(box, to: contentURL(id))
    }

    /// Nil when it isn't here, or isn't what was saved.
    func content(of id: String) -> Data? {
        guard let item = contents.allFiles.first(where: { $0.id == id }), let data = try? Data(contentsOf: contentURL(id)), Data(SHA256.hash(data: data)) == item.hash else { return nil }
        return data
    }

    /// False when the content isn't the one that belongs to this file.
    func keep(content data: Data, of id: String) throws -> Bool {
        var right = false
        // Inside `change`, so the file can't be deleted halfway.
        try change { next in
            guard let item = next.allFiles.first(where: { $0.id == id }), Data(SHA256.hash(data: data)) == item.hash else { return }
            try write(data, id)
            right = true
        }
        return right
    }

    public var filesMissing: [String] { contents.files.filter { !FileManager.default.fileExists(atPath: contentURL($0.id).path) }.map(\.name) }
}

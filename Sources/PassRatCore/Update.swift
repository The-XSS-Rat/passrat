import CryptoKit
import Foundation
import Security

/// A new version of PassRat that arrives through a synced folder. The folder isn't trusted: only a file
/// signed with the release key is installed, and that key can't leave the security chip of the Mac
/// where PassRat is built.
///
/// The file is an ordinary zip with PassRat.app in it. The signature sits in the zip's comment and
/// covers every byte before it.
public struct Update {
    public enum Problem: LocalizedError, Equatable {
        case notSigned, wrongApp, cantReplace
        public var errorDescription: String? {
            switch self {
            case .notSigned: return "It isn't signed with your release key, or it was changed after signing."
            case .wrongApp: return "The app inside isn't a complete PassRat of the version it says it is."
            case .cantReplace: return "PassRat couldn't replace itself in the Applications folder. Install the new version by hand."
            }
        }
    }

    private static let magic = Data("PassRatUpdate-v1".utf8)
    private static let digits = 10, signatureSize = 64
    private static var trailerSize: Int { magic.count + digits + signatureSize }
    public static let largest = 100_000_000

    public let build: Int
    let zip: Data

    /// Accepts the file only when the release key signed exactly these bytes.
    public init(file: Data, key: P256.Signing.PublicKey) throws {
        guard file.count > Self.trailerSize, file.count <= Self.largest,
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: file.suffix(Self.signatureSize)) else { throw Problem.notSigned }
        let signed = file.dropLast(Self.signatureSize), trailer = signed.suffix(Self.magic.count + Self.digits)
        guard key.isValidSignature(signature, for: signed), trailer.prefix(Self.magic.count) == Self.magic,
              let build = Int(String(decoding: trailer.suffix(Self.digits), as: UTF8.self)) else { throw Problem.notSigned }
        self.build = build
        zip = file
    }

    /// Makes an update out of a plain zip.
    public static func seal(zip: Data, build: Int, sign: (Data) throws -> P256.Signing.ECDSASignature) throws -> Data {
        // A zip without a comment ends with this 22-byte record, whose last two bytes are the comment's length.
        guard zip.count > 22, Data(zip.suffix(22).prefix(4)) == Data([0x50, 0x4b, 5, 6]), Data(zip.suffix(2)) == Data([0, 0]),
              build > 0, String(build).count <= digits else { throw Problem.wrongApp }
        var file = Data(zip.dropLast(2))
        file.append(contentsOf: [UInt8(trailerSize & 0xff), UInt8(trailerSize >> 8)])
        file.append(magic)
        file.append(Data(String(format: "%0\(digits)d", build).utf8))
        file.append(try sign(file).rawRepresentation)
        return file
    }

    /// Unpacks the new app next to the current one and checks it. Nothing is replaced yet.
    public func unpack(toReplace app: URL, requirement: SecRequirement) throws -> URL {
        guard let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        else { throw Problem.cantReplace }
        do {
            let archive = folder.appendingPathComponent("update.zip")
            try zip.write(to: archive)
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", archive.path, folder.path]
            ditto.standardError = FileHandle.nullDevice
            try ditto.run()
            ditto.waitUntilExit()
            try FileManager.default.removeItem(at: archive)
            let new = folder.appendingPathComponent("PassRat.app")
            let info = NSDictionary(contentsOf: new.appendingPathComponent("Contents/Info.plist"))
            // The same signer as the running app, so macOS keeps treating it as the same app.
            var code: SecStaticCode?
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
            guard ditto.terminationStatus == 0, info?["CFBundleVersion"] as? String == String(build),
                  SecStaticCodeCreateWithPath(new as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw Problem.wrongApp }
            return new
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error as? Problem ?? Problem.cantReplace
        }
    }

    /// Swaps the two apps in one step, so there is never a moment without a complete PassRat.
    /// The old one goes to the Trash.
    public static func replace(_ app: URL, with new: URL) throws {
        guard renamex_np(new.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            discard(new)
            throw Problem.cantReplace
        }
        try? trash(new)
        discard(new)
    }

    /// Tests put something else here, so nothing made up lands in the real Trash.
    static var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    public static func discard(_ new: URL) { try? FileManager.default.removeItem(at: new.deletingLastPathComponent()) }

    /// What macOS uses to recognise the running app.
    public static func ownRequirement() -> SecRequirement? { ownRequirement([]) }
    /// The Apple team in the certificate of the running app. Empty when it has none.
    public static func ownTeam() -> String {
        var me: SecCode?, file: SecStaticCode?, info: CFDictionary?
        _ = SecCodeCopySelf([], &me)
        _ = me.map { SecCodeCopyStaticCode($0, [], &file) }
        _ = file.map { SecCodeCopySigningInformation($0, SecCSFlags(rawValue: kSecCSSigningInformation), &info) }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
    }
    static func ownRequirement(_ flags: SecCSFlags) -> SecRequirement? {
        var me: SecCode?, file: SecStaticCode?, requirement: SecRequirement?
        guard SecCodeCopySelf(flags, &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &file) == errSecSuccess, let file,
              SecCodeCopyDesignatedRequirement(file, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }
}

/// Looks through folders for a newer version.
public final class UpdateFinder {
    public struct Found { public let file: URL; public let update: Update }
    public struct Refused: Equatable { public let file: URL; public let mark: String; public let problem: Update.Problem }

    private let key: P256.Signing.PublicKey
    private let build: Int
    private var seen: [String: String] = [:]
    private var judged: Set<String> = []

    public init(key: P256.Signing.PublicKey, build: Int) { self.key = key; self.build = build }

    /// A file counts only once it looks the same twice in a row, so one that is still being copied isn't judged.
    public func look(in folders: [URL]) -> (found: Found?, refused: [Refused]) {
        var best: Found?, refused: [Refused] = [], now: [String: String] = [:]
        for folder in folders {
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                guard url.pathExtension.lowercased() == "zip", url.lastPathComponent.lowercased().hasPrefix("passrat"),
                      let info = try? FileManager.default.attributesOfItem(atPath: url.path), info[.type] as? FileAttributeType == .typeRegular,
                      let size = info[.size] as? Int, let date = info[.modificationDate] as? Date else { continue }
                let mark = "\(url.path) \(size) \(date.timeIntervalSince1970)"
                now[url.path] = mark
                guard seen[url.path] == mark, !judged.contains(mark) else { continue }
                guard size <= Update.largest else { judged.insert(mark); refused.append(Refused(file: url, mark: mark, problem: .notSigned)); continue }
                // Not readable can mean not downloaded yet. It's tried again next time.
                guard let data = try? Data(contentsOf: url) else { continue }
                do {
                    let update = try Update(file: data, key: key)
                    // An older or equal version is left alone: another Mac may still need the file.
                    if update.build <= build { judged.insert(mark) } else if update.build > best?.update.build ?? 0 { best = Found(file: url, update: update) }
                } catch {
                    judged.insert(mark)
                    refused.append(Refused(file: url, mark: mark, problem: .notSigned))
                }
            }
        }
        seen = now
        return (best, refused)
    }

    /// Stops trying a file that turned out not to work.
    public func giveUp(on found: Found) { if let mark = seen[found.file.path] { judged.insert(mark) } }
}

// Signs a PassRat update. The key is made in this Mac's security chip and can't be copied out of it.
// Every signature needs Touch ID or the Mac password, so nothing can release a version on its own.
import CryptoKit
import Foundation
import LocalAuthentication
import PassRatCore

let keyFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PassRat Release/signing-key.bin")

func stop(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(1) }

func releaseKey(_ context: LAContext) throws -> SecureEnclave.P256.Signing.PrivateKey {
    try .init(dataRepresentation: Data(contentsOf: keyFile), authenticationContext: context)
}

let arguments = CommandLine.arguments
do {
    switch arguments.dropFirst().first {
    case "new-key":
        guard !FileManager.default.fileExists(atPath: keyFile.path) else { stop("This Mac already has a release key.") }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error)
        else { throw error!.takeRetainedValue() }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try key.dataRepresentation.write(to: keyFile, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        print(key.publicKey.x963Representation.base64EncodedString())
    case "sign" where arguments.count == 6:
        guard let build = Int(arguments[3]) else { stop("The build must be a number.") }
        let context = LAContext()
        context.localizedReason = "release PassRat \(arguments[4]) to your Macs"
        let key = try releaseKey(context)
        guard key.publicKey.x963Representation == releasePublicKey.x963Representation else { stop("This Mac's release key isn't the one PassRat trusts.") }
        let sealed = try Update.seal(zip: Data(contentsOf: URL(fileURLWithPath: arguments[2])), build: build) { try key.signature(for: $0) }
        _ = try Update(file: sealed, key: releasePublicKey)
        try sealed.write(to: URL(fileURLWithPath: arguments[5]), options: .atomic)
    default:
        stop("Usage: passrat-release new-key | sign <zip> <build> <version> <output>")
    }
} catch { stop("Not signed: \(error.localizedDescription)") }

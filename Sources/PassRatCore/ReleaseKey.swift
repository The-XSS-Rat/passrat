import CryptoKit
import Foundation

/// The public half of the release key. The private half is in the security chip of the Mac where PassRat
/// is built. If that Mac is lost, make a new key, put its public half here and install by hand once.
public let releasePublicKey = try! P256.Signing.PublicKey(x963Representation: Data(base64Encoded:
    "BFSC3k1p75xMykwHTnvHvkA8l/GMzRdXTXO8OS5Zp+z1aTtz+doWE0dUhWY1Xw57T4Tytxora5i8KZwLxjZljfw=")!)

import CryptoKit
import Foundation

/// GitHub only takes secrets in libsodium's sealed box: X25519, BLAKE2b, XSalsa20 and Poly1305. CryptoKit has just the
/// first, so the rest is here. It can only lock: opening needs GitHub's private key. The tests compare it with libsodium.
enum Sodium {
    static func seal(_ message: Data, for publicKey: Data, using sender: Curve25519.KeyAgreement.PrivateKey = .init()) throws -> Data {
        let mine = sender.publicKey.rawRepresentation
        let shared = try notEmpty(sender.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: publicKey)).withUnsafeBytes { [UInt8]($0) })
        let key = hsalsa(shared, [UInt8](repeating: 0, count: 16)), nonce = blake2b([UInt8](mine + publicKey), length: 24)
        return mine + Data(box([UInt8](message), nonce, key))
    }

    /// Some public keys give only zeros, which anyone can guess. CryptoKit refuses those itself, as far as we know.
    static func notEmpty(_ shared: [UInt8]) throws -> [UInt8] {
        guard shared.contains(where: { $0 != 0 }) else { throw CryptoKitError.invalidParameter }
        return shared
    }

    /// `crypto_secretbox`: the tag, then the message.
    static func box(_ message: [UInt8], _ nonce: [UInt8], _ key: [UInt8]) -> [UInt8] {
        let inner = hsalsa(key, Array(nonce[0..<16])), rest = Array(nonce[16..<24])
        var stream: [UInt8] = [], count: UInt64 = 0
        stream.reserveCapacity(message.count + 96)
        while stream.count < message.count + 32 { stream += salsa(inner, rest + bytes(count)); count += 1 }
        let sealed = zip(message, stream.dropFirst(32)).map { $0 ^ $1 }
        return poly1305(sealed, Array(stream[0..<32])) + sealed
    }

    // MARK: Salsa20

    private static func word(_ b: [UInt8], _ i: Int) -> UInt32 { UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24 }
    private static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { [UInt8]($0) } }

    private static func start(_ key: [UInt8], _ input: [UInt8]) -> [UInt32] {
        let k = (0..<8).map { word(key, $0 * 4) }, n = (0..<4).map { word(input, $0 * 4) }
        return [0x61707865, k[0], k[1], k[2], k[3], 0x3320646e, n[0], n[1], n[2], n[3], 0x79622d32, k[4], k[5], k[6], k[7], 0x6b206574]
    }

    private static func rounds(_ x: inout [UInt32]) {
        func turn(_ v: UInt32, _ n: UInt32) -> UInt32 { v << n | v >> (32 - n) }
        func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            x[b] ^= turn(x[a] &+ x[d], 7); x[c] ^= turn(x[b] &+ x[a], 9); x[d] ^= turn(x[c] &+ x[b], 13); x[a] ^= turn(x[d] &+ x[c], 18)
        }
        for _ in 0..<10 {
            mix(0, 4, 8, 12); mix(5, 9, 13, 1); mix(10, 14, 2, 6); mix(15, 3, 7, 11)
            mix(0, 1, 2, 3); mix(5, 6, 7, 4); mix(10, 11, 8, 9); mix(15, 12, 13, 14)
        }
    }

    private static func salsa(_ key: [UInt8], _ input: [UInt8]) -> [UInt8] {
        let first = start(key, input)
        var x = first
        rounds(&x)
        return zip(x, first).flatMap { bytes($0 &+ $1) }
    }

    static func hsalsa(_ key: [UInt8], _ input: [UInt8]) -> [UInt8] {
        var x = start(key, input)
        rounds(&x)
        return [0, 5, 10, 15, 6, 7, 8, 9].flatMap { bytes(x[$0]) }
    }

    // MARK: Poly1305, in five parts of 26 bits

    static func poly1305(_ message: [UInt8], _ key: [UInt8]) -> [UInt8] {
        let part: UInt64 = 0x3ffffff
        func split(_ b: [UInt8]) -> [UInt64] { // 17 bytes
            let t = (0..<4).map { UInt64(word(b, $0 * 4)) }
            return [t[0] & part, (t[0] >> 26 | t[1] << 6) & part, (t[1] >> 20 | t[2] << 12) & part, (t[2] >> 14 | t[3] << 18) & part, t[3] >> 8 | UInt64(b[16]) << 24]
        }
        var clamped = Array(key[0..<16])
        for i in [3, 7, 11, 15] { clamped[i] &= 15 }
        for i in [4, 8, 12] { clamped[i] &= 252 }
        let r = split(clamped + [0])
        var h = [UInt64](repeating: 0, count: 5)
        for at in stride(from: 0, to: message.count, by: 16) {
            var block = Array(message[at..<min(at + 16, message.count)]) + [1]
            block += [UInt8](repeating: 0, count: 17 - block.count)
            let m = split(block)
            for i in 0..<5 { h[i] += m[i] }
            var d = [UInt64](repeating: 0, count: 5)
            for i in 0..<5 { for j in 0..<5 { d[(i + j) % 5] += h[i] * r[j] * (i + j > 4 ? 5 : 1) } }
            var carry: UInt64 = 0
            for i in 0..<5 { d[i] += carry; carry = d[i] >> 26; h[i] = d[i] & part }
            h[0] += carry * 5
            h[1] += h[0] >> 26; h[0] &= part
        }
        for _ in 0..<2 {
            var carry: UInt64 = 0
            for i in 0..<5 { h[i] += carry; carry = h[i] >> 26; h[i] &= part }
            h[0] += carry * 5
        }
        // Minus 2^130 - 5 when it is at least that, without a branch on the secret.
        var g = h, carry: UInt64 = 5
        for i in 0..<5 { g[i] += carry; carry = g[i] >> 26; g[i] &= part }
        let take = 0 &- carry
        for i in 0..<5 { h[i] = h[i] & ~take | g[i] & take }
        let words = [h[0] | h[1] << 26, h[1] >> 6 | h[2] << 20, h[2] >> 12 | h[3] << 14, h[3] >> 18 | h[4] << 8].map { $0 & 0xffffffff }
        var sum: UInt64 = 0, out: [UInt8] = []
        for i in 0..<4 { sum = words[i] + UInt64(word(key, 16 + i * 4)) + (sum >> 32); out += bytes(UInt32(truncatingIfNeeded: sum)) }
        return out
    }

    // MARK: BLAKE2b, without a key

    static func blake2b(_ message: [UInt8], length: Int) -> [UInt8] {
        let iv: [UInt64] = [0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179]
        let order: [[Int]] = [[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
                              [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4], [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
                              [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13], [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
                              [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11], [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
                              [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5], [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0]]
        func turn(_ v: UInt64, _ n: UInt64) -> UInt64 { v >> n | v << (64 - n) }
        var h = iv
        h[0] ^= 0x01010000 ^ UInt64(length)
        let blocks = max(1, (message.count + 127) / 128)
        for index in 0..<blocks {
            let end = min((index + 1) * 128, message.count), chunk = Array(message[index * 128..<end]) + [UInt8](repeating: 0, count: (index + 1) * 128 - end)
            let m = (0..<16).map { UInt64(word(chunk, $0 * 8)) | UInt64(word(chunk, $0 * 8 + 4)) << 32 }
            var v = h + iv
            v[12] ^= UInt64(end)
            if index == blocks - 1 { v[14] = ~v[14] }
            func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
                v[a] = v[a] &+ v[b] &+ x; v[d] = turn(v[d] ^ v[a], 32); v[c] = v[c] &+ v[d]; v[b] = turn(v[b] ^ v[c], 24)
                v[a] = v[a] &+ v[b] &+ y; v[d] = turn(v[d] ^ v[a], 16); v[c] = v[c] &+ v[d]; v[b] = turn(v[b] ^ v[c], 63)
            }
            for round in 0..<12 {
                let s = order[round % 10]
                mix(0, 4, 8, 12, m[s[0]], m[s[1]]); mix(1, 5, 9, 13, m[s[2]], m[s[3]]); mix(2, 6, 10, 14, m[s[4]], m[s[5]]); mix(3, 7, 11, 15, m[s[6]], m[s[7]])
                mix(0, 5, 10, 15, m[s[8]], m[s[9]]); mix(1, 6, 11, 12, m[s[10]], m[s[11]]); mix(2, 7, 8, 13, m[s[12]], m[s[13]]); mix(3, 4, 9, 14, m[s[14]], m[s[15]])
            }
            for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
        }
        return Array(h.flatMap { bytes($0) }.prefix(length))
    }
}

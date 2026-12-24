package com.thexssrat.passrat.core

/** The key made on the owner's Mac that lets one device join. See SHARED-FORMAT-REPLY.md. */
class Serial private constructor(random: ByteArray, val host: String) {
    val access = Crypto.hkdf(random, "passrat-serial-access-v1")
    val pair = Crypto.hkdf(random, "passrat-serial-pair-v1")
    val id = Crypto.sha256(access).joinToString("") { "%02x".format(it) }

    companion object {
        private const val ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
        private val HOST = Regex("([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}")

        /** Reads what someone typed, pasted or scanned. Null when it isn't a serial key. */
        fun read(text: String): Serial? {
            val halves = text.trim().split("@")
            if (halves.size != 2) return null
            val host = halves[1].trim().lowercase().removePrefix("https://").trimEnd('/')
            if (host.length > 200 || !HOST.matches(host)) return null
            val typed = halves[0].uppercase().filter { !it.isWhitespace() && it != '-' }.map { if (it == 'O') '0' else if (it == 'I' || it == 'L') '1' else it }
            if (typed.size != 33 || typed.take(3).joinToString("") != "PR1") return null
            val digits = typed.drop(3).map { ALPHABET.indexOf(it) }
            if (digits.any { it < 0 }) return null
            val bits = digits.take(26).flatMap { digit -> (4 downTo 0).map { digit shr it and 1 } }
            if (bits.takeLast(2).any { it != 0 }) return null
            val random = ByteArray(16) { at -> bits.subList(at * 8, at * 8 + 8).fold(0) { sum, bit -> sum * 2 + bit }.toByte() }
            val check = Crypto.sha256("passrat-serial-check-v1".toByteArray(), random)
            val expected = ((check[0].toInt() and 255) shl 12) or ((check[1].toInt() and 255) shl 4) or ((check[2].toInt() and 255) shr 4)
            if (digits.drop(26).fold(0) { sum, digit -> sum * 32 + digit } != expected) return null
            return Serial(random, host)
        }

        /** Shows that whoever has these keys also has the serial key. */
        fun proof(pair: ByteArray, id: String, publicKey: ByteArray, syncKey: ByteArray) =
            Crypto.hmac(pair, Crypto.parts("passrat-card-v1".toByteArray(), id.toByteArray(), publicKey, syncKey))
    }
}

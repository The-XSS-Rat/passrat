package com.thexssrat.passrat.core

import org.junit.Assert.*
import org.junit.Test

private const val ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

/** Makes a serial key the way the Mac does: 16 random bytes in 26 digits, then 4 check digits. */
fun serialTextFor(random: ByteArray, host: String = "vault.example.com"): String {
    val bits = random.flatMap { byte -> (7 downTo 0).map { (byte.toInt() shr it) and 1 } } + listOf(0, 0)
    val digits = bits.chunked(5).map { group -> group.fold(0) { sum, bit -> sum * 2 + bit } }
    val check = Crypto.sha256("passrat-serial-check-v1".toByteArray(), random)
    val expected = ((check[0].toInt() and 255) shl 12) or ((check[1].toInt() and 255) shl 4) or ((check[2].toInt() and 255) shr 4)
    val all = digits + (3 downTo 0).map { (expected shr (5 * it)) and 31 }
    return ("PR1" + all.map { ALPHABET[it] }.joinToString("")).chunked(4).joinToString("-") + "@" + host
}

class SerialTests {
    private val random = ByteArray(16) { (it * 17 + 3).toByte() }

    @Test fun readsTheKeyTheMacMade() {
        val serial = Serial.read(serialTextFor(random))!!
        assertArrayEquals(Crypto.hkdf(random, "passrat-serial-access-v1"), serial.access)
        assertArrayEquals(Crypto.hkdf(random, "passrat-serial-pair-v1"), serial.pair)
        assertEquals(Crypto.sha256(serial.access).joinToString("") { "%02x".format(it) }, serial.id)
        assertEquals(64, serial.id.length)
        assertEquals("vault.example.com", serial.host)
    }

    @Test fun acceptsTypingPastingAndLookalikeLetters() {
        val text = serialTextFor(ByteArray(16) { 8 })
        val reference = Serial.read(text)!!
        val body = text.substringBefore("@")
        val variants = listOf(
            "  ${body.lowercase()}@VAULT.example.com\n",
            body.replace("-", " ") + "@https://vault.example.com/",
            body.replace('1', 'I') + "@ vault.example.com ",
            body.replace('1', 'L') + "@vault.example.com",
            body.replace('0', 'O') + "@vault.example.com",
        )
        for (typed in variants) {
            val serial = Serial.read(typed) ?: error(typed)
            assertArrayEquals(reference.access, serial.access)
            assertArrayEquals(reference.pair, serial.pair)
            assertEquals(reference.id, serial.id)
            assertEquals("vault.example.com", serial.host)
        }
    }

    @Test fun refusesWhatIsNotAKey() {
        val text = serialTextFor(random)
        val body = text.substringBefore("@")
        val digits = body.replace("-", "")
        assertEquals(33, digits.length)
        // Moves the last digit, so the check digits no longer match.
        val wrongCheck = digits.dropLast(1) + ALPHABET[(ALPHABET.indexOf(digits.last()) + 1) % 32]
        // Sets the low bit of the 26th digit, which is where the two spare bits are.
        val spareBits = digits.substring(0, 28) + ALPHABET[ALPHABET.indexOf(digits[28]) or 1] + digits.substring(29)
        val bad = listOf(
            "",
            "PR1",
            body,                                              // no address
            "$body@x@vault.example.com",                       // two addresses
            "$body@localhost",                                 // no dot in the host
            "$body@${"a".repeat(197)}.com",                    // host longer than 200
            "$body@vault.example.com:8443",                    // port is not in the host rule
            "$body@vault_example.com",
            "$body@vault.example.com/path",
            "${digits.dropLast(1)}@vault.example.com",         // too short
            "${digits}X@vault.example.com",                    // too long
            "PR2" + digits.drop(3) + "@vault.example.com",     // wrong prefix
            digits.substring(0, 10) + "U" + digits.substring(11) + "@vault.example.com", // U is not in the alphabet
            spareBits + "@vault.example.com",
            wrongCheck + "@vault.example.com",
        )
        for (typed in bad) assertNull(typed, Serial.read(typed))
        assertNotNull(Serial.read(text))
    }

    @Test fun proofTiesTheKeysToTheSerialAndTheDevice() {
        val pair = ByteArray(32) { 1 }; val publicKey = ByteArray(65) { 2 }; val sync = ByteArray(65) { 3 }
        val proof = Serial.proof(pair, "id", publicKey, sync)
        assertArrayEquals(Crypto.hmac(pair, Crypto.parts("passrat-card-v1".toByteArray(), "id".toByteArray(), publicKey, sync)), proof)
        assertFalse(proof.contentEquals(Serial.proof(ByteArray(32) { 9 }, "id", publicKey, sync)))
        assertFalse(proof.contentEquals(Serial.proof(pair, "other", publicKey, sync)))
        assertFalse(proof.contentEquals(Serial.proof(pair, "id", ByteArray(65) { 4 }, sync)))
        assertFalse(proof.contentEquals(Serial.proof(pair, "id", publicKey, ByteArray(65) { 4 })))
    }
}

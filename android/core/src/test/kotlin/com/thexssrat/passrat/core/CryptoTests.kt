package com.thexssrat.passrat.core

import java.io.File
import java.security.KeyPairGenerator
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CryptoTests {
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }

    private fun rawKey() = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair().public as ECPublicKey

    @Test fun sha256IsSha256AndTakesParts() {
        assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hex(Crypto.sha256("abc".toByteArray())))
        assertArrayEquals(Crypto.sha256("abc".toByteArray()), Crypto.sha256("a".toByteArray(), "bc".toByteArray()))
    }

    @Test fun hmacMatchesRfc4231AndTreatsAnEmptyKeyAsZeros() {
        assertEquals("b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7", hex(Crypto.hmac(ByteArray(20) { 0x0b }, "Hi There".toByteArray())))
        assertArrayEquals(Crypto.hmac(ByteArray(32), "message".toByteArray()), Crypto.hmac(ByteArray(0), "message".toByteArray()))
        assertFalse(Crypto.hmac(ByteArray(0), "message".toByteArray()).contentEquals(Crypto.hmac(ByteArray(0), "other".toByteArray())))
    }

    @Test fun hkdfMatchesRfc5869AndExpandsInBlocks() {
        // RFC 5869 test case 3: no salt and no info.
        assertEquals("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8", hex(Crypto.hkdf(ByteArray(22) { 0x0b }, "", 42)))
        // Longer than one HMAC block: the first part must not change with the size.
        val long = Crypto.hkdf(ByteArray(22) { 0x0b }, "info", 80)
        assertArrayEquals(Crypto.hkdf(ByteArray(22) { 0x0b }, "info", 32), long.copyOf(32))
        assertArrayEquals(long.copyOf(42), Crypto.hkdf(ByteArray(22) { 0x0b }, "info", 42))
        assertFalse(Crypto.hkdf(ByteArray(22) { 0x0b }, "other", 32).contentEquals(long.copyOf(32)))
    }

    @Test fun gcmOpensOnlyWhatWasSealed() {
        val key = ByteArray(32) { 7 }; val nonce = ByteArray(12) { 1 }; val bound = "a>b".toByteArray()
        val sealed = Cipher.getInstance("AES/GCM/NoPadding").run { init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce)); updateAAD(bound); doFinal("hello".toByteArray()) }
        assertEquals("hello", String(Crypto.openGcm(key, nonce, sealed, bound)))
        assertThrows(AEADBadTagException::class.java) { Crypto.openGcm(key, nonce, sealed.copyOf().also { it[0] = (it[0] + 1).toByte() }, bound) }
        assertThrows(AEADBadTagException::class.java) { Crypto.openGcm(key, nonce, sealed, "a>c".toByteArray()) }
        assertThrows(AEADBadTagException::class.java) { Crypto.openGcm(ByteArray(32) { 8 }, nonce, sealed, bound) }
        assertThrows(AEADBadTagException::class.java) { Crypto.openGcm(key, nonce, sealed.copyOf(sealed.size - 1), bound) }
    }

    @Test fun partsHaveLengthsSoTheyCannotRunTogether() {
        assertArrayEquals(byteArrayOf(0, 0, 0, 2, 1, 2, 0, 0, 0, 0), Crypto.parts(byteArrayOf(1, 2), byteArrayOf()))
        assertFalse(Crypto.parts("ab".toByteArray(), "c".toByteArray()).contentEquals(Crypto.parts("a".toByteArray(), "bc".toByteArray())))
        assertTrue(Crypto.same(byteArrayOf(1, 2), byteArrayOf(1, 2)))
        assertFalse(Crypto.same(byteArrayOf(1, 2), byteArrayOf(1, 3)))
    }

    @Test fun base64RoundTrips() {
        val bytes = byteArrayOf(0, 127, -1, 42)
        assertArrayEquals(bytes, bytes.base64().fromBase64())
        assertEquals("AH//Kg==", bytes.base64())
    }

    @Test fun p256ReadsOnlyPointsOnTheCurve() {
        val bytes = P256.write(rawKey())
        assertEquals(65, bytes.size)
        assertEquals(4, bytes[0].toInt())
        assertArrayEquals(bytes, P256.write(P256.read(bytes)!!))
        assertNull(P256.read(bytes.copyOf(64)))
        assertNull(P256.read(bytes.copyOf().also { it[0] = 2 }))
        // Changing y by one takes the point off the curve.
        assertNull(P256.read(bytes.copyOf().also { it[64] = (it[64] + 1).toByte() }))
        // x and y at or above the field prime are refused before the curve check.
        assertNull(P256.read(ByteArray(65).also { it[0] = 4; for (at in 1..32) it[at] = 0xff.toByte() }))
        assertNull(P256.read(bytes.copyOf().also { for (at in 33..64) it[at] = 0xff.toByte() }))
    }

    @Test fun p256WritesEveryCoordinateInFullWidth() {
        // A key whose x has a leading zero byte, so the padding runs.
        val short = generateSequence { rawKey() }.first { it.w.affineX.bitLength() <= 247 }
        val shortBytes = P256.write(short)
        assertEquals(65, shortBytes.size)
        assertEquals("00", hex(shortBytes.copyOfRange(1, 2)))
        assertEquals(short.w.affineX.toString(16).padStart(64, '0'), hex(shortBytes.copyOfRange(1, 33)))
        assertEquals(short.w.affineY.toString(16).padStart(64, '0'), hex(shortBytes.copyOfRange(33, 65)))
        // A key whose x has its top bit set, so BigInteger adds a sign byte that must be dropped.
        val high = generateSequence { rawKey() }.first { it.w.affineX.bitLength() == 256 }
        assertEquals(high.w.affineX.toString(16), hex(P256.write(high).copyOfRange(1, 33)))
    }

    @Test fun hpkeOpensOnlyWithTheRightKeyAndBinding() {
        val all = JSONObject(File(System.getProperty("examples"), "examples.json").readText())
        val reader = SoftKey.read(all.getString("readerPrivate"), all.getString("readerPublic").fromBase64())
        val seal = all.getJSONArray("seals").map { it as JSONObject }.first { it.getJSONArray("parts").length() == 3 }
        val parts = seal.getJSONArray("parts").map { it as String }
        val sealed = Seal(seal.getString("encapsulatedKey").fromBase64(), seal.getString("ciphertext").fromBase64())
        val binding = Login(parts[0], parts[1], parts[2], "", 0.0, sealed).binding
        assertArrayEquals(seal.getString("binding").fromBase64(), binding)
        assertEquals(seal.getString("value"), String(Hpke.open(reader, sealed.encapsulatedKey, sealed.ciphertext, binding)))

        assertThrows(AEADBadTagException::class.java) { Hpke.open(reader, sealed.encapsulatedKey, sealed.ciphertext, binding + 0) }
        assertThrows(AEADBadTagException::class.java) { Hpke.open(reader, sealed.encapsulatedKey, sealed.ciphertext.copyOf().also { it[0] = (it[0] + 1).toByte() }, binding) }
        assertThrows(AEADBadTagException::class.java) { Hpke.open(SoftKey.make(), sealed.encapsulatedKey, sealed.ciphertext, binding) }
        assertThrows(IllegalArgumentException::class.java) { Hpke.open(reader, ByteArray(65), sealed.ciphertext, binding) }
    }
}

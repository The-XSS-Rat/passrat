package com.thexssrat.passrat.core

import java.io.File
import java.math.BigInteger
import java.security.SecureRandom
import java.security.spec.ECFieldFp
import java.security.spec.ECPoint
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** What is in a box. */
internal fun mailText(at: Double, subject: String) = JSONObject().put("at", at).put("from", "noreply@lab.example").put("to", "registers@hackxpert.com")
    .put("subject", subject).put("text", "Your code is 424242.").put("links", JSONArray()).put("attachments", JSONArray()).toString()

/** A box as the Worker makes it, for the device with `publicKey`. */
internal fun sealMail(publicKey: ByteArray, id: String, plain: String): ByteArray {
    val once = SoftKey.make(); val nonce = ByteArray(12).also { SecureRandom().nextBytes(it) }
    val secret = Crypto.hkdf(once.agree(P256.read(publicKey)!!), "passrat-mail-v1".toByteArray() + once.publicKey + publicKey)
    return once.publicKey + nonce + Cipher.getInstance("AES/GCM/NoPadding").run {
        init(Cipher.ENCRYPT_MODE, SecretKeySpec(secret, "AES"), GCMParameterSpec(128, nonce))
        updateAAD("passrat-mail-v1 $id".toByteArray())
        doFinal(plain.toByteArray())
    }
}

/** The example has only the private key, and Java can't work out the public one from it. So this does: scalar times the curve's generator. */
private fun publicKeyOf(scalar: BigInteger): ByteArray {
    val p = (P256.spec.curve.field as ECFieldFp).p
    fun add(a: ECPoint?, b: ECPoint): ECPoint {
        if (a == null) return b
        val slope = if (a == b) (a.affineX.pow(2) * 3.toBigInteger() + P256.spec.curve.a) * (a.affineY * 2.toBigInteger()).mod(p).modInverse(p)
        else (b.affineY - a.affineY) * (b.affineX - a.affineX).mod(p).modInverse(p)
        val x = (slope * slope - a.affineX - b.affineX).mod(p)
        return ECPoint(x, (slope * (a.affineX - x) - a.affineY).mod(p))
    }
    var sum: ECPoint? = null
    for (bit in scalar.bitLength() - 1 downTo 0) {
        sum = sum?.let { add(it, it) }
        if (scalar.testBit(bit)) sum = add(sum, P256.spec.generator)
    }
    fun fixed(number: BigInteger) = ByteArray(32).also { out -> number.toByteArray().takeLast(32).toByteArray().let { it.copyInto(out, 32 - it.size) } }
    return byteArrayOf(4) + fixed(sum!!.affineX) + fixed(sum.affineY)
}

class MailTests {
    @Test fun opensTheExample() {
        val all = JSONObject(File(System.getProperty("examples"), "mail-example.json").readText())
        val raw = all.getString("privateKey")
        val key = SoftKey.read(raw, publicKeyOf(BigInteger(1, raw.fromBase64())))
        val box = all.getString("box").fromBase64(); val id = all.getString("id")
        val expected = all.getJSONObject("mail")
        fun texts(name: String) = expected.getJSONArray(name).let { list -> (0 until list.length()).map(list::getString) }
        assertEquals(
            Mail(id, expected.getDouble("at"), expected.getString("from"), expected.getString("to"), expected.getString("subject"), expected.getString("text"), texts("links"), texts("attachments")),
            Mail.open(box, id, key),
        )
        // Another id, another device, a changed or cut off box.
        assertNull(Mail.open(box, "0".repeat(32), key))
        assertNull(Mail.open(box, id, SoftKey.make()))
        assertNull(Mail.open(box.copyOf().also { it[it.size - 1] = (it[it.size - 1] + 1).toByte() }, id, key))
        assertNull(Mail.open(box.copyOf(92), id, key))
        assertNull(Mail.open(ByteArray(93), id, key))
    }

    @Test fun aBoxWithSomethingElseInItIsNoMail() {
        val key = SoftKey.make(); val id = "a".repeat(32)
        assertEquals("hello", Mail.open(sealMail(key.publicKey, id, mailText(1.0, "hello")), id, key)!!.subject)
        for (plain in listOf("not json", "{}")) assertNull(Mail.open(sealMail(key.publicKey, id, plain), id, key))
    }
}

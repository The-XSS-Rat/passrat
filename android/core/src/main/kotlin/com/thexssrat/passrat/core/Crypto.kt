package com.thexssrat.passrat.core

import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.nio.ByteBuffer
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** A private key that stays where it is, normally in the phone's security chip. */
interface DeviceKey {
    /** 65 bytes: 4, x, y. */
    val publicKey: ByteArray
    fun agree(theirs: ECPublicKey): ByteArray
}

object P256 {
    private val p = BigInteger("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff", 16)
    private val b = BigInteger("5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b", 16)
    val spec: ECParameterSpec by lazy {
        AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }.getParameterSpec(ECParameterSpec::class.java)
    }

    /** Null when it isn't a point on the curve. Not every Android checks that itself. */
    fun read(bytes: ByteArray): ECPublicKey? {
        if (bytes.size != 65 || bytes[0] != 4.toByte()) return null
        val x = BigInteger(1, bytes.copyOfRange(1, 33)); val y = BigInteger(1, bytes.copyOfRange(33, 65))
        if (x >= p || y >= p) return null
        val right = x.pow(3).subtract(x.multiply(BigInteger.valueOf(3))).add(b).mod(p)
        if (y.multiply(y).mod(p) != right) return null
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), spec)) as ECPublicKey
    }

    fun write(key: ECPublicKey): ByteArray = byteArrayOf(4) + fixed(key.w.affineX) + fixed(key.w.affineY)

    private fun fixed(number: BigInteger): ByteArray {
        val bytes = number.toByteArray()
        return if (bytes.size >= 32) bytes.copyOfRange(bytes.size - 32, bytes.size) else ByteArray(32 - bytes.size) + bytes
    }
}

object Crypto {
    fun sha256(vararg parts: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run { parts.forEach(::update); digest() }

    fun hmac(key: ByteArray, message: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
        // Java refuses an empty key. HMAC fills a short key up with zeros, so this is the same one.
        init(SecretKeySpec(if (key.isEmpty()) ByteArray(32) else key, "HmacSHA256"))
        doFinal(message)
    }

    fun expand(key: ByteArray, info: ByteArray, size: Int): ByteArray {
        var out = ByteArray(0); var last = ByteArray(0); var count = 1
        while (out.size < size) { last = hmac(key, last + info + byteArrayOf(count++.toByte())); out += last }
        return out.copyOf(size)
    }

    fun hkdf(secret: ByteArray, info: ByteArray, size: Int = 32) = expand(hmac(ByteArray(0), secret), info, size)
    fun hkdf(secret: ByteArray, info: String, size: Int = 32) = hkdf(secret, info.toByteArray(), size)

    /** Throws when anything was changed. */
    fun openGcm(key: ByteArray, nonce: ByteArray, sealed: ByteArray, bound: ByteArray): ByteArray = Cipher.getInstance("AES/GCM/NoPadding").run {
        init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        updateAAD(bound)
        doFinal(sealed)
    }

    /** Each part with its length in front, so parts can't run into each other. */
    fun parts(vararg parts: ByteArray): ByteArray = ByteArrayOutputStream().apply {
        for (part in parts) { write(ByteBuffer.allocate(4).putInt(part.size).array()); write(part) }
    }.toByteArray()

    fun same(a: ByteArray, b: ByteArray) = MessageDigest.isEqual(a, b)
}

/** Opens what the Mac sealed to one device: RFC 9180 with P-256, SHA-256 and AES-256-GCM, one message for each key. */
object Hpke {
    private val version = "HPKE-v1".toByteArray()
    private val kem = "KEM".toByteArray() + byteArrayOf(0, 0x10)
    private val suite = "HPKE".toByteArray() + byteArrayOf(0, 0x10, 0, 1, 0, 2)
    private val info = "passrat-login-v1".toByteArray()
    private val none = ByteArray(0)

    private fun extract(suite: ByteArray, salt: ByteArray, label: String, secret: ByteArray) = Crypto.hmac(salt, version + suite + label.toByteArray() + secret)
    private fun expand(suite: ByteArray, key: ByteArray, label: String, info: ByteArray, size: Int) =
        Crypto.expand(key, byteArrayOf((size shr 8).toByte(), size.toByte()) + version + suite + label.toByteArray() + info, size)

    fun open(key: DeviceKey, encapsulatedKey: ByteArray, ciphertext: ByteArray, binding: ByteArray): ByteArray {
        val theirs = requireNotNull(P256.read(encapsulatedKey)) { "not a key" }
        val shared = expand(kem, extract(kem, none, "eae_prk", key.agree(theirs)), "shared_secret", encapsulatedKey + key.publicKey, 32)
        val context = byteArrayOf(0) + extract(suite, none, "psk_id_hash", none) + extract(suite, none, "info_hash", info)
        val secret = extract(suite, shared, "secret", none)
        return Crypto.openGcm(expand(suite, secret, "key", context, 32), expand(suite, secret, "base_nonce", context, 12), ciphertext, binding)
    }
}

internal fun ByteArray.base64(): String = Base64.getEncoder().encodeToString(this)
internal fun String.fromBase64(): ByteArray = Base64.getDecoder().decode(this)

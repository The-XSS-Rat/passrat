package com.thexssrat.passrat.core

import java.security.SecureRandom
import org.json.JSONObject

/** The public keys and a random value of one side. */
class Values(val publicKey: ByteArray, val syncKey: ByteArray, val random: ByteArray) {
    fun json(): JSONObject = JSONObject().put("publicKey", publicKey.base64()).put("syncKey", syncKey.base64()).put("random", random.base64())
    fun isSame(other: Values) = publicKey.contentEquals(other.publicKey) && syncKey.contentEquals(other.syncKey) && random.contentEquals(other.random)

    companion object {
        fun read(json: JSONObject) = Values(json.getString("publicKey").fromBase64(), json.getString("syncKey").fromBase64(), json.getString("random").fromBase64())
    }
}

/** What the Mac has put in the bucket for one device. */
class Card(val id: String, val name: String, val fingerprint: ByteArray?, val answerTo: ByteArray?, val answer: Values?, val reveal: Values?) {
    companion object {
        fun read(data: ByteArray, me: String): Card {
            val json = JSONObject(String(data))
            val answer = json.getJSONObject("answers").optJSONObject(me)
            return Card(
                json.getString("id"), json.getString("name"),
                json.getJSONObject("fingerprints").let { if (it.has(me)) it.getString(me).fromBase64() else null },
                answer?.getString("fingerprint")?.fromBase64(), answer?.getJSONObject("values")?.let(Values::read),
                json.getJSONObject("reveals").optJSONObject(me)?.let(Values::read),
            )
        }
    }
}

/**
 * This device's side of `Pairing.swift`: both sides show the same six digits only if nobody swapped a key on the way.
 * The lower id first shows only a fingerprint of its values. There is one other side here, the Mac that made the serial key.
 */
class Pairing(private val me: String, private val name: String, private val publicKey: ByteArray, private val syncKey: ByteArray, private val other: String) {
    class Match(val values: Values, val number: String)

    private var mine = fresh()
    private var theirs: Values? = null
    private var theirFingerprint: ByteArray? = null
    private var reveal = false
    private val leads = me < other
    private var otherName = ""

    private fun fresh() = Values(publicKey, syncKey, ByteArray(32).also { SecureRandom().nextBytes(it) })

    fun step(card: Card): Match? {
        require(card.id == other)
        otherName = card.name
        return if (leads) lead(card) else follow(card)
    }

    private fun lead(card: Card): Match? {
        val answer = card.answer
        if (answer != null && card.answerTo.contentEquals(fingerprint(me, name, mine, other))) {
            // Only the first answer counts. A second one means someone may be trying their luck.
            if (theirs?.isSame(answer) == false) { mine = fresh(); theirs = null; reveal = false } else theirs = answer
        }
        begun = true
        val theirs = theirs ?: return null
        reveal = true
        return match(theirs, number(me, name, mine, other, otherName, theirs))
    }

    private fun follow(card: Card): Match? {
        val fingerprint = card.fingerprint ?: return null
        if (!fingerprint.contentEquals(theirFingerprint)) { mine = fresh(); theirFingerprint = fingerprint }
        val theirs = card.reveal ?: return null
        if (!fingerprint(other, otherName, theirs, me).contentEquals(fingerprint)) return null
        return match(theirs, number(other, otherName, theirs, me, name, mine))
    }

    private var begun = false

    private fun match(theirs: Values, number: String) = if (P256.read(theirs.publicKey) == null || P256.read(theirs.syncKey) == null) null else Match(theirs, number)

    /** This device's own card. */
    fun card(proof: ByteArray): ByteArray {
        val fingerprints = JSONObject(); val answers = JSONObject(); val reveals = JSONObject()
        if (begun) fingerprints.put(other, fingerprint(me, name, mine, other).base64())
        if (reveal) reveals.put(other, mine.json())
        theirFingerprint?.let { answers.put(other, JSONObject().put("fingerprint", it.base64()).put("values", mine.json())) }
        return JSONObject().put("id", me).put("name", name).put("fingerprints", fingerprints).put("answers", answers).put("reveals", reveals)
            .put("proof", proof.base64()).toString().toByteArray()
    }

    companion object {
        fun fingerprint(id: String, name: String, values: Values, other: String) = Crypto.sha256(Crypto.parts(
            "passrat-pairing-v1".toByteArray(), id.toByteArray(), name.toByteArray(), values.publicKey, values.syncKey, values.random, other.toByteArray()))

        fun number(lead: String, leadName: String, a: Values, follow: String, followName: String, b: Values): String {
            val digest = Crypto.sha256(Crypto.parts("passrat-number-v1".toByteArray(), lead.toByteArray(), leadName.toByteArray(), a.publicKey, a.syncKey, a.random,
                follow.toByteArray(), followName.toByteArray(), b.publicKey, b.syncKey, b.random))
            val digits = "%06d".format(java.util.Locale.ROOT, digest.take(6).fold(0L) { sum, byte -> (sum shl 8) or (byte.toLong() and 255) } % 1_000_000)
            return digits.take(3) + " " + digits.drop(3)
        }
    }
}

package com.thexssrat.passrat.core

import java.security.SecureRandom
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val LEAD = "00000000-0000-4000-8000-000000000000"
private const val FOLLOW = "ffffffff-0000-4000-8000-000000000000"

/** The card a device would write for someone else, read the way that someone reads it. */
private fun Pairing.seenBy(reader: String) = Card.read(card(ByteArray(32)), reader)

/** A card from `from` that answers `to`, or shows a value, with the fields the test picks. */
private fun card(id: String, name: String = "Mac", fingerprints: JSONObject = JSONObject(), answers: JSONObject = JSONObject(), reveals: JSONObject = JSONObject()) =
    JSONObject().put("id", id).put("name", name).put("fingerprints", fingerprints).put("answers", answers).put("reveals", reveals).put("proof", ByteArray(32).base64()).toString().toByteArray()

private fun answer(fingerprint: ByteArray, values: Values) = JSONObject().put("fingerprint", fingerprint.base64()).put("values", values.json())

private fun randomValues(publicKey: ByteArray = SoftKey.make().publicKey, syncKey: ByteArray = SoftKey.make().publicKey) =
    Values(publicKey, syncKey, ByteArray(32).also { SecureRandom().nextBytes(it) })

/** Reads one of the Pairing's own published fingerprints, by the id it is for. */
private fun Pairing.fingerprintFor(id: String) = JSONObject(String(card(ByteArray(32)))).getJSONObject("fingerprints").getString(id).fromBase64()

class PairingTests {
    private val leadKey = SoftKey.make(); private val followKey = SoftKey.make()
    private fun lead() = Pairing(LEAD, "Device", leadKey.publicKey, leadKey.publicKey, FOLLOW)
    private fun follow() = Pairing(FOLLOW, "Mac", followKey.publicKey, followKey.publicKey, LEAD)

    /** Four steps, the same as the Mac and the phone trading cards. Both sides end with a match. */
    private fun exchange(lead: Pairing, follow: Pairing): Pair<Pairing.Match, Pairing.Match> {
        assertNull(lead.step(follow.seenBy(LEAD)))
        assertNull(follow.step(lead.seenBy(FOLLOW)))
        return lead.step(follow.seenBy(LEAD))!! to follow.step(lead.seenBy(FOLLOW))!!
    }

    @Test fun bothSidesShowTheSameSixDigits() {
        val lead = lead(); val follow = follow()
        val (one, two) = exchange(lead, follow)
        assertEquals(one.number, two.number)
        assertTrue(Regex("\\d{3} \\d{3}").matches(one.number))
        assertEquals(followKey.publicKey.base64(), one.values.publicKey.base64())
        assertEquals(leadKey.publicKey.base64(), two.values.publicKey.base64())
    }

    @Test fun stepRefusesACardFromSomeoneElse() {
        val stranger = Pairing("55555555-0000-4000-8000-000000000000", "Other", followKey.publicKey, followKey.publicKey, LEAD)
        assertThrows(IllegalArgumentException::class.java) { lead().step(stranger.seenBy(LEAD)) }
        assertThrows(IllegalArgumentException::class.java) { follow().step(stranger.seenBy(FOLLOW)) }
    }

    @Test fun theCardOnlyShowsWhatIsSoFar() {
        val proof = ByteArray(32) { 7 }
        val lead = lead()
        val first = JSONObject(String(lead.card(proof)))
        assertEquals(LEAD, first.getString("id")); assertEquals("Device", first.getString("name"))
        assertEquals(0, first.getJSONObject("fingerprints").length()); assertEquals(0, first.getJSONObject("answers").length()); assertEquals(0, first.getJSONObject("reveals").length())
        assertArrayEquals(proof, first.getString("proof").fromBase64())
        assertNull(lead.step(follow().seenBy(LEAD)))
        assertTrue(JSONObject(String(lead.card(proof))).getJSONObject("fingerprints").has(FOLLOW))
    }

    @Test fun leaderIgnoresAnAnswerToAnotherFingerprint() {
        val lead = lead(); val follow = follow()
        assertNull(lead.step(follow.seenBy(LEAD)))
        val wrong = Card.read(card(FOLLOW, fingerprints = JSONObject(), answers = JSONObject().put(LEAD, answer(ByteArray(32) { 1 }, randomValues()))), LEAD)
        assertNull(lead.step(wrong))
        assertFalse(JSONObject(String(lead.card(ByteArray(32)))).getJSONObject("reveals").has(FOLLOW))
        // The real answer still works afterwards.
        assertNull(follow.step(lead.seenBy(FOLLOW)))
        assertNotNull(lead.step(follow.seenBy(LEAD)))
    }

    @Test fun leaderStartsOverWhenASecondDifferentAnswerComes() {
        val lead = lead(); val follow = follow()
        val (first, _) = exchange(lead, follow)
        val before = JSONObject(String(lead.card(ByteArray(32)))).getJSONObject("fingerprints").getString(FOLLOW)
        val second = card(FOLLOW, answers = JSONObject().put(LEAD, answer(lead.fingerprintFor(FOLLOW), randomValues())))
        assertNull(lead.step(Card.read(second, LEAD)))
        val after = JSONObject(String(lead.card(ByteArray(32))))
        assertFalse(after.getJSONObject("reveals").has(FOLLOW))
        assertNotEquals(before, after.getJSONObject("fingerprints").getString(FOLLOW))
        assertNotNull(first)
    }

    @Test fun leaderAcceptsTheSameAnswerAgain() {
        val lead = lead(); val follow = follow()
        val (first, _) = exchange(lead, follow)
        assertEquals(first.number, lead.step(follow.seenBy(LEAD))!!.number)
    }

    @Test fun leaderNeedsAnAnswerWithValidKeys() {
        // A second different answer would start the pairing over, so each bad answer gets its own pairing.
        for (values in listOf(randomValues(ByteArray(65)), randomValues(syncKey = ByteArray(65)))) {
            val lead = lead(); val follow = follow()
            assertNull(lead.step(follow.seenBy(LEAD)))
            assertNull(lead.step(Card.read(card(FOLLOW, answers = JSONObject().put(LEAD, answer(lead.fingerprintFor(FOLLOW), values))), LEAD)))
        }
    }

    @Test fun followerStartsOverWhenTheLeadersFingerprintChanges() {
        val follow = follow()
        val firstFingerprint = ByteArray(32) { 1 }; val secondFingerprint = ByteArray(32) { 2 }
        assertNull(follow.step(Card.read(card(LEAD, name = "Device", fingerprints = JSONObject().put(FOLLOW, firstFingerprint.base64())), FOLLOW)))
        val before = JSONObject(String(follow.card(ByteArray(32)))).getJSONObject("answers").getJSONObject(LEAD).getJSONObject("values").getString("random")
        assertNull(follow.step(Card.read(card(LEAD, name = "Device", fingerprints = JSONObject().put(FOLLOW, secondFingerprint.base64())), FOLLOW)))
        val after = JSONObject(String(follow.card(ByteArray(32)))).getJSONObject("answers").getJSONObject(LEAD)
        assertEquals(secondFingerprint.base64(), after.getString("fingerprint"))
        assertNotEquals(before, after.getJSONObject("values").getString("random"))
    }

    @Test fun followerWaitsForAFingerprintAndRejectsAMismatchedReveal() {
        val follow = follow()
        assertNull(follow.step(Card.read(card(LEAD, name = "Device"), FOLLOW)))
        val values = randomValues(SoftKey.make().publicKey, SoftKey.make().publicKey)
        // The reveal does not match the fingerprint the lead published.
        assertNull(follow.step(Card.read(card(LEAD, name = "Device", fingerprints = JSONObject().put(FOLLOW, ByteArray(32) { 3 }.base64()), reveals = JSONObject().put(FOLLOW, values.json())), FOLLOW)))
        // The reveal matches, but its keys are not points on the curve.
        val bad = randomValues(ByteArray(65), values.syncKey)
        val fingerprint = Pairing.fingerprint(LEAD, "Device", bad, FOLLOW)
        assertNull(follow.step(Card.read(card(LEAD, name = "Device", fingerprints = JSONObject().put(FOLLOW, fingerprint.base64()), reveals = JSONObject().put(FOLLOW, bad.json())), FOLLOW)))
    }

    @Test fun numbersFollowEveryInputAndKeepTheirZeros() {
        val a = randomValues(); val b = randomValues()
        val number = Pairing.number(LEAD, "Device", a, FOLLOW, "Mac", b)
        assertTrue(Regex("\\d{3} \\d{3}").matches(number))
        assertNotEquals(number, Pairing.number(LEAD, "Device", a, FOLLOW, "Mac2", b))
        assertNotEquals(number, Pairing.number(FOLLOW, "Mac", b, LEAD, "Device", a))
        assertNotEquals(number, Pairing.number(LEAD, "Device", Values(a.publicKey, a.syncKey, ByteArray(32) { 9 }), FOLLOW, "Mac", b))
        // Some inputs start with zero, and the number keeps the zero.
        val zero = generateSequence { Pairing.number(LEAD, "Device", randomValues(), FOLLOW, "Mac", randomValues()) }.first { it.startsWith("0") }
        assertTrue(Regex("0\\d{2} \\d{3}").matches(zero))
    }

    @Test fun fingerprintChangesWithEveryField() {
        val values = randomValues()
        val base = Pairing.fingerprint(LEAD, "Device", values, FOLLOW)
        assertFalse(base.contentEquals(Pairing.fingerprint(FOLLOW, "Device", values, FOLLOW)))
        assertFalse(base.contentEquals(Pairing.fingerprint(LEAD, "Phone", values, FOLLOW)))
        assertFalse(base.contentEquals(Pairing.fingerprint(LEAD, "Device", values, LEAD)))
        assertFalse(base.contentEquals(Pairing.fingerprint(LEAD, "Device", Values(ByteArray(65), values.syncKey, values.random), FOLLOW)))
        assertFalse(base.contentEquals(Pairing.fingerprint(LEAD, "Device", Values(values.publicKey, ByteArray(65), values.random), FOLLOW)))
        assertFalse(base.contentEquals(Pairing.fingerprint(LEAD, "Device", Values(values.publicKey, values.syncKey, ByteArray(32)), FOLLOW)))
    }

    @Test fun valuesRoundTripAndSayWhenTheyAreTheSame() {
        val values = randomValues()
        assertTrue(Values.read(values.json()).isSame(values))
        assertFalse(values.isSame(Values(ByteArray(65), values.syncKey, values.random)))
        assertFalse(values.isSame(Values(values.publicKey, ByteArray(65), values.random)))
        assertFalse(values.isSame(Values(values.publicKey, values.syncKey, ByteArray(32))))
    }

    @Test fun cardReadFindsWhatIsAddressedToTheReader() {
        val values = randomValues(); val reveal = randomValues()
        val full = Card.read(card(LEAD, name = "Device",
            fingerprints = JSONObject().put(FOLLOW, ByteArray(32) { 1 }.base64()),
            answers = JSONObject().put(FOLLOW, answer(ByteArray(32) { 2 }, values)),
            reveals = JSONObject().put(FOLLOW, reveal.json())), FOLLOW)
        assertEquals(LEAD, full.id); assertEquals("Device", full.name)
        assertArrayEquals(ByteArray(32) { 1 }, full.fingerprint); assertArrayEquals(ByteArray(32) { 2 }, full.answerTo)
        assertTrue(full.answer!!.isSame(values)); assertTrue(full.reveal!!.isSame(reveal))
        val none = Card.read(card(LEAD, name = "Device", fingerprints = JSONObject().put(LEAD, ByteArray(32).base64())), FOLLOW)
        assertNull(none.fingerprint); assertNull(none.answerTo); assertNull(none.answer); assertNull(none.reveal)
    }
}

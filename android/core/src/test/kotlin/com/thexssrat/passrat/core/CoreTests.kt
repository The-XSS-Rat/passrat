package com.thexssrat.passrat.core

import java.io.File
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.SecureRandom
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPrivateKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** A key without a chip, for tests. */
class SoftKey(private val key: ECPrivateKey, override val publicKey: ByteArray) : DeviceKey {
    override fun agree(theirs: ECPublicKey): ByteArray = KeyAgreement.getInstance("ECDH").run { init(key); doPhase(theirs, true); generateSecret() }

    companion object {
        fun make(): SoftKey = KeyPairGenerator.getInstance("EC").run { initialize(ECGenParameterSpec("secp256r1")); generateKeyPair() }.let { SoftKey(it.private as ECPrivateKey, P256.write(it.public as ECPublicKey)) }
        fun read(raw: String, publicKey: ByteArray = ByteArray(0)) = SoftKey(KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, raw.fromBase64()), P256.spec)) as ECPrivateKey, publicKey)
    }
}

class CoreTests {
    private fun example(name: String, folder: String = "examples") = JSONObject(File(System.getProperty(folder), "$name.json").readText())

    /** The public half of a private key: x and y come from agreeing with the curve's own point, tried with both halves of the curve. */
    private fun publicOf(raw: String): ByteArray {
        val key = SoftKey.read(raw)
        val x = BigInteger(1, key.agree(KeyFactory.getInstance("EC").generatePublic(java.security.spec.ECPublicKeySpec(P256.spec.generator, P256.spec)) as ECPublicKey))
        val p = (P256.spec.curve.field as java.security.spec.ECFieldFp).p
        val y = x.pow(3).add(P256.spec.curve.a.multiply(x)).add(P256.spec.curve.b).mod(p).modPow(p.add(BigInteger.ONE).shiftRight(2), p)
        // Agreeing with a point and with its mirror gives the same result, so check with a signature.
        for (one in listOf(y, p - y)) {
            val public = KeyFactory.getInstance("EC").generatePublic(java.security.spec.ECPublicKeySpec(java.security.spec.ECPoint(x, one), P256.spec)) as ECPublicKey
            val private = KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, raw.fromBase64()), P256.spec))
            val signature = java.security.Signature.getInstance("SHA256withECDSA").run { initSign(private); update(1); sign() }
            if (java.security.Signature.getInstance("SHA256withECDSA").run { initVerify(public); update(1); verify(signature) }) return P256.write(public)
        }
        error("no key")
    }

    @Test fun serial() {
        val all = example("serial-example")
        val text = all.getString("serial")
        for (typed in listOf(text, "  ${text.lowercase()}\n", text.replace("-", " "), text.replaceFirst("000G4", "OOoG4").replace("R38E1", "R38EI"))) {
            val serial = Serial.read(typed) ?: error(typed)
            assertEquals(all.getString("access"), serial.access.base64())
            assertEquals(all.getString("pair"), serial.pair.base64())
            assertEquals(all.getString("id"), serial.id)
            assertEquals("vault.example.com", serial.host)
        }
        val proof = all.getJSONObject("proof")
        assertEquals(proof.getString("value"), Serial.proof(all.getString("pair").fromBase64(), proof.getString("device"), proof.getString("publicKey").fromBase64(), proof.getString("syncKey").fromBase64()).base64())
        for (bad in listOf("", "PR1", text.replace("WFD4A", "WFD4B"), text.replace("000G4", "000G5"), text.replace("PR1", "PR2"), text.substringBefore("@"), "$text/x", "$text@x.com", text.replace("vault.example.com", "localhost"), "$text:8080", text.replace("vault", "a_b"))) assertNull(bad, Serial.read(bad))
    }

    @Test fun pairKeyAndSeals() {
        val all = example("examples"); val pair = all.getJSONObject("pair")
        val key = Crypto.hkdf(SoftKey.read(pair.getString("pcPrivate")).agree(P256.read(pair.getString("macPublic").fromBase64())!!), "passrat-sharing-v2")
        assertEquals(pair.getString("key"), key.base64())
        val reader = SoftKey.read(all.getString("readerPrivate"), all.getString("readerPublic").fromBase64())
        assertArrayEquals(reader.publicKey, publicOf(all.getString("readerPrivate")))
        val seals = all.getJSONArray("seals")
        for (at in 0 until seals.length()) {
            val seal = seals.getJSONObject(at); val parts = seal.getJSONArray("parts").map { it as String }; val none = Seal(ByteArray(0), ByteArray(0))
            val binding = if (parts.size == 3) Login(parts[0], parts[1], parts[2], "", 0.0, none).binding else Secret(parts[1], parts[2], parts[3], parts[4], "", 0.0, none).binding
            assertEquals(seal.getString("binding"), binding.base64())
            fun open(bound: ByteArray) = String(Hpke.open(reader, seal.getString("encapsulatedKey").fromBase64(), seal.getString("ciphertext").fromBase64(), bound))
            assertEquals(seal.getString("value"), open(binding))
            assertThrows(Exception::class.java) { open(binding + 0) }
        }
    }

    @Test fun badKeys() {
        val good = SoftKey.make().publicKey
        assertNotNull(P256.read(good))
        assertArrayEquals(good, P256.write(P256.read(good)!!))
        assertNull(P256.read(good.copyOf().also { it[64] = (it[64] + 1).toByte() }))
        assertNull(P256.read(ByteArray(65).also { it[0] = 4 }))
        assertNull(P256.read(good.copyOf(64)))
    }

    /** Both cards were made by the Mac's code. */
    @Test fun numberFromTheMac() {
        val all = example("pairing-example", "examples.windows"); val lead = all.getJSONObject("lead"); val follow = all.getJSONObject("follow")
        val a = Values.read(lead.getJSONObject("reveals").getJSONObject(follow.getString("id"))); val b = Values.read(follow.getJSONObject("answers").getJSONObject(lead.getString("id")).getJSONObject("values"))
        assertEquals(all.getString("number"), Pairing.number(lead.getString("id"), lead.getString("name"), a, follow.getString("id"), follow.getString("name"), b))
        assertEquals(lead.getJSONObject("fingerprints").getString(follow.getString("id")), Pairing.fingerprint(lead.getString("id"), lead.getString("name"), a, follow.getString("id")).base64())
    }

    @Test fun pairingBothWays() {
        val a = "00000000-0000-4000-8000-000000000000"; val b = "ffffffff-0000-4000-8000-000000000000"
        val first = Pairing(a, "Device", SoftKey.make().publicKey, SoftKey.make().publicKey, b); val second = Pairing(b, "Mac", SoftKey.make().publicKey, SoftKey.make().publicKey, a)
        fun Pairing.card(to: String) = Card.read(card(ByteArray(32)), to)
        assertNull(first.step(second.card(a)))
        assertNull(second.step(first.card(b)))
        val one = first.step(second.card(a)); val two = second.step(first.card(b))
        assertEquals(one!!.number, two!!.number)
        assertTrue(Regex("\\d{3} \\d{3}").matches(one.number))
        // Someone who swaps the answer afterwards gets nothing.
        val other = Pairing(b, "Mac", SoftKey.make().publicKey, SoftKey.make().publicKey, a).also { it.step(first.card(b)) }
        assertNull(first.step(other.card(a)))
    }

    @Test fun memberFileFromTheMac() {
        val all = example("member-example"); val device = all.getString("device"); val owner = all.getString("owner")
        val key = Crypto.hkdf(SoftKey.read(all.getString("syncPrivate")).agree(P256.read(all.getString("ownerSyncPublic").fromBase64())!!), "passrat-sharing-v2")
        val data = all.getString("file").fromBase64()
        val json = JSONObject(String(Crypto.openGcm(key, data.copyOf(12), data.copyOfRange(12, data.size), "$owner>$device".toByteArray())))
        val shared = Shared.read(json, device)!!
        val reader = SoftKey.read(all.getString("sealingPrivate"), publicOf(all.getString("sealingPrivate")))
        val values = shared.secrets.map { "${it.environment}/${it.name}=${String(Hpke.open(reader, it.seal.encapsulatedKey, it.seal.ciphertext, it.binding))}" }
        assertEquals(all.getString("values").split(", ").sorted(), values.sorted())
        assertTrue(shared.owners.any { it.id == owner })
        assertNull(Shared.read(JSONObject().put("kind", "mac"), device))
        assertThrows(MemberProblem.TooNew::class.java) { Shared.read(JSONObject().put("kind", "member").put("format", 2), device) }
    }

    @Test fun rules() {
        for (good in listOf("https://example.com", "https://a-b.example.com:8443", "http://localhost:3000", "name:Home Wi-Fi", "name:🐀")) assertTrue(good, Rules.isPlace(good))
        for (bad in listOf("http://example.com", "https://example.com/", "https://example.com:443", "https://example.com.", "https://me@example.com", "https://Example.com", "name:", "name:a/b", "name: a", "javascript:x", "https://example.com:99999", "https://e\u0430.com")) assertFalse(bad, Rules.isPlace(bad))
        assertFalse(Rules.isShowable("a\u202Eb")); assertFalse(Rules.isShowable("a\u200Bb")); assertFalse(Rules.isShowable("a\nb")); assertTrue(Rules.isShowable("José 👍")); assertFalse(Rules.isShowable("a".repeat(201)))
    }
}

/** Plays the owner's Mac and the Worker. What the Mac really does is tested with its own code, see README. */
class MemberTests {
    private val text = JSONObject(File(System.getProperty("examples"), "serial-example.json").readText()).getString("serial")
    private val serial = Serial.read(text)!!
    private val macId = "80000000-0000-4000-8000-000000000001"; private val macSeal = SoftKey.make(); private val macSync = SoftKey.make()
    private val keys = object : DeviceKeys { override val sealing = SoftKey.make(); override val sync = SoftKey.make() }
    private var saved: String? = null
    private val place = object : Place { override fun load() = saved; override fun save(text: String) { saved = text }; override fun delete() { saved = null } }

    private inner class Line : MemberLine {
        val bucket = mutableMapOf<String, ByteArray>(); var device = ""; var used = false; var cut = false; var offline = false
        var proof = Serial.proof(serial.pair, macId, macSeal.publicKey, macSync.publicKey)
        private fun check() { if (offline) throw MemberProblem.Unreachable(); if (cut) throw MemberProblem.CutOff() }
        override fun redeem(access: ByteArray, device: String): MemberLine.Joined {
            if (offline) throw MemberProblem.Unreachable()
            if (!access.contentEquals(serial.access) || (used && device != this.device)) throw MemberProblem.Refused()
            used = true; this.device = device
            return MemberLine.Joined("token", macId, proof)
        }
        override fun files(token: String): Map<String, MemberLine.Listed> { check(); return bucket.mapValues { MemberLine.Listed(Crypto.sha256(it.value).base64()) } }
        override fun file(name: String, token: String): ByteArray? { check(); return bucket[name] }
        override fun put(card: ByteArray, token: String) { check(); bucket["pc"] = card }

        val mac by lazy { Pairing(macId, "Mac", macSeal.publicKey, macSync.publicKey, device) }
        fun step(): Pairing.Match? { val match = mac.step(Card.read(bucket["pc"]!!, macId)); bucket["$macId.passrat-mac"] = mac.card(ByteArray(32)); return match }
        fun share(at: Double, vararg names: String, format: Int = 1, by: String = macId, key: SoftKey = macSync, more: List<Owner> = emptyList()) {
            val seal = JSONObject().put(device, JSONObject().put("encapsulatedKey", macSeal.publicKey.base64()).put("ciphertext", "AAAA"))
            val logins = JSONArray(names.map { JSONObject().put("id", it).put("site", "https://$it.example").put("username", "rat").put("savedOn", "Mac").put("savedAt", at).put("seals", seal) })
            val owners = JSONArray((listOf(Owner(macId, macSeal.publicKey, macSync.publicKey)) + more).map(Owner::json))
            val plain = JSONObject().put("kind", "member").put("format", format).put("at", at).put("owners", owners).put("logins", logins).put("new", 1).toString().toByteArray()
            val nonce = ByteArray(12).also { SecureRandom().nextBytes(it) }
            val shared = Crypto.hkdf(key.agree(P256.read(keys.sync.publicKey)!!), "passrat-sharing-v2")
            bucket["${by}_$device.passrat-sync"] = nonce + Cipher.getInstance("AES/GCM/NoPadding").run { init(Cipher.ENCRYPT_MODE, SecretKeySpec(shared, "AES"), GCMParameterSpec(128, nonce)); updateAAD("$by>$device".toByteArray()); doFinal(plain) }
        }
    }

    private fun member(line: Line) = Member(place, MemFolder(), keys) { line }

    private fun joined(line: Line): Member {
        val member = member(line)
        member.join(text)
        assertEquals(Member.State.Joining(null), member.state)
        var number: String? = null
        repeat(4) { line.step()?.let { number = it.number }; member.sync() }
        assertNotNull(number)
        assertEquals(Member.State.Joining(number), member.state)
        line.share(10.0, "one", "two"); line.bucket.remove("$macId.passrat-mac")
        member.sync()
        assertEquals(Member.State.Joined, member.state)
        return member
    }

    @Test fun joinsAndFollows() {
        repeat(20) { // the device's random id decides who leads
            saved = null
            val line = Line(); val member = joined(line)
            assertEquals(listOf("one", "two"), member.shared!!.logins.map { it.id })
            assertFalse("the secret for joining is gone", JSONObject(saved!!).has("pair"))
            line.share(11.0, "two"); member.sync()
            assertEquals(listOf("two"), member.shared!!.logins.map { it.id })
            line.share(9.0, "one", "two"); member.sync()
            assertEquals("an older file is refused", listOf("two"), member.shared!!.logins.map { it.id })
            line.offline = true
            assertThrows(MemberProblem.Unreachable::class.java) { member.sync() }
            assertEquals("still there after a restart", listOf("two"), member(line).shared!!.logins.map { it.id })
            line.offline = false; line.cut = true
            assertThrows(MemberProblem.CutOff::class.java) { member.sync() }
            assertEquals(Member.State.CutOff, member.state); assertNull(saved); assertNull(member.shared)
        }
    }

    @Test fun secondMac() {
        val line = Line(); val member = joined(line); val id = "80000000-0000-4000-8000-000000000002"; val key = SoftKey.make()
        line.share(12.0, "evil", by = id, key = key); member.sync()
        assertEquals("not one of the owner's Macs", listOf("one", "two"), member.shared!!.logins.map { it.id })
        line.share(13.0, "one", more = listOf(Owner(id, key.publicKey, key.publicKey))); member.sync()
        line.share(14.0, "three", by = id, key = key); member.sync()
        assertEquals(listOf("three"), member.shared!!.logins.map { it.id })
    }

    @Test fun refusals() {
        val wrong = Line().apply { proof = ByteArray(32) }; val member = member(wrong)
        member.join(text)
        assertThrows(MemberProblem.WrongOwner::class.java) { repeat(4) { wrong.step(); member.sync() } }
        assertNull(saved)
        val early = Line(); member(early).join(text); early.share(10.0, "one")
        assertThrows(MemberProblem.TooEarly::class.java) { member(early).sync() }
        assertNull(saved)
        assertThrows(MemberProblem.Refused::class.java) { member(Line().apply { used = true; device = "x" }).join(text) }
        assertNull(saved)
        assertThrows(MemberProblem.BadSerial::class.java) { member(Line()).join("PR1-nothing") }
        val new = Line(); val old = joined(new); new.share(20.0, "x", format = 2)
        assertThrows(MemberProblem.TooNew::class.java) { old.sync() }
        assertEquals(Member.State.Joined, old.state)
        assertThrows(MemberProblem.Already::class.java) { old.join(text) }
    }

    @Test fun lostAnswerKeepsTheDevice() {
        val line = Line().apply { offline = true }; val member = member(line)
        assertThrows(MemberProblem.Unreachable::class.java) { member.join(text) }
        val device = JSONObject(saved!!).getString("device")
        line.used = true; line.device = device; line.offline = false
        member(line).join(text)
        assertEquals(device, line.device)
    }
}

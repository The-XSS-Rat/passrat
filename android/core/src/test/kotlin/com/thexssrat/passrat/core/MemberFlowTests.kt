package com.thexssrat.passrat.core

import java.io.File
import java.io.IOException
import java.security.SecureRandom
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** One of the phone's small files, kept in memory. */
internal class MemPlace : Place {
    var text: String? = null
    var saves = 0
    override fun load() = text
    override fun save(text: String) { this.text = text; saves++ }
    override fun delete() { text = null }
}

/** The folder with the mails, kept in memory. */
internal class MemFolder : Folder {
    val files = mutableMapOf<String, ByteArray>()
    var writes = 0
    /** Reading this one fails. */
    var unreadable: String? = null
    /** Writing this one fails, as on a full disk. */
    var full: String? = null
    override fun names() = files.keys.toList()
    override fun read(name: String): ByteArray? { if (name == unreadable) throw IOException("unreadable"); return files[name]?.copyOf() }
    override fun write(name: String, data: ByteArray) { if (name == full) throw IOException("full"); files[name] = data.copyOf(); writes++ }
    override fun delete(name: String) { files.remove(name) }
    override fun deleteAll() = files.clear()
}

/** The Worker, and the owner's Mac behind it. The Mac's files are in `bucket`, and `calls` counts every network call. */
private class FakeWorker(var serial: Serial, private val deviceSync: ByteArray) : MemberLine {
    val macId = "80000000-0000-4000-8000-000000000001"
    val macSeal = SoftKey.make()
    val macSync = SoftKey.make()
    val macOwner: Owner get() = Owner(macId, macSeal.publicKey, macSync.publicKey)
    val bucket = mutableMapOf<String, ByteArray>()
    val ghosts = mutableSetOf<String>()
    /** When each mail was uploaded. An old Worker doesn't say. */
    val uploaded = mutableMapOf<String, Double>()
    var old = false
    /** The mails that were asked for, in order. */
    val asked = mutableListOf<String>()
    val hosts = mutableListOf<String>()
    var device = ""; var used = false
    var offline = false; var cut = false
    var refuse: MemberProblem? = null
    /** Fetching this file fails, as when the connection drops. */
    var breaks: String? = null
    var calls = 0; var puts = 0; var reads = 0
    private var pairing: Pairing? = null
    val proof get() = Serial.proof(serial.pair, macId, macSeal.publicKey, macSync.publicKey)

    private fun call() { calls++; if (offline) throw MemberProblem.Unreachable(); if (cut) throw MemberProblem.CutOff() }

    override fun redeem(access: ByteArray, device: String): MemberLine.Joined {
        call(); refuse?.let { throw it }
        if (!access.contentEquals(serial.access) || (used && device != this.device)) throw MemberProblem.Refused()
        if (device != this.device) pairing = null
        used = true; this.device = device
        return MemberLine.Joined("token", macId, proof)
    }
    override fun files(token: String): Map<String, MemberLine.Listed> {
        call()
        fun listed(name: String, tag: String) = MemberLine.Listed(tag, if (old) 0.0 else uploaded[name] ?: 0.0)
        return bucket.mapValues { listed(it.key, Crypto.sha256(it.value).base64()) } + ghosts.associateWith { listed(it, "ghost") }
    }
    override fun file(name: String, token: String): ByteArray? { call(); reads++; if (name.startsWith("mail-")) asked += name; if (name == breaks) throw MemberProblem.Unreachable(); return bucket[name] }
    override fun put(card: ByteArray, token: String) { call(); puts++; bucket["pc"] = card }

    /** A mail's copy for `to`, under the name the Worker gives it. Returns that name. */
    fun mail(number: Int, at: Double = number.toDouble(), subject: String = "mail $number", to: String = device): String {
        val id = "%032x".format(number); val name = "mail-$id-$to.bin"
        bucket[name] = sealMail(deviceSync, id, mailText(at, subject))
        // The Worker dates the mail first and uploads it right after.
        uploaded[name] = at + 0.5
        return name
    }

    /** The Mac reads the device's card and writes its own. */
    fun macStep(): Pairing.Match? {
        val mac = pairing ?: Pairing(macId, "Mac", macSeal.publicKey, macSync.publicKey, device).also { pairing = it }
        val match = mac.step(Card.read(bucket["pc"]!!, macId))
        bucket["$macId.passrat-mac"] = mac.card(ByteArray(32))
        return match
    }

    /** Writes one sync file for this device, sealed with `key` and bound to `by`. */
    fun write(name: String, plain: ByteArray, by: String, key: SoftKey) {
        val nonce = ByteArray(12).also { SecureRandom().nextBytes(it) }
        val shared = Crypto.hkdf(key.agree(P256.read(deviceSync)!!), "passrat-sharing-v2")
        bucket[name] = nonce + Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.ENCRYPT_MODE, SecretKeySpec(shared, "AES"), GCMParameterSpec(128, nonce))
            updateAAD("$by>$device".toByteArray())
            doFinal(plain)
        }
    }

    /** The owner shares these logins with this device, in a file from `by`. */
    fun share(at: Double, vararg names: String, by: String = macId, key: SoftKey = macSync, owners: List<Owner> = listOf(macOwner)) {
        val seal = JSONObject().put(device, JSONObject().put("encapsulatedKey", macSeal.publicKey.base64()).put("ciphertext", "AAAA"))
        val logins = JSONArray(names.map { JSONObject().put("id", it).put("site", "https://$it.example").put("username", "rat").put("savedOn", "Mac").put("savedAt", at).put("seals", seal) })
        val plain = JSONObject().put("kind", "member").put("format", 1).put("at", at).put("owners", JSONArray(owners.map { it.json() })).put("logins", logins)
        write("${by}_$device.passrat-sync", plain.toString().toByteArray(), by, key)
    }
}

/** A phone, its place, and the worker it talks to. */
private class Phone {
    val text = serialTextFor(ByteArray(16).also { SecureRandom().nextBytes(it) })
    val place = MemPlace()
    val mail = MemFolder()
    val keys = object : DeviceKeys { override val sealing = SoftKey.make(); override val sync = SoftKey.make() }
    val worker = FakeWorker(Serial.read(text)!!, keys.sync.publicKey)

    fun member() = Member(place, mail, keys) { host -> worker.hosts += host; worker }

    /** Joins, lets the Mac approve, and takes the Mac's first shared file. */
    fun joined(): Member {
        val member = member()
        member.join(text)
        repeat(4) { worker.macStep(); member.sync() }
        worker.share(10.0, "one", "two")
        worker.bucket.remove("${worker.macId}.passrat-mac")
        member.sync()
        assertEquals(Member.State.Joined, member.state)
        return member
    }
}

private fun Member.ids() = shared!!.logins.map { it.id }
private fun Member.subjects() = mails.map { it.subject }
private fun Phone.kept() = mail.files.keys - "skipped.json"
private fun Phone.skipped(of: String) = mail.files["skipped.json"]?.let { JSONObject(String(it)).getJSONArray(of) }?.let { list -> (0 until list.length()).map(list::getString) }.orEmpty()

class MemberFlowTests {
    @Test fun joiningAsksOneHostAndWaitsForTheMac() {
        val phone = Phone(); val member = phone.member()
        assertEquals(Member.State.None, member.state)
        member.join(phone.text)
        assertTrue(phone.worker.hosts.isNotEmpty())
        assertTrue(phone.worker.hosts.all { it == "vault.example.com" })
        assertEquals(Member.State.Joining(null), member.state)
        assertEquals(1, phone.worker.puts)
        assertNull(member.shared)
    }

    @Test fun aRefusedSerialLeavesNothingBehind() {
        val phone = Phone(); phone.worker.refuse = MemberProblem.Refused()
        val member = phone.member()
        assertThrows(MemberProblem.Refused::class.java) { member.join(phone.text) }
        assertNull(phone.place.text)
        assertEquals(Member.State.None, member.state)
    }

    @Test fun aNewSerialAfterAFailedAnswerGetsANewDevice() {
        val phone = Phone(); phone.worker.offline = true
        assertThrows(MemberProblem.Unreachable::class.java) { phone.member().join(phone.text) }
        val first = JSONObject(phone.place.text!!).getString("device")
        val second = serialTextFor(ByteArray(16) { 9 })
        phone.worker.serial = Serial.read(second)!!; phone.worker.offline = false
        phone.member().join(second)
        assertNotEquals(first, JSONObject(phone.place.text!!).getString("device"))
        assertEquals(phone.worker.device, JSONObject(phone.place.text!!).getString("device"))
    }

    @Test fun leaveForgetsEverythingAndStopsAsking() {
        val phone = Phone(); val member = phone.joined()
        member.leave()
        assertNull(phone.place.text); assertNull(member.shared); assertEquals(Member.State.None, member.state)
        val calls = phone.worker.calls
        member.sync()
        assertEquals(calls, phone.worker.calls)
    }

    @Test fun syncWithNothingToSyncDoesNoNetworkWork() {
        val phone = Phone()
        val member = phone.member(); member.sync()
        assertEquals(0, phone.worker.calls)
        assertEquals(Member.State.None, member.state)

        phone.worker.offline = true
        assertThrows(MemberProblem.Unreachable::class.java) { phone.member().join(phone.text) }
        phone.worker.offline = false
        val before = phone.worker.calls
        phone.member().sync()
        assertEquals(before, phone.worker.calls)

        val joining = Phone(); joining.member().join(joining.text)
        joining.place.text = JSONObject(joining.place.text!!).also { it.remove("token") }.toString()
        val calls = joining.worker.calls
        val state = joining.member().also { it.sync() }.state
        assertEquals(calls, joining.worker.calls)
        assertEquals(Member.State.Joining(null), state)
    }

    @Test fun aFileMissingItsPairOrProofWaitsWithoutChanging() {
        for (key in listOf("pair", "proof")) {
            val phone = Phone(); phone.member().join(phone.text)
            phone.place.text = JSONObject(phone.place.text!!).also { it.remove(key) }.toString()
            val puts = phone.worker.puts
            val member = phone.member(); member.sync()
            assertEquals(Member.State.Joining(null), member.state)
            assertEquals(puts, phone.worker.puts)
        }
    }

    @Test fun aSyncFileThatIsThereWhenThePairingCompletesIsAccepted() {
        val phone = Phone(); val member = phone.member(); member.join(phone.text)
        val device = phone.worker.device
        val card = "${phone.worker.macId}.passrat-mac"
        // Stop once the Mac has answered or revealed to this phone. The phone's next sync completes the pairing.
        var ready = false
        repeat(6) {
            if (!ready) {
                phone.worker.macStep()
                val seen = JSONObject(String(phone.worker.bucket[card]!!))
                if (seen.getJSONObject("answers").has(device) || seen.getJSONObject("reveals").has(device)) ready = true else member.sync()
            }
        }
        assertTrue(ready)
        phone.worker.share(10.0, "one", "two")
        member.sync()
        assertEquals(Member.State.Joined, member.state)
        assertEquals(listOf("one", "two"), member.ids())
    }

    @Test fun anUnchangedCardIsNotSentAgain() {
        val phone = Phone(); val member = phone.member(); member.join(phone.text)
        assertEquals(1, phone.worker.puts)
        member.sync()
        assertEquals(1, phone.worker.puts)
    }

    @Test fun aCardThatIsNotTheOwnersOrIsUnreadableIsIgnored() {
        val phone = Phone(); val member = phone.member(); member.join(phone.text)
        val card = "${phone.worker.macId}.passrat-mac"
        val stranger = Pairing("90000000-0000-4000-8000-000000000009", "Other", SoftKey.make().publicKey, SoftKey.make().publicKey, phone.worker.device)
        phone.worker.bucket[card] = stranger.card(ByteArray(32))
        member.sync()
        assertEquals(Member.State.Joining(null), member.state)
        phone.worker.bucket[card] = byteArrayOf(1, 2, 3)
        member.sync()
        assertEquals(Member.State.Joining(null), member.state)
    }

    @Test fun aSnapshotThatMakesNoSenseIsNotShownAfterARestart() {
        val phone = Phone(); phone.joined()
        phone.place.text = JSONObject(phone.place.text!!).put("snapshot", JSONObject().put("kind", "mac")).toString()
        val member = phone.member()
        assertNull(member.shared)
        assertEquals(Member.State.Joined, member.state)
    }

    @Test fun aRestartWhileWaitingShowsJoiningWithoutANumber() {
        val phone = Phone(); phone.member().join(phone.text)
        assertEquals(Member.State.Joining(null), phone.member().state)
    }

    @Test fun aCutOffPhoneCanJoinAgainWithANewSerial() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.cut = true
        assertThrows(MemberProblem.CutOff::class.java) { member.sync() }
        assertEquals(Member.State.CutOff, member.state)
        assertNull(phone.place.text)
        phone.worker.cut = false; phone.worker.used = false
        val second = serialTextFor(ByteArray(16) { 9 })
        phone.worker.serial = Serial.read(second)!!
        val again = phone.member()
        again.join(second)
        assertEquals(Member.State.Joining(null), again.state)
    }

    @Test fun theNewestOwnersFileWins() {
        // The other Mac's file is newer: it is read after the first Mac's file and wins.
        val later = Phone(); val laterMember = later.joined()
        val key = SoftKey.make(); val other = Owner("90000000-0000-4000-8000-000000000009", key.publicKey, key.publicKey)
        later.worker.share(11.0, "one", owners = listOf(later.worker.macOwner, other)); laterMember.sync()
        later.worker.share(12.0, "mac-old"); later.worker.share(13.0, "other-new", by = other.id, key = key)
        laterMember.sync()
        assertEquals(13.0, laterMember.shared!!.at, 0.0)
        assertEquals(listOf("other-new"), laterMember.ids())

        // The Mac's file is newer: the other owner's older file is read second and loses.
        val earlier = Phone(); val earlierMember = earlier.joined()
        earlier.worker.share(11.0, "one", owners = listOf(earlier.worker.macOwner, other)); earlierMember.sync()
        earlier.worker.share(13.0, "mac-new"); earlier.worker.share(12.0, "other-old", by = other.id, key = key)
        earlierMember.sync()
        assertEquals(13.0, earlierMember.shared!!.at, 0.0)
        assertEquals(listOf("mac-new"), earlierMember.ids())
    }

    @Test fun aSecondOwnerWhoseKeyCannotBeUsedIsSkipped() {
        val key = SoftKey.make()
        for (broken in listOf<ByteArray?>(null, ByteArray(65) { 1 })) {
            val phone = Phone(); val member = phone.joined()
            val other = Owner("90000000-0000-4000-8000-000000000009", key.publicKey, broken)
            phone.worker.share(11.0, "one", owners = listOf(phone.worker.macOwner, other)); member.sync()
            phone.worker.share(12.0, "from-other", by = other.id, key = key); member.sync()
            assertEquals(11.0, member.shared!!.at, 0.0)
            assertEquals(listOf("one"), member.ids())
        }
    }

    @Test fun filesThatAreGoneOrUnreadableAreSkipped() {
        val phone = Phone(); val member = phone.joined()
        val name = "${phone.worker.macId}_${phone.worker.device}.passrat-sync"
        // Listed, but the file cannot be fetched.
        phone.worker.bucket.remove(name); phone.worker.ghosts += name
        member.sync()
        assertEquals(listOf("one", "two"), member.ids())
        phone.worker.ghosts.clear()

        phone.worker.bucket[name] = ByteArray(10) { 1 }
        member.sync()
        assertEquals(10.0, member.shared!!.at, 0.0)

        phone.worker.write(name, "not json".toByteArray(), phone.worker.macId, phone.worker.macSync)
        member.sync()
        assertEquals(10.0, member.shared!!.at, 0.0)

        phone.worker.write(name, JSONObject().put("kind", "member").put("format", 1).toString().toByteArray(), phone.worker.macId, phone.worker.macSync)
        member.sync()
        assertEquals(listOf("one", "two"), member.ids())
    }

    @Test fun anUnchangedFileIsNotDownloadedAgain() {
        val phone = Phone(); val member = phone.joined()
        val reads = phone.worker.reads
        member.sync()
        assertEquals(reads, phone.worker.reads)
    }

    @Test fun aFileAsOldAsTheOneHereIsAcceptedButAnOlderOneIsNot() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.share(10.0, "same")
        member.sync()
        assertEquals(listOf("same"), member.ids())
        phone.worker.share(9.0, "older")
        member.sync()
        assertEquals(listOf("same"), member.ids())
    }

    @Test fun openOpensOnlyWithTheRightKeyAndBinding() {
        val all = JSONObject(File(System.getProperty("examples"), "examples.json").readText())
        val reader = SoftKey.read(all.getString("readerPrivate"), all.getString("readerPublic").fromBase64())
        val keys = object : DeviceKeys { override val sealing = reader; override val sync = SoftKey.make() }
        val member = Member(MemPlace(), MemFolder(), keys) { throw IllegalStateException("no network") }
        val seal = all.getJSONArray("seals").map { it as JSONObject }.first { it.getJSONArray("parts").length() == 3 }
        val parts = seal.getJSONArray("parts").map { it as String }
        val sealed = Seal(seal.getString("encapsulatedKey").fromBase64(), seal.getString("ciphertext").fromBase64())
        assertEquals(seal.getString("value"), member.open(Login(parts[0], parts[1], parts[2], "Mac", 1.0, sealed)))
        assertThrows(AEADBadTagException::class.java) { member.open(Login(parts[0], parts[1], "someone-else", "Mac", 1.0, sealed)) }
    }

    @Test fun aDeviceFetchesItsOwnMailsAndShowsThemNewestFirst() {
        val phone = Phone(); val member = phone.joined()
        assertEquals(emptyList<Mail>(), member.mails)
        assertTrue(phone.mail.files.isEmpty())
        val name = phone.worker.mail(1, at = 5.0, subject = "older")
        phone.worker.mail(2, at = 6.0, subject = "newer")
        phone.worker.mail(3, to = "90000000-0000-4000-8000-000000000009")
        phone.worker.bucket["mail-${"4".repeat(32)}.bin"] = byteArrayOf(1)
        phone.worker.bucket["mail-key.json"] = byteArrayOf(1)
        val reads = phone.worker.reads
        member.sync()
        assertEquals(listOf("newer", "older"), member.subjects())
        assertEquals("%032x".format(2), member.mails[0].id)
        assertEquals(reads + 2, phone.worker.reads)
        // The box as it was fetched, and nothing readable.
        assertArrayEquals(phone.worker.bucket[name], phone.mail.files[name])
        assertEquals(2, phone.kept().size)
        assertTrue(phone.mail.files.values.none { String(it, Charsets.ISO_8859_1).contains("older") })

        val writes = phone.mail.writes
        member.sync()
        assertEquals(reads + 2, phone.worker.reads)
        assertEquals(writes, phone.mail.writes)
    }

    @Test fun mailsThatWereKeptShowAfterARestartWithoutTheNetwork() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.mail(1); member.sync()
        phone.worker.offline = true
        val again = phone.member()
        assertEquals(emptyList<Mail>(), again.mails)
        assertThrows(MemberProblem.Unreachable::class.java) { again.sync() }
        assertEquals(listOf("mail 1"), again.subjects())
        phone.worker.offline = false
        val reads = phone.worker.reads
        again.sync()
        // The shared file is read again after a restart, the mail isn't.
        assertEquals(reads + 1, phone.worker.reads)
    }

    @Test fun aSyncFetchesAtMostTwentyMailsAndKeepsTheNewestHundred() {
        val phone = Phone(); val member = phone.joined()
        // The names go up while the dates go down.
        for (number in 1..110) phone.worker.mail(number, at = 1000.0 - number)
        var reads = phone.worker.reads
        for (count in listOf(20, 40, 60, 80, 100, 100)) {
            member.sync()
            assertEquals(count, member.mails.size)
        }
        // The ten oldest can't be among the newest, so they are never asked for.
        assertEquals(reads + 100, phone.worker.reads)
        assertEquals((1..100).map { "mail $it" }, member.subjects())
        assertEquals(100, phone.kept().size)

        // A newer one pushes the oldest out, and what was pushed out isn't fetched again, also after a restart.
        phone.worker.mail(111, at = 2000.0)
        reads = phone.worker.reads
        member.sync()
        assertEquals("mail 111", member.subjects().first())
        assertEquals("mail 99", member.subjects().last())
        val again = phone.member(); again.sync(); again.sync()
        assertEquals(member.subjects(), again.subjects())
        // The new mail, and the shared file once after the restart.
        assertEquals(reads + 2, phone.worker.reads)
    }

    @Test fun mailsWithTheSameDateKeepOneOrder() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.mail(1, at = 7.0); phone.worker.mail(2, at = 7.0)
        member.sync()
        assertEquals(listOf("mail 2", "mail 1"), member.subjects())
    }

    @Test fun aBoxThatDoesNotOpenIsNotFetchedAgain() {
        val phone = Phone(); val member = phone.joined()
        val name = phone.worker.mail(1)
        phone.worker.bucket[name] = ByteArray(200) { 4 }
        phone.worker.mail(2)
        val reads = phone.worker.reads
        member.sync(); member.sync()
        phone.member().also { it.sync() }
        assertEquals(listOf("mail 2"), member.subjects())
        // Both once, and the shared file once after the restart.
        assertEquals(reads + 3, phone.worker.reads)
        assertEquals(listOf(name), phone.skipped("bad"))
        assertEquals(1, phone.kept().size)
    }

    @Test fun aMailThatIsGoneFromTheListGoesHereToo() {
        val phone = Phone(); val member = phone.joined()
        val gone = phone.worker.mail(1); val bad = phone.worker.mail(2); phone.worker.mail(3)
        phone.worker.bucket[bad] = byteArrayOf(1)
        member.sync()
        phone.worker.bucket.remove(gone); phone.worker.bucket.remove(bad)
        member.sync()
        assertEquals(listOf("mail 3"), member.subjects())
        assertEquals(1, phone.kept().size)
        assertEquals(emptyList<String>(), phone.skipped("bad") + phone.skipped("pushed"))
    }

    @Test fun aMailThatIsListedButMissingIsAskedForAgain() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.ghosts += "mail-${"1".repeat(32)}-${phone.worker.device}.bin"
        val reads = phone.worker.reads
        member.sync(); member.sync()
        assertEquals(reads + 2, phone.worker.reads)
        assertTrue(phone.mail.files.isEmpty())
    }

    @Test fun whatArrivedIsKeptWhenTheConnectionDrops() {
        val phone = Phone(); val member = phone.joined()
        // The newer one is fetched first.
        phone.worker.breaks = phone.worker.mail(1); phone.worker.mail(2)
        assertThrows(MemberProblem.Unreachable::class.java) { member.sync() }
        assertEquals(listOf("mail 2"), member.subjects())
        assertEquals(1, phone.kept().size)
    }

    @Test fun aKeptFileThatMakesNoSenseIsFetchedAgain() {
        val phone = Phone(); phone.joined()
        val name = phone.worker.mail(1)
        for (broken in listOf("not json", "{}", """{"bad":1,"pushed":[]}""")) {
            phone.mail.files.clear(); phone.mail.files["skipped.json"] = broken.toByteArray()
            val member = phone.member(); member.sync()
            assertEquals(listOf("mail 1"), member.subjects())
        }
    }

    @Test fun aKeptFileWithAnotherNameOrThatCannotBeReadIsDeleted() {
        val phone = Phone(); val member = phone.joined()
        val name = phone.worker.mail(1); val other = phone.worker.mail(2); member.sync()
        // A short name, one that only starts right, a write that was cut off, and a file that can't be read.
        val junk = listOf("x", "mail-12.bin", "$name.new", "mail-${"g".repeat(32)}-${phone.worker.device}.bin")
        for (one in junk) phone.mail.files[one] = phone.mail.files.getValue(name)
        phone.mail.unreadable = name
        phone.worker.offline = true
        val again = phone.member()
        assertThrows(MemberProblem.Unreachable::class.java) { again.sync() }
        assertEquals(listOf("mail 2"), again.subjects())
        assertEquals(setOf(other), phone.kept())
        // And it is fetched again.
        phone.mail.unreadable = null; phone.worker.offline = false
        again.sync()
        assertEquals(listOf("mail 2", "mail 1"), again.subjects())
    }

    @Test fun aListOfSkippedNamesThatCannotBeReadIsStartedAgain() {
        val phone = Phone(); phone.joined()
        phone.worker.mail(1)
        phone.mail.files["skipped.json"] = ByteArray(1); phone.mail.unreadable = "skipped.json"
        val member = phone.member(); member.sync()
        assertEquals(listOf("mail 1"), member.subjects())
    }

    @Test fun aBoxThatIsTooLargeIsNotKeptOrFetchedAgain() {
        val phone = Phone(); val member = phone.joined()
        // A box is what was sealed and 93 bytes.
        fun subject(size: Int) = "s".repeat(size - 93 - mailText(1.0, "").length)
        val fits = phone.worker.mail(1, at = 1.0, subject = subject(300_000))
        val large = phone.worker.mail(2, at = 1.0, subject = subject(300_001))
        assertEquals(300_000, phone.worker.bucket.getValue(fits).size)
        assertEquals(300_001, phone.worker.bucket.getValue(large).size)
        member.sync(); member.sync()
        phone.member().sync()
        assertEquals(listOf(fits), phone.worker.asked - large)
        assertEquals(1, phone.worker.asked.count { it == large })
        assertEquals(setOf(fits), phone.kept())
        assertEquals(listOf(large), phone.skipped("bad"))
    }

    // Finding 2: the newest first, by when the Worker got them.

    private fun Phone.upload(numbers: IntProgression) { for (number in numbers) worker.mail(number) }
    private fun newest(from: Int, to: Int) = (from downTo to).map { "mail $it" }

    @Test fun afterABacklogTheNewestComeFirstAndTheRestIsNeverFetched() {
        val phone = Phone(); val member = phone.joined()
        // The names go up with the dates.
        phone.upload(1..500)
        member.sync()
        assertEquals(newest(500, 481), member.subjects())
        repeat(4) { member.sync() }
        assertEquals(newest(500, 401), member.subjects())
        val reads = phone.worker.reads
        member.sync()
        phone.member().also { it.sync() }
        // Only the shared file, once after the restart.
        assertEquals(reads + 1, phone.worker.reads)
        assertEquals(emptyList<String>(), phone.skipped("pushed"))

        // Another backlog on top of a full phone costs no more.
        phone.upload(501..1000)
        repeat(6) { member.sync() }
        assertEquals(newest(1000, 901), member.subjects())
        assertEquals(reads + 101, phone.worker.reads)
    }

    @Test fun aMailThatWasUploadedLateIsFetchedOnceAndLeftOut() {
        val phone = Phone(); val member = phone.joined()
        phone.upload(101..200); repeat(5) { member.sync() }
        // Older than all that are here, but uploaded after the oldest of them was made.
        val late = phone.worker.mail(1, at = 50.0); phone.worker.uploaded[late] = 101.0
        member.sync(); member.sync()
        assertEquals(1, phone.worker.asked.count { it == late })
        assertEquals(newest(200, 101), member.subjects())
        assertEquals(listOf(late), phone.skipped("pushed"))
    }

    @Test fun withoutUploadTimesTheNamesDecideAndAllAreFetched() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.old = true
        // The newest have the last names, so they come last.
        phone.upload(1..110)
        member.sync()
        assertEquals((1..20).map { "%032x".format(it) }, phone.worker.asked.map { it.substring(5, 37) })
        repeat(5) { member.sync() }
        assertEquals(newest(110, 11), member.subjects())
        assertEquals(10, phone.skipped("pushed").size)
        // A full phone still gets new ones.
        phone.upload(111..111)
        member.sync()
        assertEquals(newest(111, 12), member.subjects())
    }

    @Test fun uploadsAtTheSameTimeAreFetchedInNameOrder() {
        val phone = Phone(); val member = phone.joined()
        val names = (1..25).map { number -> phone.worker.mail(number, at = 1.0) }
        val last = phone.worker.mail(26, at = 2.0)
        member.sync()
        assertEquals(listOf(last) + names.take(19), phone.worker.asked)
    }

    // Finding 5: what was pushed out comes back when there is room.

    @Test fun whatWasPushedOutComesBackWhenNewerOnesAreDeleted() {
        for (old in listOf(false, true)) {
            val phone = Phone(); val member = phone.joined()
            phone.worker.old = old
            val bad = phone.worker.mail(500); phone.worker.bucket[bad] = byteArrayOf(1)
            phone.upload(1..100); repeat(6) { member.sync() }
            phone.upload(101..110); member.sync()
            assertEquals(newest(110, 11), member.subjects())
            assertEquals(10, phone.skipped("pushed").size)

            for (number in 106..110) phone.worker.bucket.keys.removeIf { it.startsWith("mail-%032x-".format(number)) }
            member.sync()
            assertEquals(newest(105, 6), member.subjects())
            // What didn't open stays skipped.
            assertEquals(1, phone.worker.asked.count { it == bad })
            assertEquals(listOf(bad), phone.skipped("bad"))
        }
    }

    // Finding 4: a problem while saving doesn't hide the one before it.

    @Test fun aProblemWhileSavingWhatIsSkippedDoesNotHideWhyTheFetchStopped() {
        val phone = Phone(); val member = phone.joined()
        val bad = phone.worker.mail(2); phone.worker.bucket[bad] = byteArrayOf(1)
        phone.worker.breaks = phone.worker.mail(1)
        phone.mail.full = "skipped.json"
        val problem = assertThrows(MemberProblem.Unreachable::class.java) { member.sync() }
        assertEquals("full", problem.suppressed.single().message)
        // On its own it is told.
        phone.worker.breaks = null; phone.worker.bucket[bad] = byteArrayOf(2)
        phone.mail.files.clear()
        val again = phone.member()
        assertEquals("full", assertThrows(IOException::class.java) { again.sync() }.message)
        assertEquals(listOf("mail 1"), again.subjects())
    }

    // Finding 6: what was kept shows before the network answers.

    @Test fun keptMailsCanBeLoadedWithoutTheNetwork() {
        val phone = Phone(); val member = phone.joined()
        phone.worker.mail(1); member.sync()
        val calls = phone.worker.calls
        val again = phone.member()
        again.loadMails(); again.loadMails()
        assertEquals(listOf("mail 1"), again.subjects())
        assertEquals(calls, phone.worker.calls)
        // Nothing is read on a phone that didn't join.
        again.leave()
        phone.mail.files["x"] = byteArrayOf(1)
        phone.member().loadMails()
        assertEquals(setOf("x"), phone.mail.files.keys)
    }

    @Test fun aKeptBoxThatNoLongerOpensIsLeftOut() {
        val phone = Phone(); val member = phone.joined()
        val name = phone.worker.mail(1); member.sync()
        phone.mail.files[name] = ByteArray(100)
        val again = phone.member(); again.sync()
        assertEquals(emptyList<Mail>(), again.mails)
        assertEquals(emptySet<String>(), phone.kept())
    }

    @Test fun leavingAndBeingCutOffDeleteTheMails() {
        for (cut in listOf(false, true)) {
            val phone = Phone(); val member = phone.joined()
            phone.worker.mail(1); member.sync()
            assertEquals(1, member.mails.size)
            if (cut) {
                phone.worker.cut = true
                assertThrows(MemberProblem.CutOff::class.java) { member.sync() }
            } else member.leave()
            assertTrue(phone.mail.files.isEmpty())
            assertEquals(emptyList<Mail>(), member.mails)
        }
    }

    @Test fun beingCutOffWhileFetchingAMailAlsoDeletesEverything() {
        val phone = Phone(); phone.joined()
        phone.worker.mail(1); phone.worker.mail(2)
        // Cut off between the two mails.
        val line = object : MemberLine by phone.worker {
            override fun file(name: String, token: String): ByteArray? {
                if (name.contains("${"0".repeat(31)}1")) throw MemberProblem.CutOff()
                return phone.worker.file(name, token)
            }
        }
        val member = Member(phone.place, phone.mail, phone.keys) { line }
        assertThrows(MemberProblem.CutOff::class.java) { member.sync() }
        assertNull(phone.place.text); assertTrue(phone.mail.files.isEmpty())
        assertEquals(emptyList<Mail>(), member.mails)
    }
}

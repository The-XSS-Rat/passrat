package com.thexssrat.passrat.core

import java.util.UUID
import org.json.JSONObject

sealed class MemberProblem(message: String) : Exception(message) {
    class BadSerial : MemberProblem("That isn't a serial key. It starts with PR1 and ends with an address. Copy all of it.")
    class Refused : MemberProblem("This serial key doesn't work. It may be used already, cancelled or older than 7 days. Make a new one on your Mac.")
    class Already : MemberProblem("This phone already joined. Leave first.")
    class CutOff : MemberProblem("This phone's access was removed, so everything shared with it was deleted here.")
    class SlowDown : MemberProblem("Too many tries. Wait a minute.")
    class Unreachable : MemberProblem("PassRat can't reach the internet right now.")
    class Failed(status: Int) : MemberProblem("The PassRat Worker answered with error $status.")
    class WrongOwner : MemberProblem("What answered isn't the Mac that made this serial key, so nothing was shared. Make a new serial key.")
    class TooEarly : MemberProblem("Your Mac approved this phone before it could show its number, so the numbers weren't compared. Remove it on your Mac and make a new serial key.")
    class TooNew : MemberProblem("Your Mac has a newer PassRat. Update PassRat on this phone.")
    class BadCode : MemberProblem("PassRat can't read this account from an authenticator app.")
}

/** What this device asks the Worker. */
interface MemberLine {
    class Joined(val token: String, val owner: String, val proof: ByteArray)
    /** A file as the list has it: its version, and when it was uploaded in Unix seconds. 0 from a Worker that doesn't say. */
    data class Listed(val tag: String, val at: Double = 0.0)

    fun redeem(access: ByteArray, device: String): Joined
    /** Each file by its name. */
    fun files(token: String): Map<String, Listed>
    /** Null when there is no such file. */
    fun file(name: String, token: String): ByteArray?
    fun put(card: ByteArray, token: String)
}

/** Keeps one small text, encrypted on a real phone. */
interface Place { fun load(): String?; fun save(text: String); fun delete() }

/** A folder of small files, each under its own name. */
interface Folder {
    fun names(): List<String>
    /** Null when there is no such file. */
    fun read(name: String): ByteArray?
    /** All of it or nothing. */
    fun write(name: String, data: ByteArray)
    fun delete(name: String)
    fun deleteAll()
}

interface DeviceKeys {
    /** Opens values, after the person approved. */
    val sealing: DeviceKey
    /** Opens the sync files. Never asks. */
    val sync: DeviceKey
}

/**
 * Joins with a serial key and keeps what the owner shares up to date. The same steps as `Member.swift`.
 * Every call can wait for the network, except `state` and `shared`.
 */
class Member(private val place: Place, mailFolder: Folder, private val keys: DeviceKeys, private val line: (String) -> MemberLine) {
    sealed interface State {
        data object None : State
        /** The number appears once the owner's Mac proved that it made the serial key. */
        data class Joining(val number: String?) : State
        data object Joined : State
        data object CutOff : State
    }

    private class File(
        val device: String, val serial: String, val host: String, var pair: ByteArray? = null, var token: String? = null, var proof: ByteArray? = null,
        var ownerId: String? = null, var first: Owner? = null, var snapshot: JSONObject? = null,
    ) {
        fun json(): String = JSONObject().put("version", 1).put("device", device).put("serial", serial).put("host", host).apply {
            pair?.let { put("pair", it.base64()) }; token?.let { put("token", it) }; proof?.let { put("proof", it.base64()) }
            ownerId?.let { put("ownerId", it) }; first?.let { put("first", it.json()) }; snapshot?.let { put("snapshot", it) }
        }.toString()

        companion object {
            fun read(text: String) = JSONObject(text).run {
                fun text(name: String) = if (has(name)) getString(name) else null
                File(getString("device"), getString("serial"), getString("host"), text("pair")?.fromBase64(), text("token"), text("proof")?.fromBase64(),
                    text("ownerId"), optJSONObject("first")?.let(Owner::read), optJSONObject("snapshot"))
            }
        }
    }

    private var file: File? = place.load()?.let(File::read)
    private var pairing: Pairing? = null
    private var sentCard: ByteArray? = null
    private var number: String? = null
    /** The version of each file that was read, so an unchanged one isn't fetched again. */
    private var tags = mapOf<String, String>()
    private var wasCutOff = false
    private val copies = Copies(mailFolder) { keys.sync }

    /** What is shared with this device now. Null until the owner approved it. */
    @Volatile var shared: Shared? = file?.let { now -> now.snapshot?.let { Shared.read(it, now.device) } }
        private set
    @Volatile var state: State = State.None
        private set
    /** The mails of the sign-up inbox that are on this device, newest first. Empty until a sync read them. */
    val mails: List<Mail> get() = copies.mails

    init { show() }

    @Synchronized fun join(text: String) {
        val serial = Serial.read(text) ?: throw MemberProblem.BadSerial()
        if (file?.first != null) throw MemberProblem.Already()
        // A new id for each serial key, because a removed one stays blocked for good.
        // The same key gets the same id, so an answer that got lost can be asked for again.
        val next = File(file?.takeIf { it.serial == serial.id }?.device ?: UUID.randomUUID().toString(), serial.id, serial.host, serial.pair)
        pairing = null; sentCard = null; number = null
        set(next)
        try {
            val answer = line(serial.host).redeem(serial.access, next.device)
            next.token = answer.token; next.ownerId = answer.owner; next.proof = answer.proof
            set(next)
        } catch (problem: MemberProblem.Refused) { forget(); throw problem }
        sync()
    }

    /** Deletes everything that was shared with this device. The owner still sees it until they remove it. */
    @Synchronized fun leave() = forget()

    /** Reads the mails that are kept here, so they show before the network answers. */
    @Synchronized fun loadMails() { if (file?.ownerId != null) copies.load() }

    /** Fetches what is shared now. Deletes everything when the owner took the access away. */
    @Synchronized fun sync() {
        val now = file ?: return
        val owner = now.ownerId ?: return; val token = now.token ?: return
        val line = line(now.host)
        try {
            // Before the network, so the mails that are here show without it.
            copies.load()
            val knew = now.first != null
            if (!knew) {
                val approved = line.files(token).keys.any { it.endsWith("_${now.device}.passrat-sync") }
                pair(now, owner, line, token)
                // The Mac took its card away after approving, so its keys can't be checked any more.
                if (approved && now.first == null) { forget(); throw MemberProblem.TooEarly() }
            }
            if (now.first != null) fetch(now, line, token)
            // The Mac may be waiting for this device's next card, also after its own keys were checked.
            if (now.snapshot == null && knew) pair(now, owner, line, token)
        } catch (problem: MemberProblem.CutOff) { forget(); wasCutOff = true; throw problem } finally { show() }
    }

    private fun pair(now: File, ownerId: String, line: MemberLine, token: String) {
        val secret = now.pair ?: return; val proof = now.proof ?: return
        val mine = keys.sealing.publicKey; val mySync = keys.sync.publicKey
        val pairing = pairing ?: Pairing(now.device, "Device", mine, mySync, ownerId).also { pairing = it }
        // The Mac shows its card only while it waits for a device.
        val card = line.file("$ownerId.passrat-mac", token)?.let { runCatching { Card.read(it, now.device) }.getOrNull() }?.takeIf { it.id == ownerId }
        if (card != null) {
            val match = pairing.step(card)
            number = match?.number
            if (match != null) {
                val owner = Owner(ownerId, match.values.publicKey, match.values.syncKey)
                // Its keys can't change under the same serial key.
                if (!Crypto.same(proof, Serial.proof(secret, ownerId, owner.publicKey, match.values.syncKey)) || now.first?.isSame(owner) == false) { forget(); throw MemberProblem.WrongOwner() }
                if (now.first == null) { now.first = owner; set(now) }
            }
        }
        val next = pairing.card(Serial.proof(secret, now.device, mine, mySync))
        if (next.contentEquals(sentCard)) return
        line.put(next, token)
        sentCard = next
    }

    private fun fetch(now: File, line: MemberLine, token: String) {
        val first = now.first ?: return
        val seen = tags.toMutableMap(); val list = line.files(token)
        var newest: Pair<Shared, JSONObject>? = null; var tooNew = false
        // The other Macs of the owner are trusted because an accepted file lists them.
        for (owner in listOf(first) + shared?.owners.orEmpty().filter { it.id != first.id }) {
            val name = "${owner.id}_${now.device}.passrat-sync"
            val tag = list[name]?.tag ?: continue
            if (tags[name] == tag) continue
            val json = unlock(line.file(name, token) ?: continue, owner, now.device) ?: continue
            val read = try { Shared.read(json, now.device) } catch (_: MemberProblem.TooNew) { tooNew = true; null } catch (_: Exception) { null } ?: continue
            seen[name] = tag
            if (read.at > (newest?.first?.at ?: Double.NEGATIVE_INFINITY)) newest = read to json
        }
        // A whole snapshot. One that is older than what is here can hold a value that was replaced.
        if (newest != null && newest.first.at >= (shared?.at ?: Double.NEGATIVE_INFINITY)) {
            now.snapshot = newest.second
            now.pair = null; now.proof = null
            pairing = null; number = null
            set(now)
            shared = newest.first
        }
        // After saving, so a failed one is fetched again.
        tags = seen
        copies.fetch(now.device, list) { line.file(it, token) }
        if (tooNew) throw MemberProblem.TooNew()
    }

    /** Null when it wasn't made by that Mac for this device. */
    private fun unlock(data: ByteArray, owner: Owner, device: String): JSONObject? {
        val theirs = owner.syncKey?.let(P256::read) ?: return null
        if (data.size < 28) return null
        val key = Crypto.hkdf(keys.sync.agree(theirs), "passrat-sharing-v2")
        return runCatching { JSONObject(String(Crypto.openGcm(key, data.copyOf(12), data.copyOfRange(12, data.size), "${owner.id}>$device".toByteArray()))) }.getOrNull()
    }

    /** Opens one value. The person has to approve right before this. */
    fun open(item: Item): String = String(Hpke.open(keys.sealing, item.seal.encapsulatedKey, item.seal.ciphertext, item.binding))

    private fun set(next: File) { place.save(next.json()); file = next; wasCutOff = false; show() }

    private fun forget() {
        place.delete(); copies.forget()
        file = null; shared = null; pairing = null; sentCard = null; number = null; tags = emptyMap()
        show()
    }

    private fun show() {
        val now = file
        state = if (now?.snapshot != null) State.Joined else if (now?.ownerId != null) State.Joining(number) else if (wasCutOff) State.CutOff else State.None
    }
}

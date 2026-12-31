package com.thexssrat.passrat.core

import org.json.JSONArray
import org.json.JSONObject

/** One mail of the sign-up inbox. Everything in it was written by whoever sent it. */
data class Mail(
    val id: String,
    /** Unix seconds. */
    val at: Double,
    val from: String, val to: String, val subject: String, val text: String,
    /** The real addresses of the links, and only the names of the attachments. */
    val links: List<String>, val attachments: List<String>,
) {
    companion object {
        /**
         * The box is the sender's one-time public key (65 bytes) and what AES-GCM made: 12 bytes to start with, the text and a tag of 16.
         * Null when it isn't the mail with this id for this key.
         */
        fun open(box: ByteArray, id: String, key: DeviceKey): Mail? {
            if (box.size < 65 + 12 + 16) return null
            val sender = box.copyOf(65); val theirs = P256.read(sender) ?: return null
            val secret = Crypto.hkdf(key.agree(theirs), "passrat-mail-v1".toByteArray() + sender + key.publicKey)
            return runCatching {
                val plain = Crypto.openGcm(secret, box.copyOfRange(65, 77), box.copyOfRange(77, box.size), "passrat-mail-v1 $id".toByteArray())
                JSONObject(String(plain)).run {
                    fun texts(name: String) = getJSONArray(name).let { list -> (0 until list.length()).map(list::getString) }
                    Mail(id, getDouble("at"), getString("from"), getString("to"), getString("subject"), getString("text"), texts("links"), texts("attachments"))
                }
            }.getOrNull()
        }
    }
}

/**
 * This device's copies of the mails: the newest 100 by their own date. Each box is a file of its own, kept as it was fetched,
 * and opened only in memory. Only what was opened stays in memory, not the boxes.
 */
internal class Copies(private val folder: Folder, private val key: () -> DeviceKey) {
    // All three go by the name of the file.
    private val opened = mutableMapOf<String, Mail>()
    /** Never fetched again: what didn't open or is too large. */
    private val bad = mutableSetOf<String>()
    /** Older than the newest 100. Not fetched again while there are 100. */
    private val pushed = mutableSetOf<String>()
    private var loaded = false

    /** Newest first. */
    @Volatile var mails = listOf<Mail>()
        private set

    /** Reads what was kept, once. Needs no network. */
    fun load() {
        if (loaded) return
        // It is only a copy of what is in the bucket, so no file here may stop a sync.
        for (name in runCatching { folder.names() }.getOrDefault(emptyList())) {
            if (name == SKIPPED) continue
            val box = if (NAME.matches(name)) runCatching { folder.read(name) }.getOrNull() else null
            // Outside runCatching, so a problem with the key never looks like a box that doesn't open.
            val mail = box?.let { Mail.open(it, id(name), key()) }
            if (mail != null) opened[name] = mail else { if (box != null) bad += name; drop(name) }
        }
        runCatching {
            val all = JSONObject(String(folder.read(SKIPPED)!!))
            fun texts(of: String) = all.getJSONArray(of).let { list -> (0 until list.length()).map(list::getString) }
            bad += texts("bad"); pushed += texts("pushed")
        }
        trim()
        loaded = true
        show()
    }

    /** `list` is every file this device may fetch now. */
    fun fetch(device: String, list: Map<String, MemberLine.Listed>, file: (String) -> ByteArray?) {
        val there = list.keys.filter { NAME.matches(it) && it.endsWith("-$device.bin") }.toSet()
        val before = bad.toSet() to pushed.toSet()
        var stopped: Throwable? = null
        try {
            // Gone from the bucket: deleted on the Mac, or older than 30 days.
            for (name in opened.keys - there) { opened.remove(name); drop(name) }
            bad.retainAll(there); pushed.retainAll(there)
            // Fewer than it shows, so what was pushed out has room again.
            if (opened.size < MOST) pushed.clear()
            var asked = 0
            // Newest upload first. Without times, as from an older Worker, the names decide.
            for (name in there.filter { it !in opened && it !in bad && it !in pushed }.sortedWith(compareByDescending<String> { list.getValue(it).at }.thenBy { it })) {
                if (asked == AT_ONCE) break
                // A mail is dated before it is uploaded, so one uploaded before the oldest of 100 can't be among them.
                val at = list.getValue(name).at
                if (at > 0 && opened.size == MOST && at < opened.values.minOf { it.at }) continue
                asked++
                val box = file(name) ?: continue
                val mail = if (box.size > LARGEST) null else Mail.open(box, id(name), key())
                if (mail == null) bad += name else { folder.write(name, box); opened[name] = mail; trim() }
            }
        } catch (problem: Throwable) {
            stopped = problem
            throw problem
        } finally {
            // Also when the connection broke halfway.
            show()
            if (before != bad to pushed) {
                try { save() } catch (problem: Exception) { stopped?.addSuppressed(problem) ?: throw problem }
            }
        }
    }

    fun forget() {
        folder.deleteAll()
        opened.clear(); bad.clear(); pushed.clear(); loaded = false
        show()
    }

    private fun id(name: String) = name.substring(5, 37)

    private fun newest() = opened.keys.sortedWith(compareByDescending<String> { opened.getValue(it).at }.thenByDescending { it })

    private fun trim() { for (name in newest().drop(MOST)) { opened.remove(name); pushed += name; drop(name) } }

    /** A file that stays is looked at again after a restart. */
    private fun drop(name: String) { runCatching { folder.delete(name) } }

    private fun show() { mails = newest().map(opened::getValue) }

    private fun save() = folder.write(SKIPPED, JSONObject().put("bad", JSONArray(bad)).put("pushed", JSONArray(pushed)).toString().toByteArray())

    private companion object {
        const val AT_ONCE = 20; const val MOST = 100; const val LARGEST = 300_000; const val SKIPPED = "skipped.json"
        val NAME = Regex("mail-[0-9a-f]{32}-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.bin")
    }
}

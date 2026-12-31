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

/** This device's copies of the mails. The boxes are kept as they were fetched, and opened only in memory. */
internal class Copies(private val place: Place, private val key: () -> DeviceKey) {
    // All three go by the name of the file.
    private val boxes = mutableMapOf<String, ByteArray>()
    private val opened = mutableMapOf<String, Mail>()
    /** Not fetched again: what didn't open, and what is older than the newest 100. */
    private val skipped = mutableSetOf<String>()
    private var loaded = false

    /** Newest first. */
    @Volatile var mails = listOf<Mail>()
        private set

    /** Reads what was kept, once. Needs no network. */
    fun load() {
        if (loaded) return
        // It is only a copy of what is in the bucket, so what can't be read is fetched again.
        val stored = runCatching {
            place.load()?.let { text ->
                val all = JSONObject(text); val kept = all.getJSONObject("mails"); val not = all.getJSONArray("skipped")
                kept.keys().asSequence().associateWith { kept.getString(it).fromBase64() } to (0 until not.length()).map(not::getString)
            }
        }.getOrNull()
        stored?.let { (kept, not) ->
            skipped += not
            for ((name, box) in kept) add(name, box)
        }
        loaded = true
        show()
    }

    /** `list` is every file this device may fetch now. */
    fun fetch(device: String, list: Set<String>, file: (String) -> ByteArray?) {
        val mine = Regex("mail-[0-9a-f]{32}-$device\\.bin")
        val there = list.filter(mine::matches).toSet()
        val before = boxes.keys.toSet() to skipped.toSet()
        // Gone from the bucket: deleted on the Mac, or older than 30 days.
        boxes.keys.retainAll(there); opened.keys.retainAll(there); skipped.retainAll(there)
        try {
            // The list has no dates and the ids are random, so which one is newest only shows after opening it.
            for (name in there.filter { it !in boxes && it !in skipped }.sorted().take(AT_ONCE)) file(name)?.let { add(name, it) }
        } finally {
            // Also when the connection broke halfway, so what arrived is kept.
            for (name in newest().drop(MOST)) { boxes.remove(name); opened.remove(name); skipped += name }
            if (before != boxes.keys to skipped) save()
            show()
        }
    }

    fun forget() {
        place.delete()
        boxes.clear(); opened.clear(); skipped.clear(); loaded = false
        show()
    }

    private fun add(name: String, box: ByteArray) {
        val mail = Mail.open(box, name.substring(5, 37), key())
        if (mail == null) skipped += name else { boxes[name] = box; opened[name] = mail }
    }

    private fun newest() = opened.keys.sortedWith(compareByDescending<String> { opened.getValue(it).at }.thenByDescending { it })

    private fun show() { mails = newest().map(opened::getValue) }

    private fun save() {
        val kept = JSONObject()
        for ((name, box) in boxes) kept.put(name, box.base64())
        place.save(JSONObject().put("mails", kept).put("skipped", JSONArray(skipped)).toString())
    }

    private companion object { const val AT_ONCE = 20; const val MOST = 100 }
}

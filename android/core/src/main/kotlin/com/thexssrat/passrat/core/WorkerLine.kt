package com.thexssrat.passrat.core

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import org.json.JSONException
import org.json.JSONObject

/** The real Worker. */
class WorkerLine(private val base: String, private val agent: String) : MemberLine {
    override fun redeem(access: ByteArray, device: String): MemberLine.Joined = read(send("POST", "redeem", null, JSONObject().put("access", access.base64()).put("device", device).toString().toByteArray())!!) {
        MemberLine.Joined(it.getString("token"), UUID.fromString(it.getString("owner")).toString(), it.getString("proof").fromBase64())
    }

    override fun files(token: String): Map<String, MemberLine.Listed> = read(send("GET", "files", token)!!) { answer ->
        val list = answer.getJSONArray("files")
        (0 until list.length()).associate { at -> list.getJSONObject(at).let { it.getString("name") to MemberLine.Listed(it.getString("tag"), it.optDouble("at", 0.0)) } }
    }

    override fun file(name: String, token: String) = send("GET", "files/$name", token, mayMiss = true)
    override fun put(card: ByteArray, token: String) { send("PUT", "card", token, card) }

    private fun <T> read(data: ByteArray, use: (JSONObject) -> T): T =
        try { use(JSONObject(String(data))) } catch (_: JSONException) { throw MemberProblem.Failed(200) } catch (_: IllegalArgumentException) { throw MemberProblem.Failed(200) }

    private fun send(method: String, path: String, token: String?, body: ByteArray? = null, mayMiss: Boolean = false): ByteArray? {
        val status: Int; val data: ByteArray
        try {
            val call = URL("$base/v1/$path").openConnection() as HttpURLConnection
            try {
                call.requestMethod = method
                // A redirect would send the token to another address.
                call.instanceFollowRedirects = false
                call.useCaches = false
                call.connectTimeout = 20_000; call.readTimeout = 20_000
                call.setRequestProperty("User-Agent", agent)
                token?.let { call.setRequestProperty("Authorization", "Bearer $it") }
                body?.let { call.doOutput = true; call.setFixedLengthStreamingMode(it.size); call.outputStream.use { out -> out.write(it) } }
                status = call.responseCode
                data = (if (status < 400) call.inputStream else call.errorStream)?.use { input ->
                    val out = ByteArrayOutputStream(); val part = ByteArray(16 * 1024)
                    while (true) { val count = input.read(part); if (count < 0) break; out.write(part, 0, count); if (out.size() > LIMIT) throw IOException("too large") }
                    out.toByteArray()
                } ?: ByteArray(0)
            } finally { call.disconnect() }
        } catch (_: IOException) { throw MemberProblem.Unreachable() }
        val code = if (status >= 400) runCatching { JSONObject(String(data)).getString("error") }.getOrNull() else null
        return when {
            status in 200..299 -> data
            status == 404 && code == "not_found" && mayMiss -> null
            // Only the Worker's own answer counts, because this one deletes everything here.
            status == 401 && code == "cut_off" -> throw MemberProblem.CutOff()
            status == 403 && code == "bad_serial" -> throw MemberProblem.Refused()
            status == 429 -> throw MemberProblem.SlowDown()
            else -> throw MemberProblem.Failed(status)
        }
    }

    private companion object { const val LIMIT = 32 * 1024 * 1024 }
}

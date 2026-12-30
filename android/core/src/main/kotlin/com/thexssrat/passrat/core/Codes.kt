package com.thexssrat.passrat.core

import java.nio.ByteBuffer
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import org.json.JSONException
import org.json.JSONObject

/** The code of one moment, how many seconds it still works, and the one after it. */
class Digits(val now: String, val seconds: Int, val next: String)

/** The key of one account from an authenticator app. It makes the digits that change every 30 seconds, without internet. */
class CodeKey private constructor(private val secret: ByteArray, private val algorithm: String, private val digits: Int, private val period: Int) {
    /** RFC 6238. [seconds] is the time since 1970. */
    private fun code(seconds: Long): String {
        val hash = Mac.getInstance("Hmac$algorithm").apply { init(SecretKeySpec(secret, "RAW")) }.doFinal(ByteBuffer.allocate(8).putLong(seconds / period).array())
        val number = ByteBuffer.wrap(hash).getInt(hash.last().toInt() and 15) and Int.MAX_VALUE
        return number.toString().padStart(digits, '0').takeLast(digits)
    }

    fun at(milliseconds: Long): Digits {
        val seconds = maxOf(0, milliseconds / 1000)
        return Digits(code(seconds), period - (seconds % period).toInt(), code(seconds + period))
    }

    companion object {
        private val ALGORITHMS = setOf("SHA1", "SHA256", "SHA512")

        /** Reads what the Mac sealed. The same limits as there. */
        fun read(text: String): CodeKey {
            val key = try {
                JSONObject(text).run { CodeKey(getString("secret").fromBase64(), getString("algorithm"), getInt("digits"), getInt("period")) }
            } catch (_: JSONException) { throw MemberProblem.BadCode() } catch (_: IllegalArgumentException) { throw MemberProblem.BadCode() }
            if (key.secret.size !in 1..256 || key.algorithm !in ALGORITHMS || key.digits !in 6..8 || key.period !in 10..300) throw MemberProblem.BadCode()
            return key
        }
    }
}

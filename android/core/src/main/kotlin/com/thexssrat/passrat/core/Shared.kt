package com.thexssrat.passrat.core

import java.text.BreakIterator
import org.json.JSONArray
import org.json.JSONObject

/** One value that only this device's key opens. */
class Seal(val encapsulatedKey: ByteArray, val ciphertext: ByteArray)

/** Something secret. Nothing in it is the secret itself. */
interface Item { val id: String; val savedOn: String; val savedAt: Double; val seal: Seal; val binding: ByteArray }

private fun bind(vararg parts: String) = Crypto.parts(*parts.map { it.toByteArray() }.toTypedArray())

class Login(override val id: String, val site: String, val username: String, override val savedOn: String, override val savedAt: Double, override val seal: Seal) : Item {
    override val binding get() = bind(id, site, username)
    val hasSite get() = !site.startsWith("name:")
    /** The site, or the name of a login that has no website. */
    val title get() = if (hasSite) site.removePrefix("https://") else site.drop(5)
    val isValid get() = Rules.isPlace(site) && Rules.isShowable(username) && Rules.isShowable(savedOn)
}

class Secret(override val id: String, val project: String, val environment: String, val name: String, override val savedOn: String, override val savedAt: Double, override val seal: Seal) : Item {
    override val binding get() = bind("secret", id, project, environment, name)
    val isValid get() = Rules.SECRET.matches(name) && Rules.ENVIRONMENT.matches(environment) && Rules.isShowable(savedOn) && Rules.isShowable(project)
}

/** An account from an authenticator app. What is sealed is the key that makes its codes, see [CodeKey]. */
class Code(override val id: String, val issuer: String, val account: String, override val savedOn: String, override val savedAt: Double, override val seal: Seal) : Item {
    override val binding get() = bind(id, "code", issuer, account)
    val title get() = issuer.ifEmpty { account }
    /** Empty when the title already says it. */
    val detail get() = if (issuer.isEmpty()) "" else account
    val isValid get() = title.isNotEmpty() && Rules.isShowable(issuer) && Rules.isShowable(account) && Rules.isShowable(savedOn)
}

class Project(val id: String, val name: String, val environments: List<String>) {
    val isValid get() = Rules.isName(name) && environments.size <= 50 && environments.all(Rules.ENVIRONMENT::matches)
}

class Owner(val id: String, val publicKey: ByteArray, val syncKey: ByteArray?) {
    fun json(): JSONObject = JSONObject().put("id", id).put("publicKey", publicKey.base64()).apply { syncKey?.let { put("syncKey", it.base64()) } }
    fun isSame(other: Owner) = id == other.id && publicKey.contentEquals(other.publicKey) && syncKey.contentEquals(other.syncKey)

    companion object {
        fun read(json: JSONObject) = Owner(json.getString("id"), json.getString("publicKey").fromBase64(), if (json.has("syncKey")) json.getString("syncKey").fromBase64() else null)
    }
}

/** Everything that is shared with this device, as it was in one file. It replaces the one before it. */
class Shared(val at: Double, val owners: List<Owner>, val logins: List<Login>, val projects: List<Project>, val secrets: List<Secret>, val codes: List<Code>) {
    /** Two Macs saved different passwords for the same login. */
    fun hasTwo(login: Login) = logins.count { it.site == login.site && it.username == login.username } > 1
    fun hasTwo(secret: Secret) = secrets.count { it.project == secret.project && it.environment == secret.environment && it.name == secret.name } > 1

    companion object {
        /** Null when it isn't for a device that joined. Items that make no sense or can't be opened here are left out. */
        fun read(json: JSONObject, device: String): Shared? {
            if (json.optString("kind") != "member") return null
            if (json.optInt("format", Int.MAX_VALUE) > 1) throw MemberProblem.TooNew()
            fun <T : Any> all(name: String, read: (JSONObject) -> T?): List<T> {
                val list = json.optJSONArray(name) ?: JSONArray()
                return (0 until list.length()).mapNotNull { read(list.getJSONObject(it)) }
            }
            fun seal(item: JSONObject) = item.getJSONObject("seals").optJSONObject(device)?.let { Seal(it.getString("encapsulatedKey").fromBase64(), it.getString("ciphertext").fromBase64()) }
            return Shared(
                json.getDouble("at"), all("owners", Owner::read),
                all("logins") { item -> seal(item)?.let { Login(item.getString("id"), item.getString("site"), item.getString("username"), item.getString("savedOn"), item.getDouble("savedAt"), it) } }
                    .filter { it.isValid }.distinctBy { it.id }.sortedWith(compareBy({ it.title.lowercase() }, { it.username }, { it.savedAt }, { it.id })),
                all("projects") { item ->
                    val names = item.getJSONArray("environments")
                    Project(item.getString("id"), item.getString("name"), (0 until names.length()).map(names::getString))
                }.filter { it.isValid }.distinctBy { it.id }.sortedWith(compareBy({ it.name.lowercase() }, { it.id })),
                all("secrets") { item ->
                    seal(item)?.let { Secret(item.getString("id"), item.getString("project"), item.getString("environment"), item.getString("name"), item.getString("savedOn"), item.getDouble("savedAt"), it) }
                }.filter { it.isValid }.distinctBy { it.id }.sortedWith(compareBy({ it.environment }, { it.name }, { it.savedAt }, { it.id })),
                all("codes") { item -> seal(item)?.let { Code(item.getString("id"), item.getString("issuer"), item.getString("account"), item.getString("savedOn"), item.getDouble("savedAt"), it) } }
                    .filter { it.isValid }.distinctBy { it.id }.sortedWith(compareBy({ it.title.lowercase() }, { it.account }, { it.savedAt }, { it.id })),
            )
        }
    }
}

/** The same rules as on the Mac for what may be shown. */
internal object Rules {
    val SECRET = Regex("[A-Za-z_][A-Za-z0-9_.-]{0,127}")
    val ENVIRONMENT = Regex("[A-Za-z0-9_.-]{1,40}")
    private val ADDRESS = Regex("(https?)://([a-z0-9.-]*[a-z0-9-])(?::([1-9][0-9]{0,4}))?")

    private fun length(text: String): Int {
        val letters = BreakIterator.getCharacterInstance().apply { setText(text) }
        var count = 0
        while (letters.next() != BreakIterator.DONE) count++
        return count
    }

    /** No hidden characters, which could make one name look like another. Emoji this phone doesn't know yet are fine. */
    fun isShowable(text: String) = length(text) <= 200 && text.codePoints().allMatch {
        when (Character.getType(it).toByte()) {
            Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.SURROGATE, Character.PRIVATE_USE -> false
            else -> true
        }
    }

    fun isName(text: String) = text.isNotEmpty() && length(text) <= 60 && isShowable(text) && text == text.trim()

    /** An exact address, or `name:` and the name of a login without a website. */
    fun isPlace(site: String): Boolean {
        if (site.startsWith("name:")) return isName(site.drop(5)) && '/' !in site
        val (scheme, host, port) = ADDRESS.matchEntire(site)?.destructured ?: return false
        val local = host == "localhost" || host == "127.0.0.1" || host.endsWith(".localhost")
        if (scheme == "http" && !local) return false
        return port.isEmpty() || (port.toInt() <= 65535 && port != if (scheme == "https") "443" else "80")
    }
}

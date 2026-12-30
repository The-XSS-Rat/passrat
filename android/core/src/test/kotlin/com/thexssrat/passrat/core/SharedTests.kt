package com.thexssrat.passrat.core

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val DEVICE = "11111111-1111-4111-8111-111111111111"

/** A seal for one device, with made-up bytes. Shared never opens it. */
private fun seal(device: String = DEVICE) = JSONObject().put(device, JSONObject().put("encapsulatedKey", ByteArray(65) { 4 }.base64()).put("ciphertext", "AAAA"))

private fun login(id: String, site: String = "https://one.example", user: String = "rat", savedOn: String = "Mac", savedAt: Double = 1.0, seals: JSONObject = seal()) =
    JSONObject().put("id", id).put("site", site).put("username", user).put("savedOn", savedOn).put("savedAt", savedAt).put("seals", seals)

private fun secret(id: String, project: String = "p", env: String = "prod", name: String = "API_KEY", savedOn: String = "Mac", savedAt: Double = 1.0, seals: JSONObject = seal()) =
    JSONObject().put("id", id).put("project", project).put("environment", env).put("name", name).put("savedOn", savedOn).put("savedAt", savedAt).put("seals", seals)

private fun code(id: String, issuer: String = "Shop", account: String = "rat", savedOn: String = "Mac", savedAt: Double = 1.0, seals: JSONObject = seal()) =
    JSONObject().put("id", id).put("issuer", issuer).put("account", account).put("savedOn", savedOn).put("savedAt", savedAt).put("seals", seals)

private fun project(id: String, name: String = "Site", envs: List<String> = listOf("prod")) = JSONObject().put("id", id).put("name", name).put("environments", JSONArray(envs))

private fun file(
    at: Double = 5.0, format: Int = 1, owners: List<JSONObject> = emptyList(), logins: List<JSONObject> = emptyList(),
    projects: List<JSONObject> = emptyList(), secrets: List<JSONObject> = emptyList(),
) = JSONObject().put("kind", "member").put("format", format).put("at", at).put("owners", JSONArray(owners))
    .put("logins", JSONArray(logins)).put("projects", JSONArray(projects)).put("secrets", JSONArray(secrets))

class SharedTests {
    @Test fun onlyMemberFilesOfAKnownFormatAreRead() {
        assertNull(Shared.read(JSONObject().put("kind", "mac"), DEVICE))
        assertNull(Shared.read(JSONObject(), DEVICE))
        assertThrows(MemberProblem.TooNew::class.java) { Shared.read(file(format = 2), DEVICE) }
        // A file with no format number is treated as too new.
        assertThrows(MemberProblem.TooNew::class.java) { Shared.read(file().also { it.remove("format") }, DEVICE) }
        assertEquals(7.0, Shared.read(file(at = 7.0), DEVICE)!!.at, 0.0)
    }

    @Test fun keepsOnlyWhatThisDeviceCanOpen() {
        val read = Shared.read(file(
            logins = listOf(login("mine"), login("theirs", seals = seal("other"))),
            secrets = listOf(secret("mine"), secret("theirs", seals = seal("other"))),
        ), DEVICE)!!
        assertEquals(listOf("mine"), read.logins.map { it.id })
        assertEquals(listOf("mine"), read.secrets.map { it.id })
    }

    @Test fun leavesOutItemsThatMakeNoSense() {
        val read = Shared.read(file(
            logins = listOf(
                login("ok"), login("badSite", site = "http://example.com"), login("noSite", site = "name:"),
                login("badUser", user = "a\u202Eb"), login("longSaved", savedOn = "x".repeat(201)),
            ),
            projects = listOf(
                project("ok"), project("noName", name = ""), project("tooMany", envs = List(51) { "e$it" }),
                project("badEnv", envs = listOf("a/b")), project("spaced", name = " Site"),
            ),
            secrets = listOf(
                secret("ok"), secret("badName", name = "1bad"), secret("badEnv", env = "pro d"),
                secret("badSaved", savedOn = "x\u0001"), secret("badProject", project = "a\u0001"),
            ),
        ), DEVICE)!!
        assertEquals(listOf("ok"), read.logins.map { it.id })
        assertEquals(listOf("ok"), read.projects.map { it.id })
        assertEquals(listOf("ok"), read.secrets.map { it.id })
    }

    @Test fun keepsOneCopyOfEachId() {
        val read = Shared.read(file(
            logins = listOf(login("same", savedAt = 1.0), login("same", savedAt = 2.0)),
            projects = listOf(project("p"), project("p", name = "Other")),
            secrets = listOf(secret("s", savedAt = 1.0), secret("s", savedAt = 2.0)),
        ), DEVICE)!!
        assertEquals(listOf(1.0), read.logins.map { it.savedAt })
        assertEquals(listOf("Site"), read.projects.map { it.name })
        assertEquals(listOf(1.0), read.secrets.map { it.savedAt })
    }

    @Test fun sortsEachListTheSameWayEveryTime() {
        val read = Shared.read(file(
            // Title without case first, then the username, then the time, then the id.
            logins = listOf(
                login("2", site = "https://b.example", user = "z", savedAt = 1.0),
                login("3", site = "https://a.example", user = "y", savedAt = 2.0),
                login("1", site = "name:A.example", user = "y", savedAt = 1.0),
                login("0", site = "https://a.example", user = "y", savedAt = 1.0),
                login("4", site = "https://a.example", user = "x", savedAt = 9.0),
            ),
            projects = listOf(project("3", "beta"), project("2", "Alpha"), project("1", "alpha")),
            secrets = listOf(
                secret("a", env = "prod", name = "B", savedAt = 1.0), secret("b", env = "dev", name = "Z", savedAt = 1.0),
                secret("c", env = "dev", name = "A", savedAt = 2.0), secret("e", env = "dev", name = "A", savedAt = 1.0),
                secret("d", env = "dev", name = "A", savedAt = 1.0),
            ),
        ), DEVICE)!!
        assertEquals(listOf("4", "0", "1", "3", "2"), read.logins.map { it.id })
        assertEquals(listOf("1", "2", "3"), read.projects.map { it.id })
        assertEquals(listOf("d", "e", "c", "b", "a"), read.secrets.map { it.id })
    }

    @Test fun readsSignInCodes() {
        assertEquals(emptyList<Code>(), Shared.read(file(), DEVICE)!!.codes) // a Mac that shares none leaves them out
        val read = Shared.read(file().put("codes", JSONArray(listOf(
            code("late", savedAt = 2.0), code("b", savedAt = 1.0), code("a", savedAt = 1.0), code("a", issuer = "Twice"), code("other", account = "cat"), code("bank", issuer = "bank"), code("bare", issuer = "", account = "Alone"),
            code("theirs", seals = seal("other")), code("empty", issuer = "", account = ""), code("hidden", issuer = "a\u202Eb"), code("hidden2", account = "a\u0001"), code("saved", savedOn = "x\u0001"),
        ))), DEVICE)!!.codes
        assertEquals(listOf("bare", "bank", "other", "a", "b", "late"), read.map { it.id })
        assertEquals("Alone", read[0].title); assertEquals("", read[0].detail)
        assertEquals("bank", read[1].title); assertEquals("rat", read[1].detail)
        assertArrayEquals(Crypto.parts("bank".toByteArray(), "code".toByteArray(), "bank".toByteArray(), "rat".toByteArray()), read[1].binding)
    }

    @Test fun readsOwnersWithOrWithoutTheirSyncKey() {
        val withSync = Owner("a", ByteArray(65) { 4 }, ByteArray(65) { 5 })
        val without = Owner("b", ByteArray(65) { 6 }, null)
        val read = Shared.read(file(owners = listOf(withSync.json(), without.json())), DEVICE)!!
        assertEquals(listOf("a", "b"), read.owners.map { it.id })
        assertTrue(read.owners[0].isSame(withSync))
        assertNull(read.owners[1].syncKey)
        assertTrue(read.owners[1].isSame(without))
    }

    @Test fun hasTwoSpotsTheSameLoginOrSecretFromTwoMacs() {
        val read = Shared.read(file(
            logins = listOf(
                login("a", site = "https://x.example", user = "u"), login("b", site = "https://x.example", user = "u"),
                login("c", site = "https://x.example", user = "v"), login("d", site = "https://y.example", user = "u"),
            ),
            secrets = listOf(secret("s"), secret("t"), secret("u", name = "OTHER"), secret("v", project = "q"), secret("w", env = "dev")),
        ), DEVICE)!!
        assertTrue(read.hasTwo(read.logins.first { it.id == "a" }))
        assertFalse(read.hasTwo(read.logins.first { it.id == "c" }))
        assertFalse(read.hasTwo(read.logins.first { it.id == "d" }))
        assertTrue(read.hasTwo(read.secrets.first { it.id == "s" }))
        assertFalse(read.hasTwo(read.secrets.first { it.id == "u" }))
        assertFalse(read.hasTwo(read.secrets.first { it.id == "v" }))
        assertFalse(read.hasTwo(read.secrets.first { it.id == "w" }))
    }

    @Test fun loginTitleBindingAndValidity() {
        val none = Seal(ByteArray(0), ByteArray(0))
        val web = Login("1", "https://vault.example", "rat", "Mac", 1.0, none)
        assertTrue(web.hasSite); assertEquals("vault.example", web.title); assertTrue(web.isValid)
        assertArrayEquals(Crypto.parts("1".toByteArray(), "https://vault.example".toByteArray(), "rat".toByteArray()), web.binding)
        val named = Login("2", "name:Home Wi-Fi", "rat", "Mac", 1.0, none)
        assertFalse(named.hasSite); assertEquals("Home Wi-Fi", named.title); assertTrue(named.isValid)
        assertFalse(Login("3", "http://vault.example", "rat", "Mac", 1.0, none).isValid)
        assertFalse(Login("4", "https://vault.example", "a\u0007", "Mac", 1.0, none).isValid)
        assertFalse(Login("5", "https://vault.example", "rat", "x".repeat(201), 1.0, none).isValid)
    }

    @Test fun secretBindingAndValidity() {
        val none = Seal(ByteArray(0), ByteArray(0))
        val good = Secret("1", "proj", "prod", "API_KEY", "Mac", 1.0, none)
        assertArrayEquals(Crypto.parts("secret".toByteArray(), "1".toByteArray(), "proj".toByteArray(), "prod".toByteArray(), "API_KEY".toByteArray()), good.binding)
        assertTrue(good.isValid)
        assertFalse(Secret("1", "proj", "prod", "1BAD", "Mac", 1.0, none).isValid)
        assertFalse(Secret("1", "proj", "", "API_KEY", "Mac", 1.0, none).isValid)
        assertFalse(Secret("1", "proj", "prod", "API_KEY", "x\u0001", 1.0, none).isValid)
        assertFalse(Secret("1", "a\u0001", "prod", "API_KEY", "Mac", 1.0, none).isValid)
    }

    @Test fun projectValidity() {
        assertTrue(Project("1", "Site", listOf("prod")).isValid)
        assertTrue(Project("1", "Site", List(50) { "e$it" }).isValid)
        assertFalse(Project("1", "Site", List(51) { "e$it" }).isValid)
        assertFalse(Project("1", "", listOf("prod")).isValid)
        assertFalse(Project("1", "Site", listOf("a/b")).isValid)
    }

    @Test fun ownerKeysRoundTripAndSameMeansAllThree() {
        val owner = Owner("a", ByteArray(65) { 4 }, ByteArray(65) { 5 })
        assertTrue(Owner.read(owner.json()).isSame(owner))
        assertFalse(Owner("b", ByteArray(65) { 4 }, ByteArray(65) { 5 }).isSame(owner))
        assertFalse(Owner("a", ByteArray(65) { 6 }, ByteArray(65) { 5 }).isSame(owner))
        assertFalse(Owner("a", ByteArray(65) { 4 }, ByteArray(65) { 6 }).isSame(owner))
        val bare = Owner("a", ByteArray(65) { 4 }, null)
        assertFalse(bare.json().has("syncKey"))
        assertNull(Owner.read(bare.json()).syncKey)
        assertTrue(Owner.read(bare.json()).isSame(bare))
        assertFalse(bare.isSame(owner))
        assertFalse(owner.isSame(bare))
    }

    @Test fun rulesForWhereAnItemIsFrom() {
        for (good in listOf("https://example.com", "https://a-b.example.com:8443", "https://example.com:80", "http://localhost", "http://localhost:3000", "http://127.0.0.1:8080", "http://app.localhost", "https://localhost", "name:Home Wi-Fi", "name:🐀", "name:" + "x".repeat(60))) assertTrue(good, Rules.isPlace(good))
        for (bad in listOf("", "https://", "http://example.com", "https://example.com/", "https://example.com:443", "http://example.com:80", "http://localhost:80", "https://example.com:0", "https://example.com:99999", "https://example.com.", "https://me@example.com", "https://Example.com", "https://ex_ample.com", "ftp://example.com", "name:", "name:a/b", "name: a", "name:" + "x".repeat(61), "javascript:x", "https://e\u0430.com")) assertFalse(bad, Rules.isPlace(bad))
        assertTrue(Rules.isName("x".repeat(60)))
        for (bad in listOf("", " x", "x ", "x".repeat(61), "a\u202Eb")) assertFalse(bad, Rules.isName(bad))
    }

    @Test fun hiddenCharactersAreNotShown() {
        for (hidden in listOf("a\u0001b", "a\u200Bb", "a\u202Eb", "a\nb", "a\u2028b", "a\u2029b", "a\uD800b", "a\uE000b", "a".repeat(201))) assertFalse(hidden, Rules.isShowable(hidden))
        assertTrue(Rules.isShowable("José 👍"))
        assertTrue(Rules.isShowable("🐀"))
        assertTrue(Rules.isShowable("a".repeat(200)))
    }
}

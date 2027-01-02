package com.thexssrat.passrat.core

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val AGENT = "PassRat test client"
private const val DEVICE_ID = "11111111-1111-4111-8111-111111111111"
private const val OWNER_ID = "80000000-0000-4000-8000-000000000001"

private class Request(val method: String, val path: String, val authorization: String?, val agent: String?, val body: ByteArray)

/** A server on 127.0.0.1 that records each request and answers with what the test sets. */
private class Site : AutoCloseable {
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
    val requests = mutableListOf<Request>()
    var answer: (HttpExchange) -> Unit = { it.reply(204) }
    val base get() = "http://127.0.0.1:${server.address.port}"
    val line get() = WorkerLine(base, AGENT)

    init {
        server.createContext("/") { exchange ->
            requests += Request(exchange.requestMethod, exchange.requestURI.path, exchange.requestHeaders.getFirst("Authorization"),
                exchange.requestHeaders.getFirst("User-Agent"), exchange.requestBody.readBytes())
            answer(exchange)
        }
        server.start()
    }

    override fun close() = server.stop(0)
}

private fun HttpExchange.reply(status: Int, body: String = "", location: String? = null) {
    val data = body.toByteArray()
    location?.let { responseHeaders.add("Location", it) }
    sendResponseHeaders(status, if (data.isEmpty()) -1 else data.size.toLong())
    responseBody.use { if (data.isNotEmpty()) it.write(data) }
}

class WorkerLineTests {
    private fun failed(status: Int, block: () -> Unit) {
        val problem = assertThrows(MemberProblem.Failed::class.java, block)
        assertEquals("The PassRat Worker answered with error $status.", problem.message)
    }

    @Test fun redeemSendsTheAccessAndReadsTheOwner() {
        Site().use { site ->
            site.answer = { it.reply(200, JSONObject().put("token", "t1").put("owner", OWNER_ID).put("proof", ByteArray(32) { 5 }.base64()).toString()) }
            val joined = site.line.redeem(byteArrayOf(1, 2, 3), DEVICE_ID)
            assertEquals("t1", joined.token)
            assertEquals(OWNER_ID, joined.owner)
            assertArrayEquals(ByteArray(32) { 5 }, joined.proof)
            val sent = site.requests.single()
            assertEquals("POST", sent.method); assertEquals("/v1/redeem", sent.path)
            assertNull(sent.authorization); assertEquals(AGENT, sent.agent)
            val body = JSONObject(String(sent.body))
            assertArrayEquals(byteArrayOf(1, 2, 3), body.getString("access").fromBase64())
            assertEquals(DEVICE_ID, body.getString("device"))
        }
    }

    @Test fun redeemAnswerThatIsNotWhatWasAskedIsFailed200() {
        Site().use { site ->
            val answers = listOf(
                "",
                "{",
                JSONObject().put("owner", OWNER_ID).put("proof", "AAAA").toString(),
                JSONObject().put("token", "t").put("owner", "not-a-uuid").put("proof", "AAAA").toString(),
                JSONObject().put("token", "t").put("owner", OWNER_ID).put("proof", "!!").toString(),
            )
            for (answer in answers) {
                site.answer = { it.reply(200, answer) }
                failed(200) { site.line.redeem(byteArrayOf(1), DEVICE_ID) }
            }
        }
    }

    @Test fun errorsFromTheWorkerBecomeTheRightProblems() {
        Site().use { site ->
            site.answer = { it.reply(403, JSONObject().put("error", "bad_serial").toString()) }
            assertThrows(MemberProblem.Refused::class.java) { site.line.redeem(byteArrayOf(1), DEVICE_ID) }

            site.answer = { it.reply(403, JSONObject().put("error", "other").toString()) }
            failed(403) { site.line.redeem(byteArrayOf(1), DEVICE_ID) }

            site.answer = { it.reply(401, JSONObject().put("error", "cut_off").toString()) }
            assertThrows(MemberProblem.CutOff::class.java) { site.line.files("t") }

            site.answer = { it.reply(401, JSONObject().put("error", "expired").toString()) }
            failed(401) { site.line.files("t") }

            site.answer = { it.reply(429, JSONObject().put("error", "slow").toString()) }
            assertThrows(MemberProblem.SlowDown::class.java) { site.line.files("t") }

            site.answer = { it.reply(500, "<html>down</html>") }
            failed(500) { site.line.files("t") }

            site.answer = { it.reply(500) }
            failed(500) { site.line.put(byteArrayOf(1), "t") }
        }
    }

    @Test fun notFoundIsAMissingFileOnlyForFiles() {
        Site().use { site ->
            site.answer = { it.reply(404, JSONObject().put("error", "not_found").toString()) }
            assertNull(site.line.file("x_y.passrat-sync", "t"))
            failed(404) { site.line.files("t") }

            site.answer = { it.reply(404, JSONObject().put("error", "gone").toString()) }
            failed(404) { site.line.file("x_y.passrat-sync", "t") }
        }
    }

    @Test fun redirectsAreNotFollowedSoTheTokenStaysHere() {
        Site().use { site ->
            site.answer = { it.reply(302, location = "${site.base}/v1/elsewhere") }
            failed(302) { site.line.files("secret-token") }
            assertEquals(listOf("/v1/files"), site.requests.map { it.path })
        }
    }

    @Test fun filesListsNamesAndVersions() {
        Site().use { site ->
            site.answer = { it.reply(200, JSONObject().put("files", org.json.JSONArray(listOf(
                JSONObject().put("name", "a_b.passrat-sync").put("tag", "v1"),
                JSONObject().put("name", "pc").put("tag", "v2").put("at", 1700000000.25),
                JSONObject().put("name", "x").put("tag", "v3").put("at", 1700000001),
            ))).toString()) }
            assertEquals(mapOf("a_b.passrat-sync" to MemberLine.Listed("v1"), "pc" to MemberLine.Listed("v2", 1700000000.25), "x" to MemberLine.Listed("v3", 1700000001.0)), site.line.files("tok"))
            val sent = site.requests.single()
            assertEquals("GET", sent.method); assertEquals("Bearer tok", sent.authorization); assertEquals(0, sent.body.size)
            assertEquals(AGENT, sent.agent)

            site.answer = { it.reply(200, JSONObject().put("files", org.json.JSONArray()).toString()) }
            assertEquals(emptyMap<String, MemberLine.Listed>(), site.line.files("tok"))

            site.answer = { it.reply(200, JSONObject().put("other", 1).toString()) }
            failed(200) { site.line.files("tok") }
        }
    }

    @Test fun fileReadsOneNamedFileOrNothing() {
        Site().use { site ->
            site.answer = { it.reply(200, "bytes-here") }
            assertArrayEquals("bytes-here".toByteArray(), site.line.file("${OWNER_ID}_${DEVICE_ID}.passrat-sync", "tok"))
            assertEquals("/v1/files/${OWNER_ID}_${DEVICE_ID}.passrat-sync", site.requests.single().path)
            assertEquals("Bearer tok", site.requests.single().authorization)

            site.answer = { it.reply(200) }
            assertEquals(0, site.line.file("empty", "tok")!!.size)
        }
    }

    @Test fun putSendsTheCardToTheDeviceBucket() {
        Site().use { site ->
            site.answer = { it.reply(204) }
            site.line.put(byteArrayOf(9, 8, 7), "tok")
            val sent = site.requests.single()
            assertEquals("PUT", sent.method); assertEquals("/v1/card", sent.path)
            assertArrayEquals(byteArrayOf(9, 8, 7), sent.body)
            assertEquals("Bearer tok", sent.authorization)
        }
    }

    @Test fun aServerThatIsNotThereIsUnreachable() {
        val port = ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1")).use { it.localPort }
        assertThrows(MemberProblem.Unreachable::class.java) { WorkerLine("http://127.0.0.1:$port", AGENT).files("t") }
    }

    @Test fun anAnswerThatIsTooLargeIsUnreachable() {
        Site().use { site ->
            site.answer = { exchange ->
                exchange.sendResponseHeaders(200, 0)
                // More than the 32 MB the app will read.
                val chunk = ByteArray(1024 * 1024)
                try { exchange.responseBody.use { out -> repeat(34) { out.write(chunk) } } } catch (_: IOException) { }
            }
            assertThrows(MemberProblem.Unreachable::class.java) { site.line.file("big", "t") }
        }
    }
}

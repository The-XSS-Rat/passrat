package com.thexssrat.passrat.core

import org.junit.Assert.*
import org.junit.Test

private fun key(secret: String = "12345678901234567890", algorithm: String = "SHA1", digits: Int = 8, period: Int = 30) =
    """{"issuer":"Shop","account":"rat","secret":"${secret.toByteArray().base64()}","algorithm":"$algorithm","digits":$digits,"period":$period}"""

class CodesTests {
    /** The examples of RFC 6238, the same ones as in the Mac's tests. */
    @Test fun makesTheCodesOfTheStandard() {
        val long = "1234567890".repeat(7)
        for ((secret, algorithm, codes) in listOf(
            Triple(long.take(20), "SHA1", listOf("94287082", "07081804", "65353130")),
            Triple(long.take(32), "SHA256", listOf("46119246", "68084774", "77737706")),
            Triple(long.take(64), "SHA512", listOf("90693936", "25091201", "47863826")),
        )) assertEquals(codes, listOf(59L, 1111111109L, 20000000000L).map { CodeKey.read(key(secret, algorithm)).at(it * 1000).now })
        assertEquals("287082", CodeKey.read(key(digits = 6)).at(59_000).now)
        assertEquals("4287082", CodeKey.read(key(digits = 7)).at(59_999).now)
    }

    @Test fun saysHowLongItWorksAndWhatComesNext() {
        val made = CodeKey.read(key()); val last = made.at(59_000); val first = made.at(60_000)
        assertEquals(1, last.seconds); assertEquals(30, first.seconds); assertEquals(first.now, last.next); assertNotEquals(last.now, last.next)
        assertEquals(made.at(0).now, made.at(-5_000).now)
        assertEquals(1, CodeKey.read(key(period = 60)).at(59_000).seconds)
    }

    @Test fun refusesWhatIsNotAKey() {
        for (bad in listOf("", "[]", "{}", key(secret = ""), key(secret = "x".repeat(257)), key(algorithm = "MD5"), key(digits = 5), key(digits = 9), key(period = 9), key(period = 301), key().replace("\"secret\":\"", "\"secret\":\"!")))
            assertThrows(bad, MemberProblem.BadCode::class.java) { CodeKey.read(bad) }
        CodeKey.read(key(secret = "x".repeat(256), period = 300)); CodeKey.read(key(secret = "x", period = 10))
    }
}

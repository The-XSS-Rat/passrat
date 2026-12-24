package com.thexssrat.passrat

import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.thexssrat.passrat.core.P256
import java.io.File
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** On an emulator or phone with a screen lock. Makes new keys, so never run it on a phone that is in use. */
@RunWith(AndroidJUnit4::class)
class ChipTests {
    private val other = KeyPairGenerator.getInstance("EC").run { initialize(ECGenParameterSpec("secp256r1")); generateKeyPair().public as ECPublicKey }

    @Test fun refusesWithoutApproval() {
        val keys = ChipKeys().apply { renew() }
        Thread.sleep(11_000)
        val problem = assertThrows(Exception::class.java) { keys.sealing.agree(other) }
        assertTrue("$problem", generateSequence<Throwable>(problem) { it.cause }.any { it is UserNotAuthenticatedException })
        assertEquals("the sync key never asks", 32, keys.sync.agree(other).size)
        assertNotNull(P256.read(keys.sealing.publicKey))
        val key = KeyStore.getInstance("AndroidKeyStore").run { load(null); getKey("sealing", null) as PrivateKey }
        assertNull("can't be read out", key.encoded)
        val info = KeyFactory.getInstance("EC", "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java)
        assertTrue(info.isUserAuthenticationRequired)
        assertEquals(10, info.userAuthenticationValidityDurationSeconds)
        assertEquals(KeyProperties.PURPOSE_AGREE_KEY, info.purposes)
        println("security level ${info.securityLevel}")
        keys.delete()
    }

    @Test fun fileIsEncrypted() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext; val file = SealedFile(context)
        file.save("made-up text"); assertEquals("made-up text", SealedFile(context).load())
        val raw = File(context.noBackupFilesDir, "vault").readBytes()
        assertFalse(String(raw, Charsets.ISO_8859_1).contains("made-up"))
        raw[raw.size - 1] = (raw.last() + 1).toByte(); File(context.noBackupFilesDir, "vault").writeBytes(raw)
        assertThrows(Exception::class.java) { file.load() }
        file.delete(); assertNull(file.load())
    }

    /** What the camera would see, with a made-up serial key. */
    @Test fun readsQrCode() {
        val text = "PR1-000G4-0R40M-30E20-9185G-R38E1-WFD4A@vault.example.com"
        val code = com.google.zxing.qrcode.QRCodeWriter().encode(text, com.google.zxing.BarcodeFormat.QR_CODE, 300, 300)
        for (stride in listOf(640, 704)) {
            // A camera can leave out the padding of the last row.
            val grey = ByteArray(stride * 479 + 640) { 200.toByte() }
            for (y in 0 until 300) for (x in 0 until 300) grey[(y + 90) * stride + x + 170] = if (code[x, y]) 30 else 230.toByte()
            assertEquals(text, readCode(grey, stride, 640, 480))
        }
        assertNull(readCode(ByteArray(640 * 480), 640, 640, 480))
    }
}

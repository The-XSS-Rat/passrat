package com.thexssrat.passrat

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import com.thexssrat.passrat.core.DeviceKey
import com.thexssrat.passrat.core.DeviceKeys
import com.thexssrat.passrat.core.P256
import com.thexssrat.passrat.core.Place
import java.io.File
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

private const val STORE = "AndroidKeyStore"
private val chip: KeyStore get() = KeyStore.getInstance(STORE).apply { load(null) }

/** Keys made inside the phone's security chip. They can't leave this phone. */
class ChipKeys : DeviceKeys {
    /** The chip itself refuses this one unless the person approved in the last 10 seconds. */
    override val sealing: DeviceKey get() = ChipKey("sealing")
    override val sync: DeviceKey get() = ChipKey("sync")

    /** New ones for a new serial key, also because removing the screen lock ends the old ones. */
    fun renew() {
        make("sealing") { setUserAuthenticationRequired(true).setUserAuthenticationParameters(10, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL) }
        make("sync") { this }
    }

    fun delete() { for (name in listOf("sealing", "sync")) chip.deleteEntry(name) }

    private fun make(name: String, more: KeyGenParameterSpec.Builder.() -> KeyGenParameterSpec.Builder) {
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, STORE).run {
            initialize(KeyGenParameterSpec.Builder(name, KeyProperties.PURPOSE_AGREE_KEY).setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1")).more().build())
            generateKeyPair()
        }
    }

    private class ChipKey(private val name: String) : DeviceKey {
        override val publicKey: ByteArray get() = P256.write((chip.getCertificate(name) ?: throw KeyPermanentlyInvalidatedException()).publicKey as ECPublicKey)
        override fun agree(theirs: ECPublicKey): ByteArray = KeyAgreement.getInstance("ECDH", STORE).run {
            // Android can delete the key when the screen lock is turned off, instead of only refusing it.
            init(chip.getKey(name, null) as PrivateKey? ?: throw KeyPermanentlyInvalidatedException())
            doPhase(theirs, true)
            generateSecret()
        }
    }
}

/** A file encrypted with a key from the chip and left out of backups: "vault" with what is shared, "mail" with the mails. */
class SealedFile(context: Context, name: String = "vault") : Place {
    private val file = AtomicFile(File(context.noBackupFilesDir, name))

    private fun key(): SecretKey = chip.getKey("file", null) as SecretKey? ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE).run {
        init(KeyGenParameterSpec.Builder("file", KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT).setKeySize(256)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        generateKey()
    }

    override fun load(): String? {
        if (!file.baseFile.exists()) return null
        val data = file.readFully()
        return Cipher.getInstance("AES/GCM/NoPadding").run { init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data, 0, 12)); String(doFinal(data, 12, data.size - 12)) }
    }

    override fun save(text: String) {
        val data = Cipher.getInstance("AES/GCM/NoPadding").run { init(Cipher.ENCRYPT_MODE, key()); iv + doFinal(text.toByteArray()) }
        val out = file.startWrite()
        try { out.write(data); file.finishWrite(out) } catch (problem: Exception) { file.failWrite(out); throw problem }
    }

    override fun delete() = file.delete()
}

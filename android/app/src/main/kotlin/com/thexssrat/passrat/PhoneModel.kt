package com.thexssrat.passrat

import android.app.Activity
import android.app.Application
import android.app.KeyguardManager
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyPermanentlyInvalidatedException
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.thexssrat.passrat.core.Code
import com.thexssrat.passrat.core.CodeKey
import com.thexssrat.passrat.core.Digits
import com.thexssrat.passrat.core.Item
import com.thexssrat.passrat.core.Mail
import com.thexssrat.passrat.core.Member
import com.thexssrat.passrat.core.MemberProblem
import com.thexssrat.passrat.core.Shared
import com.thexssrat.passrat.core.WorkerLine
import java.util.concurrent.Executors
import kotlin.concurrent.thread

class PassRatApp : Application() {
    val model by lazy { PhoneModel(this) }
}

/**
 * The vault on this phone. It joins with a serial key made on a Mac and holds only what that Mac shares with it,
 * sealed to a key in this phone's own security chip. Nothing can be changed here.
 */
class PhoneModel(private val app: Application) {
    var state by mutableStateOf<Member.State>(Member.State.None); private set
    var shared by mutableStateOf<Shared?>(null); private set
    var mails by mutableStateOf<List<Mail>>(emptyList()); private set
    var unlocked by mutableStateOf(false); private set
    var busy by mutableStateOf(false); private set
    /** False without a PIN, pattern or password on the phone. The chip can't protect anything then. */
    var secure by mutableStateOf(true); private set
    /** Set when the vault can't be opened at all. */
    var broken by mutableStateOf(false); private set
    var note by mutableStateOf("")
    /** Why the last sync didn't work. */
    var problem by mutableStateOf<String?>(null); private set

    private val keys = ChipKeys()
    private var member: Member? = null
    private val queue = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var shouldAsk = true
    private var asking: CancellationSignal? = null
    private var visible = false
    private var ticks = 0

    init { open() }

    private fun open() {
        try {
            member = Member(SealedFile(app), MailFolder(app), keys) { WorkerLine(workerAddress(it), "PassRat-Android") }
            broken = false
        } catch (_: Exception) { member = null; broken = true }
        refresh()
    }

    private fun refresh() { state = member?.state ?: Member.State.None; shared = member?.shared; mails = member?.mails.orEmpty() }

    // Lock

    fun appeared(activity: Activity) {
        visible = true
        secure = app.getSystemService(KeyguardManager::class.java).isDeviceSecure
        // Asks by itself each time the app opens. Only once, because the app also comes back after a refused fingerprint.
        if (secure && shouldAsk && !unlocked && asking == null) { shouldAsk = false; unlock(activity) }
        sync()
    }

    /** On some phones the question for the PIN is a screen of its own, which hides the app for a moment. */
    fun disappeared() { visible = false; if (asking == null) lock() }

    private fun lock() { unlocked = false; shouldAsk = true; note = "" }

    fun unlock(activity: Activity) = approve(activity, "Open PassRat", {}) {
        unlocked = true
        // Someone who left while the phone was asking doesn't come back to an open vault.
        main.postDelayed({ if (!visible) lock() }, 3_000)
    }

    /** Asks for a fingerprint, face or the phone's PIN. The chip wants the same proof before it opens anything. */
    fun <T> approve(activity: Activity, reason: String, work: () -> T, done: (T) -> Unit) {
        if (asking != null) return
        note = ""
        val signal = CancellationSignal()
        asking = signal
        fun end(problem: String) {
            asking = null
            note = problem
            refresh()
            if (!visible && problem.isNotEmpty()) lock()
        }
        val prompt = BiometricPrompt.Builder(activity).setTitle("PassRat").setSubtitle(reason)
            .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL).build()
        prompt.authenticate(signal, app.mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                thread {
                    val result = runCatching(work)
                    main.post { result.fold({ end(""); done(it) }, { end(words(it)) }) }
                }
            }
            override fun onAuthenticationError(code: Int, message: CharSequence) = end("That was not approved.")
        })
    }

    fun open(item: Item): String = member!!.open(item)
    /** The code of the moment after the approval, not of when it was asked. */
    fun digits(code: Code): Digits = CodeKey.read(open(code)).at(System.currentTimeMillis())

    // Sync

    /** Every 3 seconds while the app is open: often while joining, else every 30 seconds. */
    fun tick() { ticks++; if (state is Member.State.Joining || ticks % 10 == 0) sync() }

    fun sync() {
        val member = member ?: return
        queue.execute {
            if (member.state == Member.State.None || member.state == Member.State.CutOff) return@execute
            // What was kept shows before the network answers. A problem with it comes up again in the sync.
            if (runCatching { member.loadMails() }.isSuccess) main.post { refresh() }
            val result = runCatching { member.sync() }.exceptionOrNull()?.let(::words)
            main.post { problem = result; refresh() }
        }
    }

    fun join(serial: String) {
        val member = member ?: return
        if (busy) return
        busy = true; note = ""; problem = null
        queue.execute {
            val result = runCatching {
                if (com.thexssrat.passrat.core.Serial.read(serial) == null) throw MemberProblem.BadSerial()
                if (member.state == Member.State.None || member.state == Member.State.CutOff) keys.renew()
                member.join(serial)
            }.exceptionOrNull()?.let(::words).orEmpty()
            main.post { busy = false; note = result; refresh() }
        }
    }

    /** Takes everything off this phone, its keys included. The Mac keeps everything. */
    fun erase(activity: Activity) {
        if (busy) return
        approve(activity, "Erase PassRat on this phone", {}) {
            busy = true
            queue.execute {
                val result = runCatching { member?.leave() ?: run { SealedFile(app).delete(); MailFolder(app).deleteAll() }; keys.delete() }.exceptionOrNull()?.let(::words).orEmpty()
                main.post { busy = false; problem = null; open(); note = result }
            }
        }
    }

    private fun words(problem: Throwable): String {
        if (!HIDE_FROM_SCREENSHOTS && problem !is MemberProblem) android.util.Log.w("PassRat", problem)
        if (generateSequence(problem) { it.cause }.any { it is KeyPermanentlyInvalidatedException })
            return "The screen lock on this phone was turned off, which ended its key. Erase PassRat here and join again with a new serial key."
        return if (problem is MemberProblem) problem.message!! else "That did not work."
    }
}

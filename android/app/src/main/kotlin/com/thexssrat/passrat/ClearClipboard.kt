package com.thexssrat.passrat

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PersistableBundle

/** Hidden in the preview that Android shows after copying, and gone after 45 seconds. */
fun copy(context: Context, value: String) {
    val clip = ClipData.newPlainText("PassRat", value)
    clip.description.extras = PersistableBundle().apply { putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true) }
    context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
    context.startForegroundService(Intent(context, ClearClipboard::class.java))
}

/** Android pauses an app soon after another one is opened, so without this the clipboard would stay full. */
class ClearClipboard : Service() {
    private val timer = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel("clipboard", "Clipboard", NotificationManager.IMPORTANCE_LOW))
        val notification = Notification.Builder(this, "clipboard").setSmallIcon(R.drawable.key).setContentTitle("PassRat empties the clipboard in 45 seconds").build()
        if (Build.VERSION.SDK_INT >= 34) startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE) else startForeground(1, notification)
        timer.removeCallbacksAndMessages(null)
        timer.postDelayed({ clear() }, 45_000)
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int) = clear()

    private fun clear() {
        getSystemService(ClipboardManager::class.java).clearPrimaryClip()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }
}

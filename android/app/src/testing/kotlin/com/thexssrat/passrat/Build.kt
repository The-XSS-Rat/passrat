package com.thexssrat.passrat

/** Tests run the Worker on the Mac: `adb shell setprop debug.passrat.worker http://127.0.0.1:<port>`. The release doesn't have this file. */
fun workerAddress(host: String): String {
    val test = ProcessBuilder("getprop", "debug.passrat.worker").start().inputStream.bufferedReader().readText().trim()
    return test.ifEmpty { "https://$host" }
}

const val HIDE_FROM_SCREENSHOTS = false

package com.thexssrat.passrat

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import com.thexssrat.passrat.core.Serial
import java.util.concurrent.Executors

/** Reads the serial key from the QR code on the Mac. Any other code is ignored. Pictures never leave this function. */
@Composable
fun Scanner(modifier: Modifier, found: (String) -> Unit) {
    val context = LocalContext.current
    var allowed by remember { mutableStateOf(context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) }
    var asked by remember { mutableStateOf(false) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed = it; asked = true }
    LaunchedEffect(Unit) { if (!allowed) ask.launch(Manifest.permission.CAMERA) }
    Column(modifier, Arrangement.spacedBy(12.dp)) {
        when {
            !context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) -> Text("This phone has no camera. Paste the serial key instead.", Modifier.padding(16.dp))
            allowed -> Camera(Modifier.weight(1f).fillMaxWidth(), found)
            asked -> {
                Text("PassRat can't use the camera. Allow it in Settings, or paste the serial key.", Modifier.padding(16.dp))
                Button({ context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))) }, Modifier.padding(horizontal = 16.dp)) { Text("Open Settings") }
            }
        }
    }
}

@Composable
private fun Camera(modifier: Modifier, found: (String) -> Unit) {
    val context = LocalContext.current; val owner = LocalLifecycleOwner.current
    val view = remember { PreviewView(context) }
    var wrong by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    AndroidView({ view }, modifier)
    Text(
        if (failed) "The camera doesn't work right now. Paste the serial key instead."
        else if (wrong) "That isn't a PassRat serial key. Scan the code next to the new serial key on your Mac."
        else "Point at the QR code next to the serial key on your Mac.",
        Modifier.padding(16.dp),
    )
    DisposableEffect(owner) {
        val queue = Executors.newSingleThreadExecutor(); val main = context.mainExecutor
        var done = false; var provider: ProcessCameraProvider? = null
        val waiting = ProcessCameraProvider.getInstance(context)
        waiting.addListener({
            if (done) return@addListener
            try {
                val analysis = ImageAnalysis.Builder().setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
                analysis.setAnalyzer(queue) { image ->
                    val text = image.use(::read) ?: return@setAnalyzer
                    main.execute { if (!done) { if (Serial.read(text) != null) { done = true; found(text) } else wrong = true } }
                }
                provider = waiting.get().apply {
                    val camera = if (hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA
                    bindToLifecycle(owner, camera, Preview.Builder().build().also { it.surfaceProvider = view.surfaceProvider }, analysis)
                }
            } catch (_: Exception) { failed = true }
        }, main)
        onDispose { done = true; provider?.unbindAll(); queue.shutdown() }
    }
}

private val hints = mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE), DecodeHintType.TRY_HARDER to true)

// The first plane is the picture in grey, which is all a QR code needs. It is read whichever way up it is.
private fun read(image: ImageProxy): String? {
    val plane = image.planes[0]
    return readCode(ByteArray(plane.buffer.remaining()).also(plane.buffer::get), plane.rowStride, image.width, image.height)
}

internal fun readCode(grey: ByteArray, stride: Int, width: Int, height: Int): String? {
    // The last row can come without its padding.
    val data = if (grey.size < stride * height) grey.copyOf(stride * height) else grey
    val source = PlanarYUVLuminanceSource(data, stride, height, 0, 0, width, height, false)
    for (light in listOf(source, source.invert())) {
        try { return QRCodeReader().decode(BinaryBitmap(HybridBinarizer(light)), hints).text } catch (_: ReaderException) {}
    }
    return null
}

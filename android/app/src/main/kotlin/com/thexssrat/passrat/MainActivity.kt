package com.thexssrat.passrat

import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private val model get() = (application as PassRatApp).model

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Keeps everything out of screenshots, recordings and the list of recent apps.
        if (HIDE_FROM_SCREENSHOTS) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        // No other app can draw over PassRat to catch a tap.
        window.setHideOverlayWindows(true)
        enableEdgeToEdge()
        setContent { Root(model, this) }
        lifecycleScope.launch { repeatOnLifecycle(Lifecycle.State.STARTED) { while (true) { delay(3_000); model.tick() } } }
    }

    override fun onStart() { super.onStart(); model.appeared(this) }
    override fun onStop() { super.onStop(); if (!isChangingConfigurations) model.disappeared() }
}

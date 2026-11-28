package com.jamboplus

import android.app.Activity
import android.content.Context
import android.view.WindowManager

internal fun Activity.enableScreenshotBlocking() {
    window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
}

internal fun isSnifferOrProxyDetected(context: Context): Boolean {
    val proxyHost = System.getProperty("http.proxyHost")
    val proxyPort = System.getProperty("http.proxyPort")
    if (!proxyHost.isNullOrBlank() && proxyPort != null && proxyPort != "0") {
        return true
    }
    val httpsProxyHost = System.getProperty("https.proxyHost")
    val httpsProxyPort = System.getProperty("https.proxyPort")
    if (!httpsProxyHost.isNullOrBlank() && httpsProxyPort != null && httpsProxyPort != "0") {
        return true
    }
    return false
}

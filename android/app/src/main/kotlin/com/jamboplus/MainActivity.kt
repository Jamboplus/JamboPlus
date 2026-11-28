package com.jamboplus

import android.os.Bundle
import com.jamboplus.player.NativeStreamPlayer
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var texturePlayer: NativeStreamPlayer? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableScreenshotBlocking()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        texturePlayer?.detach()
        texturePlayer = NativeStreamPlayer(this, flutterEngine).also { it.attach() }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.jamboplus/washa_player")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> result.success(null)
                    "syncPlaybackPreferences" -> result.success(null)
                    else -> result.notImplemented()
                }
            }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        texturePlayer?.detach()
        texturePlayer = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}

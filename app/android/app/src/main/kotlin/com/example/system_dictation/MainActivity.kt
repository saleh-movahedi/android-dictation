package com.example.system_dictation

import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "system_dictation/log")
            .setMethodCallHandler { call, result ->
                if (call.method == "log") {
                    val level = call.argument<String>("level") ?: "I"
                    val message = call.argument<String>("message") ?: ""
                    when (level) {
                        "E" -> Log.e("Dictation", message)
                        "W" -> Log.w("Dictation", message)
                        else -> Log.i("Dictation", message)
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
    }
}

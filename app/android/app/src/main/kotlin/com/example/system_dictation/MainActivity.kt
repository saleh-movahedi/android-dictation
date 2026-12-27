package com.example.system_dictation

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.provider.Settings
import android.util.Log
import android.view.inputmethod.InputMethodManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        maybeRequestMic(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        maybeRequestMic(intent)
    }

    private fun maybeRequestMic(intent: Intent?) {
        if (intent?.getBooleanExtra("request_mic", false) != true) return
        intent.removeExtra("request_mic")
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1001)
        }
    }

    private fun isOurIme(id: String?): Boolean =
        id != null && id.startsWith("$packageName/") && id.contains("DictationImeService")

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
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "system_dictation/android")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "keyboardStatus" -> {
                        val enabled = Settings.Secure.getString(
                            contentResolver, Settings.Secure.ENABLED_INPUT_METHODS
                        ) ?: ""
                        val selected = Settings.Secure.getString(
                            contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD
                        )
                        val hasMic = checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
                            PackageManager.PERMISSION_GRANTED
                        result.success(
                            mapOf(
                                "enabled" to enabled.split(':').any { isOurIme(it) },
                                "selected" to isOurIme(selected),
                                "hasMic" to hasMic,
                            )
                        )
                    }
                    "openKeyboardSettings" -> {
                        try {
                            startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
                            result.success(null)
                        } catch (e: Exception) {
                            Log.e("Dictation", "openKeyboardSettings failed: $e")
                            result.error("settings", e.toString(), null)
                        }
                    }
                    "showKeyboardPicker" -> {
                        try {
                            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
                            imm.showInputMethodPicker()
                            result.success(null)
                        } catch (e: Exception) {
                            Log.e("Dictation", "showKeyboardPicker failed: $e")
                            result.error("picker", e.toString(), null)
                        }
                    }
                    "requestMic" -> {
                        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
                            PackageManager.PERMISSION_GRANTED
                        ) {
                            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1001)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}

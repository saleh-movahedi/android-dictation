package com.example.system_dictation

/// JNI bridge to the Rust dictation core (libdictation.so).
object DictationNative {
    init {
        System.loadLibrary("dictation")
    }

    external fun load(modelsDir: String, lang: String): Long
    external fun freeEngine(engine: Long)
    external fun start(engine: Long): Long
    external fun push(session: Long, samples: FloatArray): String?
    external fun stop(session: Long): String?
    external fun freeSession(session: Long)
    external fun lastError(): String
}

package com.example.system_dictation

import android.Manifest
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputContentInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONObject
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/// Offline voice keyboard. It records with AudioRecord, runs the Rust engine
/// through JNI, and writes the result into the focused text field.
class DictationImeService : InputMethodService() {
    private val main = Handler(Looper.getMainLooper())
    private val recording = AtomicBoolean(false)
    private val cancelRequested = AtomicBoolean(false)

    private var statusView: TextView? = null
    private var previewView: TextView? = null
    private var micButton: Button? = null
    private var editButtons: List<Button> = emptyList()

    private var enginePtr = 0L
    private var engineLang: String? = null
    private var sessionPtr = 0L
    private var audioThread: Thread? = null
    private var audioRecord: AudioRecord? = null

    private var sessionCommitted = ""
    private var sessionPartial = ""
    private var fieldPrefix = ""
    private var committedInField = ""
    @Volatile
    private var busy = false
    @Volatile
    private var committing = false
    private var lastComposingLen = 0
    private var lastComposingText: String? = null
    private var backspaceRepeat: Runnable? = null
    private var suggestionBar: LinearLayout? = null
    private var suggestionText: TextView? = null

    private val tag = "Dictation"

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    private fun rounded(color: Int, radiusDp: Int): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
        }

    override fun onCreate() {
        super.onCreate()
        try {
            DictationNative // loads libdictation.so
        } catch (e: Throwable) {
            Log.e(tag, "E/ime: load native library failed: $e")
        }
        Log.i(tag, "I/ime: service created")
    }

    override fun onEvaluateFullscreenMode(): Boolean = false

    private fun label(text: String, size: Int, color: Int, bold: Boolean = false): TextView =
        TextView(this).apply {
            this.text = text
            textSize = size.toFloat()
            setTextColor(color)
            if (bold) typeface = Typeface.DEFAULT_BOLD
        }

    private fun smallButton(text: String, bg: Int, fg: Int): Button =
        Button(this).apply {
            this.text = text
            isAllCaps = false
            textSize = 13f
            setTextColor(fg)
            background = rounded(bg, 10)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(10), dp(4), dp(10), dp(4))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(40)
            ).apply { marginStart = dp(5); marginEnd = dp(5) }
        }

    override fun onCreateInputView(): View {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutDirection = View.LAYOUT_DIRECTION_RTL
            setBackgroundColor(Color.parseColor("#0C1015"))
            setPadding(dp(10), dp(8), dp(10), dp(10))
        }

        // Top bar: title, open app, hide keyboard.
        val top = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = label("دیکتهٔ آفلاین", 14, Color.parseColor("#E9F0F7"), true)
        top.addView(title, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val openApp = smallButton("برنامه", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        openApp.setOnClickListener { openAppForMic() }
        top.addView(openApp)
        val close = smallButton("بستن", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        close.setOnClickListener { requestHideSelf(0) }
        top.addView(close)
        root.addView(top)

        // Suggestion / clipboard bar.
        suggestionBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = rounded(Color.parseColor("#151B24"), 10)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            visibility = View.GONE
        }
        suggestionText = label("", 12, Color.parseColor("#9AA7B5"))
        suggestionBar!!.addView(suggestionText, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val pasteBtn = smallButton("پیست", Color.parseColor("#2DD4A7"), Color.parseColor("#06121C"))
        pasteBtn.setOnClickListener { pasteClipboard() }
        suggestionBar!!.addView(pasteBtn)
        root.addView(suggestionBar, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ).apply { topMargin = dp(6); bottomMargin = dp(4) })

        // Live preview of the current dictation.
        previewView = TextView(this).apply {
            textSize = 16f
            setTextColor(Color.parseColor("#E9F0F7"))
            gravity = Gravity.CENTER_VERTICAL or Gravity.START
            textDirection = View.TEXT_DIRECTION_RTL
            background = rounded(Color.parseColor("#151B24"), 12)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setText("برای دیکته روی میکروفون بزنید")
        }
        root.addView(
            previewView,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(70)
            ).apply {
                topMargin = dp(8)
                bottomMargin = dp(8)
            }
        )

        // Punctuation quick bar.
        val punctBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        for (p in listOf(".", "،", "؟", "!", ":", "؛")) {
            val b = smallButton(p, Color.parseColor("#151B24"), Color.parseColor("#E9F0F7"))
            b.setOnClickListener { commitWithAutoSpace(p) }
            punctBar.addView(b)
        }
        root.addView(punctBar)

        // Number row.
        val numRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        for (d in listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "0")) {
            val b = smallButton(d, Color.parseColor("#151B24"), Color.parseColor("#E9F0F7"))
            b.setOnClickListener { key { it.commitText(d, 1) } }
            numRow.addView(b)
        }
        root.addView(numRow)

        // Editing keys row.
        val editRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        val backspace = smallButton("⌫", Color.parseColor("#151B24"), Color.parseColor("#E9F0F7")).apply {
            textSize = 22f
            setPadding(dp(22), dp(6), dp(22), dp(6))
            layoutParams = LinearLayout.LayoutParams(dp(88), dp(46)).apply {
                marginStart = dp(5); marginEnd = dp(5)
            }
        }
        backspace.setOnTouchListener { v, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    key { deleteBackspace(it) }
                    startBackspaceRepeat()
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    stopBackspaceRepeat()
                    v.performClick()
                    true
                }
                else -> false
            }
        }
        val space = smallButton("فاصله", Color.parseColor("#151B24"), Color.parseColor("#E9F0F7"))
        space.setOnClickListener { key { it.commitText(" ", 1) } }
        space.setOnLongClickListener {
            key { it.commitText(".", 1); it.commitText(" ", 1) }
            true
        }
        val enter = smallButton("↵", Color.parseColor("#151B24"), Color.parseColor("#E9F0F7")).apply {
            textSize = 22f
            setPadding(dp(22), dp(6), dp(22), dp(6))
            layoutParams = LinearLayout.LayoutParams(dp(88), dp(46)).apply {
                marginStart = dp(5); marginEnd = dp(5)
            }
        }
        enter.setOnClickListener { key { it.commitText("\n", 1) } }
        val switchIme = smallButton("کیبورد", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        switchIme.setOnClickListener {
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.showInputMethodPicker()
        }
        val left = smallButton("←", Color.parseColor("#151B24"), Color.parseColor("#E9F0F7")).apply {
            textSize = 18f
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(46)).apply { marginStart = dp(5); marginEnd = dp(5) }
        }
        left.setOnClickListener { moveCursor(-1) }
        val right = smallButton("→", Color.parseColor("#151B24"), Color.parseColor("#E9F0F7")).apply {
            textSize = 18f
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(46)).apply { marginStart = dp(5); marginEnd = dp(5) }
        }
        right.setOnClickListener { moveCursor(1) }
        editRow.addView(backspace)
        editRow.addView(space)
        editRow.addView(enter)
        editRow.addView(left)
        editRow.addView(right)
        editRow.addView(switchIme)
        editButtons = listOf(backspace, space, enter, left, right)
        root.addView(editRow)

        // Big microphone button.
        micButton = Button(this).apply {
            text = "🎤  شروع دیکته"
            isAllCaps = false
            textSize = 16f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Color.parseColor("#06121C"))
            background = rounded(Color.parseColor("#2DD4A7"), 14)
            setOnClickListener { onMicClick() }
        }
        root.addView(
            micButton,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(52)
            ).apply { topMargin = dp(8) }
        )

        statusView = label("", 11, Color.parseColor("#8C99A8")).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(0, dp(4), 0, 0)
        }
        root.addView(statusView, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT
        ))

        updateUi("برای دیکته روی میکروفون بزنید", "")
        return root
    }

    private fun moveCursor(delta: Int) {
        key { ic ->
            val before = ic.getTextBeforeCursor(4096, 0)?.toString() ?: ""
            val after = ic.getTextAfterCursor(4096, 0)?.toString() ?: ""
            val cur = before.length
            val newPos = (cur + delta).coerceIn(0, before.length + after.length)
            ic.setSelection(newPos, newPos)
        }
    }

    private fun commitWithAutoSpace(text: String) {
        key { ic ->
            ic.commitText(text, 1)
            if (text in listOf(".", "،", "؟", "!", ":", "؛")) {
                ic.commitText(" ", 1)
            }
        }
    }

    private fun deleteBackspace(ic: InputConnection) {
        val sel = try { ic.getSelectedText(0) } catch (_: Throwable) { null }
        if (!sel.isNullOrEmpty()) {
            ic.commitText("", 1)
        } else {
            ic.deleteSurroundingText(1, 0)
        }
    }

    private fun startBackspaceRepeat() {
        var delay = 320L
        val runnable = object : Runnable {
            override fun run() {
                key { deleteBackspace(it) }
                delay = (delay * 0.7).toLong().coerceAtLeast(25L)
                backspaceRepeat = this
                main.postDelayed(this, delay)
            }
        }
        backspaceRepeat = runnable
        main.postDelayed(runnable, 320L)
    }

    private fun stopBackspaceRepeat() {
        backspaceRepeat?.let { main.removeCallbacks(it) }
        backspaceRepeat = null
    }

    private fun key(action: (InputConnection) -> Unit) {
        if (recording.get() || busy) return
        val ic = currentInputConnection ?: return
        action(ic)
    }

    private fun openAppForMic() {
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra("request_mic", true)
        }
        try {
            startActivity(intent)
        } catch (e: Exception) {
            Log.e(tag, "E/ime: open app failed: $e")
        }
    }

    private fun modelsDir(): File =
        File(getDir("flutter", Context.MODE_PRIVATE), "models")

    private fun dataDir(): File = getDir("flutter", Context.MODE_PRIVATE)

    private fun currentLang(): String {
        return try {
            val f = File(dataDir(), "settings.json")
            if (!f.isFile) return "fa"
            JSONObject(f.readText()).optString("lang", "fa").ifBlank { "fa" }
        } catch (_: Throwable) {
            "fa"
        }
    }

    private fun hasMicPermission(): Boolean =
        checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private fun modelsReady(lang: String): Boolean {
        val dir = modelsDir()
        return File(dir, "$lang.tzf").isFile && File(dir, "silero_vad.onnx").isFile
    }

    private fun onMicClick() {
        if (busy) return
        if (recording.get()) {
            stopDictation(commit = true)
        } else {
            startDictation()
        }
    }

    private fun setBusy(value: Boolean) {
        busy = value
        main.post { updateUi(null, null) }
    }

    private fun startDictation() {
        if (busy || recording.get()) return
        val lang = currentLang()
        if (!modelsReady(lang)) {
            updateUi("مدل زبان نصب نیست. برنامه را باز کنید و بسته را دانلود کنید.", "")
            return
        }
        if (!hasMicPermission()) {
            updateUi("اجازهٔ میکروفون داده نشده. دکمهٔ «برنامه» را بزنید.", "")
            return
        }
        busy = true
        cancelRequested.set(false)
        sessionCommitted = ""
        sessionPartial = ""
        fieldPrefix = computeFieldPrefix()
        committedInField = ""
        lastComposingLen = 0
        lastComposingText = null
        updateUi("در حال آماده‌سازی مدل…", "")
        Log.i(tag, "I/ime: start lang=$lang dir=${modelsDir().absolutePath}")

        audioThread = thread(name = "dictation-ime") {
            try {
                if (enginePtr == 0L || engineLang != lang) {
                    if (enginePtr != 0L) {
                        DictationNative.freeEngine(enginePtr)
                        enginePtr = 0L
                        engineLang = null
                    }
                    val ptr = DictationNative.load(modelsDir().absolutePath, lang)
                    if (ptr == 0L) {
                        throw IllegalStateException(DictationNative.lastError())
                    }
                    enginePtr = ptr
                    engineLang = lang
                }
                if (cancelRequested.get()) {
                    main.post { setBusy(false) }
                    return@thread
                }
                val session = DictationNative.start(enginePtr)
                if (session == 0L) {
                    throw IllegalStateException(DictationNative.lastError())
                }
                sessionPtr = session

                val minBuf = AudioRecord.getMinBufferSize(
                    16000,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                )
                if (minBuf <= 0) throw IllegalStateException("AudioRecord not supported")
                val rec = AudioRecord(
                    MediaRecorder.AudioSource.VOICE_RECOGNITION,
                    16000,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    maxOf(minBuf * 2, 4096)
                )
                audioRecord = rec
                if (rec.state != AudioRecord.STATE_INITIALIZED) {
                    throw IllegalStateException("microphone is busy or not available")
                }
                rec.startRecording()
                recording.set(true)
                busy = false
                main.post { updateUi(null, null) }

                val shorts = ShortArray(1600) // 100 ms at 16 kHz
                while (recording.get() && !cancelRequested.get()) {
                    val n = try {
                        rec.read(shorts, 0, shorts.size)
                    } catch (e: Exception) {
                        if (recording.get()) throw e else 0
                    }
                    if (n > 0) {
                        val samples = FloatArray(n)
                        for (i in 0 until n) samples[i] = shorts[i] / 32768f
                        val state = DictationNative.push(sessionPtr, samples)
                            ?: throw IllegalStateException(DictationNative.lastError())
                        val sep = state.indexOf('\u001f')
                        val committed = if (sep >= 0) state.substring(0, sep) else state
                        val partial = if (sep >= 0) state.substring(sep + 1) else ""
                        sessionCommitted = committed
                        sessionPartial = partial
                        main.post { showLive(committed, partial) }
                    } else if (n < 0) {
                        throw IllegalStateException("microphone read error $n")
                    }
                }

                try {
                    rec.stop()
                } catch (_: Throwable) {
                }
                try {
                    rec.release()
                } catch (_: Throwable) {
                }
                audioRecord = null

                val finalText = DictationNative.stop(sessionPtr)?.trim() ?: ""
                DictationNative.freeSession(sessionPtr)
                sessionPtr = 0L
                recording.set(false)

                main.post {
                    finishDictation(finalText)
                    setBusy(false)
                }
            } catch (e: Throwable) {
                Log.e(tag, "E/ime: dictation failed: $e")
                try {
                    audioRecord?.stop()
                } catch (_: Throwable) {
                }
                try {
                    audioRecord?.release()
                } catch (_: Throwable) {
                }
                audioRecord = null
                if (sessionPtr != 0L) {
                    try {
                        DictationNative.freeSession(sessionPtr)
                    } catch (_: Throwable) {
                    }
                    sessionPtr = 0L
                }
                recording.set(false)
                main.post {
                    clearComposing()
                    updateUi("خطا: ${e.message ?: e.toString()}", "")
                    setBusy(false)
                }
            }
        }
    }

    private fun stopDictation(commit: Boolean) {
        if (!recording.get()) return
        busy = true
        if (!commit) cancelRequested.set(true)
        updateUi("در حال پردازش…", joinText(sessionCommitted, sessionPartial))
        recording.set(false)
        try {
            audioRecord?.stop()
        } catch (_: Throwable) {
        }
    }

    private fun computeFieldPrefix(): String {
        val ic = currentInputConnection ?: return ""
        val before = ic.getTextBeforeCursor(1, 0)?.toString() ?: ""
        if (before.isEmpty() || before[0].isWhitespace()) return ""
        return " "
    }

    private fun joinText(committed: String, partial: String): String {
        if (partial.isEmpty()) return committed
        if (committed.isEmpty()) return partial
        return "$committed $partial"
    }

    private fun showLive(committed: String, partial: String) {
        val text = joinText(committed, partial)
        updateUi(null, text)
        commitFinalized(committed)
    }

    private fun commitFinalized(committed: String) {
        if (committed.isEmpty()) return
        val ic = currentInputConnection ?: return
        if (committed == committedInField) return
        if (!committed.startsWith(committedInField)) {
            // Engine revised the text; reset the tracked committed part.
            committedInField = ""
        }
        val delta = committed.substring(committedInField.length)
        if (delta.isEmpty()) return
        committing = true
        try {
            val toCommit = if (committedInField.isEmpty()) fieldPrefix + delta else delta
            ic.commitText(toCommit, 1)
        } finally {
            committing = false
        }
        committedInField = committed
    }

    private fun finishDictation(finalText: String) {
        val ic = currentInputConnection
        val text = finalText.trim()
        if (text.isEmpty()) {
            clearComposing()
        } else if (ic != null) {
            committing = true
            try {
                ic.finishComposingText()
                val base = committedInField
                val remaining = if (finalText.startsWith(base)) finalText.substring(base.length) else finalText
                val before = ic.getTextBeforeCursor(4096, 0)?.toString() ?: ""
                if (remaining.trim().isNotEmpty() &&
                    !before.trimEnd().endsWith(remaining.trim()) &&
                    !before.trimEnd().endsWith(text)) {
                    val toCommit = if (base.isEmpty()) fieldPrefix + remaining else remaining
                    ic.commitText(toCommit, 1)
                }
                ic.finishComposingText()
            } finally {
                committing = false
            }
        }
        fieldPrefix = ""
        committedInField = ""
        lastComposingLen = 0
        lastComposingText = null
        updateUi("متن نوشته شد", "")
    }

    private fun clearComposing() {
        val ic = currentInputConnection ?: return
        committing = true
        try {
            ic.setComposingText("", 1)
            ic.finishComposingText()
        } finally {
            committing = false
        }
        lastComposingLen = 0
        lastComposingText = null
    }

    /// Update the preview and status. A null status keeps the old status.
    private fun refreshSuggestion() {
        val bar = suggestionBar ?: return
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val desc = cm.primaryClipDescription
        val hasImage = desc?.hasMimeType("image/*") == true
        if (hasImage) {
            suggestionText?.text = "تصویر در کلیپ‌بورد — برای پیست بزنید"
            bar.visibility = View.VISIBLE
            bar.tag = "image"
        } else {
            val text = cm.primaryClip?.getItemAt(0)?.text?.toString()?.trim()
            if (!text.isNullOrEmpty()) {
                val preview = if (text.length > 40) text.substring(0, 40) + "…" else text
                suggestionText?.text = "کلیپ‌بورد: $preview"
                bar.visibility = View.VISIBLE
                bar.tag = "text"
            } else {
                bar.visibility = View.GONE
            }
        }
    }

    private fun pasteClipboard() {
        val ic = currentInputConnection ?: return
        val bar = suggestionBar ?: return
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        if (bar.tag == "image") {
            val clip = cm.primaryClip ?: return
            val uri = clip.getItemAt(0).uri
            if (uri != null) {
                try {
                    val info = InputContentInfo(uri, ClipDescription("image", arrayOf("image/*")), null)
                    val ok = ic.commitContent(info, 0, null)
                    if (!ok) {
                        val t = clip.getItemAt(0).text?.toString()
                        if (!t.isNullOrEmpty()) ic.commitText(t, 1)
                    }
                } catch (e: Throwable) {
                    Log.e(tag, "E/ime: commitContent failed: $e")
                }
            }
        } else {
            val text = cm.primaryClip?.getItemAt(0)?.text?.toString()
            if (!text.isNullOrEmpty()) ic.commitText(text, 1)
        }
    }

    private fun updateUi(status: String?, preview: String?) {
        refreshSuggestion()
        statusView?.text = status ?: statusText()
        micButton?.apply {
            if (recording.get()) {
                text = "⏹  توقف"
                background = rounded(Color.parseColor("#E11D48"), 14)
                setTextColor(Color.WHITE)
                isEnabled = true
            } else {
                text = if (busy) "در حال آماده‌سازی…" else "🎤  شروع دیکته"
                background = rounded(
                    if (busy) Color.parseColor("#334155") else Color.parseColor("#2DD4A7"),
                    14
                )
                setTextColor(
                    if (busy) Color.parseColor("#CBD5E1") else Color.parseColor("#06121C")
                )
                isEnabled = !busy
            }
        }
        val enabled = !busy && !recording.get()
        editButtons.forEach { it.isEnabled = enabled; it.alpha = if (enabled) 1f else 0.4f }
        if (preview != null) {
            if (preview.isEmpty()) {
                previewView?.text = "متن دیکته این‌جا نمایش داده می‌شود"
                previewView?.setTextColor(Color.parseColor("#5B6775"))
            } else {
                val committedLen = if (sessionPartial.isEmpty()) {
                    preview.length
                } else {
                    (preview.length - sessionPartial.length - 1).coerceAtLeast(0)
                }
                val sp = SpannableStringBuilder(preview)
                if (committedLen < preview.length) {
                    sp.setSpan(
                        ForegroundColorSpan(Color.parseColor("#F2B45C")),
                        committedLen,
                        preview.length,
                        Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                    )
                }
                previewView?.setTextColor(Color.parseColor("#E9F0F7"))
                previewView?.text = sp
            }
        }
    }

    private fun statusText(): String {
        if (recording.get()) return "در حال ضبط… برای پایان روی توقف بزنید"
        if (busy) return "لطفاً صبر کنید…"
        return "آماده است"
    }

    override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        refreshSuggestion()
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        if (recording.get() || busy) {
            stopDictation(commit = true)
        }
        super.onFinishInputView(finishingInput)
    }

    override fun onUpdateSelection(
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
    ) {
        super.onUpdateSelection(
            oldSelStart, oldSelEnd, newSelStart, newSelEnd,
            candidatesStart, candidatesEnd
        )
        if (!committing && !recording.get() && lastComposingText != null) {
            // Host cleared the field (e.g. user pressed send): reset keyboard state.
            if (newSelStart == 0 && newSelEnd == 0) {
                sessionCommitted = ""
                sessionPartial = ""
                fieldPrefix = ""
                committedInField = ""
                lastComposingLen = 0
                lastComposingText = null
                main.post { updateUi("آماده است", "") }
            }
        }
    }

    override fun onDestroy() {
        cancelRequested.set(true)
        recording.set(false)
        try {
            audioRecord?.stop()
        } catch (_: Throwable) {
        }
        try {
            audioRecord?.release()
        } catch (_: Throwable) {
        }
        val t = audioThread
        if (t != null && t !== Thread.currentThread()) {
            try {
                t.join(1500)
            } catch (_: InterruptedException) {
            }
        }
        // If the worker is still running, do not free its native pointers.
        if (t != null && t.isAlive) {
            super.onDestroy()
            return
        }
        if (sessionPtr != 0L) {
            try {
                DictationNative.freeSession(sessionPtr)
            } catch (_: Throwable) {
            }
            sessionPtr = 0L
        }
        if (enginePtr != 0L) {
            try {
                DictationNative.freeEngine(enginePtr)
            } catch (_: Throwable) {
            }
            enginePtr = 0L
        }
        super.onDestroy()
    }
}

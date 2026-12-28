package com.example.system_dictation

import android.Manifest
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.Uri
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
import android.widget.HorizontalScrollView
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
    private var editButtons: MutableList<Button> = mutableListOf()
    private var suggestionBar: LinearLayout? = null
    private var suggestionText: TextView? = null
    private var punctBarRef: View? = null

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

    private var layoutMode = 0 // 0 letters, 1 numbers, 2 symbols
    private var isDark = true

    private val tag = "Dictation"

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    private fun dark(): Boolean =
        (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES

    private fun bg(): Int = if (isDark) Color.parseColor("#0C1015") else Color.parseColor("#F2F4F7")
    private fun card(): Int = if (isDark) Color.parseColor("#151B24") else Color.parseColor("#FFFFFF")
    private fun textPrimary(): Int = if (isDark) Color.parseColor("#E9F0F7") else Color.parseColor("#0F1720")
    private fun textMuted(): Int = if (isDark) Color.parseColor("#9AA7B5") else Color.parseColor("#5B6775")
    private fun accent(): Int = Color.parseColor("#2DD4A7")
    private fun danger(): Int = Color.parseColor("#E11D48")

    private fun rounded(color: Int, radiusDp: Int): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
        }

    override fun onCreate() {
        super.onCreate()
        isDark = dark()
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

    private fun smallButton(text: String, bg: Int, fg: Int, w: Int = 0, h: Int = 40): Button =
        Button(this).apply {
            this.text = text
            isAllCaps = false
            textSize = 14f
            setTextColor(fg)
            background = rounded(bg, 10)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(8), dp(4), dp(8), dp(4))
            if (w > 0 && h > 0) {
                layoutParams = LinearLayout.LayoutParams(dp(w), dp(h)).apply {
                    marginStart = dp(4); marginEnd = dp(4)
                }
            } else {
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT, dp(h)
                ).apply { marginStart = dp(4); marginEnd = dp(4) }
            }
        }

    private fun keyButton(text: String, w: Int = 0, h: Int = 44): Button =
        smallButton(text, card(), textPrimary(), w, h).apply { textSize = 16f }

    override fun onCreateInputView(): View {
        isDark = dark()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutDirection = View.LAYOUT_DIRECTION_RTL
            setBackgroundColor(bg())
            setPadding(dp(8), dp(6), dp(8), dp(8))
        }

        // Top bar.
        val top = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = label("دیکتهٔ آفلاین", 13, textPrimary(), true)
        top.addView(title, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val openApp = smallButton("برنامه", card(), textMuted(), 0, 36)
        openApp.setOnClickListener { openAppForMic() }
        top.addView(openApp)
        val close = smallButton("بستن", card(), textMuted(), 0, 36)
        close.setOnClickListener { requestHideSelf(0) }
        top.addView(close)
        root.addView(top)

        // Suggestion / clipboard bar.
        suggestionBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = rounded(card(), 10)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            visibility = View.GONE
        }
        suggestionText = label("", 12, textMuted())
        suggestionBar!!.addView(suggestionText, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val pasteBtn = smallButton("پیست", accent(), Color.parseColor("#06121C"), 0, 32)
        pasteBtn.setOnClickListener { pasteClipboard() }
        suggestionBar!!.addView(pasteBtn)
        root.addView(suggestionBar, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ).apply { topMargin = dp(6); bottomMargin = dp(4) })

        // Live preview.
        previewView = TextView(this).apply {
            textSize = 15f
            setTextColor(textPrimary())
            gravity = Gravity.CENTER_VERTICAL or Gravity.START
            textDirection = View.TEXT_DIRECTION_RTL
            background = rounded(card(), 12)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            text = "برای دیکته روی میکروفون بزنید"
        }
        root.addView(previewView, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(60)
        ).apply { topMargin = dp(4); bottomMargin = dp(6) })

        // Punctuation quick bar (always in letters mode).
        val punctBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        val puncts = listOf(".", "،", "؟", "!", ":", "؛", "(", ")")
        for (p in puncts) {
            val b = keyButton(p, dp(0).let { 0 }, 36)
            b.setOnClickListener { commitWithAutoSpace(p) }
            b.setOnLongClickListener {
                // long press: insert followed by space immediately
                commitText(p + " ")
                true
            }
            punctBar.addView(b)
        }
        punctBarRef = punctBar
        root.addView(punctBar)

        // Letters edit row.
        val lettersRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        val backspace = keyButton("⌫", 52, 46)
        backspace.textSize = 20f
        backspace.setOnTouchListener { v, event -> handleBackspaceTouch(v, event) }
        val space = keyButton("فاصله", 0, 46)
        space.setOnClickListener { key { it.commitText(" ", 1) } }
        val enter = keyButton("↵", 52, 46)
        enter.textSize = 20f
        enter.setOnClickListener { key { it.commitText("\n", 1) } }
        val left = keyButton("←", 44, 46)
        left.setOnClickListener { moveCursor(-1) }
        val right = keyButton("→", 44, 46)
        right.setOnClickListener { moveCursor(1) }
        val numToggle = smallButton("123", card(), textMuted(), 0, 46)
        numToggle.setOnClickListener { switchMode(1) }
        val symToggle = smallButton("#+=", card(), textMuted(), 0, 46)
        symToggle.setOnClickListener { switchMode(2) }
        val switchIme = smallButton("کیبورد", card(), textMuted(), 0, 46)
        switchIme.setOnClickListener {
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.showInputMethodPicker()
        }
        for (v in listOf(backspace, space, enter, left, right, numToggle, symToggle, switchIme)) {
            lettersRow.addView(v); editButtons.add(v as Button)
        }
        root.addView(lettersRow)

        // Numbers layout.
        val numbersContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
        }
        val numRow1 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        for (d in listOf("1", "2", "3")) {
            val b = keyButton(d, 60, 46); b.setOnClickListener { commitText(d) }; numRow1.addView(b)
        }
        val numRow2 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        for (d in listOf("4", "5", "6")) {
            val b = keyButton(d, 60, 46); b.setOnClickListener { commitText(d) }; numRow2.addView(b)
        }
        val numRow3 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        for (d in listOf("7", "8", "9")) {
            val b = keyButton(d, 60, 46); b.setOnClickListener { commitText(d) }; numRow3.addView(b)
        }
        val numRow4 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        val zero = keyButton("0", 60, 46); zero.setOnClickListener { commitText("0") }
        val dot = keyButton(".", 60, 46); dot.setOnClickListener { commitWithAutoSpace(".") }
        val bs2 = keyButton("⌫", 60, 46); bs2.textSize = 20f; bs2.setOnTouchListener { v, e -> handleBackspaceTouch(v, e) }
        numRow4.addView(zero); numRow4.addView(dot); numRow4.addView(bs2)
        val numEditRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        val space2 = keyButton("فاصله", 0, 46); space2.setOnClickListener { key { it.commitText(" ", 1) } }
        val enter2 = keyButton("↵", 52, 46); enter2.textSize = 20f; enter2.setOnClickListener { key { it.commitText("\n", 1) } }
        val abcToggle = smallButton("ABC", card(), textMuted(), 0, 46); abcToggle.setOnClickListener { switchMode(0) }
        val symToggle2 = smallButton("#+=", card(), textMuted(), 0, 46); symToggle2.setOnClickListener { switchMode(2) }
        for (v in listOf(space2, enter2, abcToggle, symToggle2)) { numEditRow.addView(v); editButtons.add(v as Button) }
        numbersContainer.addView(numRow1); numbersContainer.addView(numRow2)
        numbersContainer.addView(numRow3); numbersContainer.addView(numRow4)
        numbersContainer.addView(numEditRow)
        root.addView(numbersContainer)

        // Symbols layout.
        val symbolsContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
        }
        val symList = listOf("@", "#", "$", "%", "&", "*", "-", "+", "=", "/", "\\", "|", "~", "<", ">", "[", "]", "{", "}", "^", "_")
        var row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        var count = 0
        for (s in symList) {
            val b = keyButton(s, 40, 40); b.textSize = 14f; b.setOnClickListener { commitText(s) }
            row.addView(b)
            count++
            if (count % 7 == 0) {
                symbolsContainer.addView(row)
                row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
            }
        }
        if (row.childCount > 0) symbolsContainer.addView(row)
        val symEditRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        val space3 = keyButton("فاصله", 0, 46); space3.setOnClickListener { key { it.commitText(" ", 1) } }
        val enter3 = keyButton("↵", 52, 46); enter3.textSize = 20f; enter3.setOnClickListener { key { it.commitText("\n", 1) } }
        val bs3 = keyButton("⌫", 52, 46); bs3.textSize = 20f; bs3.setOnTouchListener { v, e -> handleBackspaceTouch(v, e) }
        val abcToggle2 = smallButton("ABC", card(), textMuted(), 0, 46); abcToggle2.setOnClickListener { switchMode(0) }
        val numToggle2 = smallButton("123", card(), textMuted(), 0, 46); numToggle2.setOnClickListener { switchMode(1) }
        for (v in listOf(space3, enter3, bs3, abcToggle2, numToggle2)) { symEditRow.addView(v); editButtons.add(v as Button) }
        symbolsContainer.addView(symEditRow)
        root.addView(symbolsContainer)

        // Mode containers reference stored via tags.
        lettersRow.tag = "letters"
        numbersContainer.tag = "numbers"
        symbolsContainer.tag = "symbols"
        storeModeContainers(lettersRow, numbersContainer, symbolsContainer)

        // Mic button.
        micButton = Button(this).apply {
            text = "🎤  شروع دیکته"
            isAllCaps = false
            textSize = 15f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Color.parseColor("#06121C"))
            background = rounded(accent(), 14)
            setOnClickListener { onMicClick() }
        }
        root.addView(micButton, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(48)
        ).apply { topMargin = dp(6) })

        statusView = label("", 11, textMuted()).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(0, dp(4), 0, 0)
        }
        root.addView(statusView, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ))

        updateUi("برای دیکته روی میکروفون بزنید", "")
        return root
    }

    private lateinit var lettersContainer: View
    private lateinit var numbersContainerRef: View
    private lateinit var symbolsContainerRef: View

    private fun storeModeContainers(l: View, n: View, s: View) {
        lettersContainer = l; numbersContainerRef = n; symbolsContainerRef = s
    }

    private fun switchMode(mode: Int) {
        layoutMode = mode
        lettersContainer.visibility = if (mode == 0) View.VISIBLE else View.GONE
        numbersContainerRef.visibility = if (mode == 1) View.VISIBLE else View.GONE
        symbolsContainerRef.visibility = if (mode == 2) View.VISIBLE else View.GONE
        punctBarRef?.visibility = if (mode == 0) View.VISIBLE else View.GONE
    }

    private var backspaceStartX = 0f
    private var backspaceMoved = false

    private fun handleBackspaceTouch(v: View, event: MotionEvent): Boolean =
        when (event.action) {
            MotionEvent.ACTION_DOWN -> {
                backspaceStartX = event.x
                backspaceMoved = false
                key { deleteBackspace(it) }
                startBackspaceRepeat()
                true
            }
            MotionEvent.ACTION_MOVE -> {
                if (!backspaceMoved && backspaceStartX - event.x > dp(40)) {
                    backspaceMoved = true
                    stopBackspaceRepeat()
                    deleteWord()
                }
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

    private fun deleteBackspace(ic: InputConnection) {
        val sel = try { ic.getSelectedText(0) } catch (_: Throwable) { null }
        if (!sel.isNullOrEmpty()) {
            ic.commitText("", 1)
        } else {
            ic.deleteSurroundingText(1, 0)
        }
    }

    private fun deleteWord() {
        key { ic ->
            val before = ic.getTextBeforeCursor(256, 0)?.toString() ?: ""
            if (before.isEmpty()) return@key
            // find last word boundary
            var i = before.length
            // skip trailing spaces
            while (i > 0 && before[i - 1].isWhitespace()) i--
            while (i > 0 && !before[i - 1].isWhitespace()) i--
            val toDelete = before.length - i
            if (toDelete > 0) ic.deleteSurroundingText(toDelete, 0)
        }
    }

    private fun startBackspaceRepeat() {
        var delay = 320L
        val runnable = object : Runnable {
            override fun run() {
                if (this@DictationImeService.backspaceMoved) return
                this@DictationImeService.key { deleteBackspace(it) }
                delay = (delay * 0.7).toLong().coerceAtLeast(25L)
                this@DictationImeService.backspaceRepeat = this
                this@DictationImeService.main.postDelayed(this, delay)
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

    private fun commitText(text: String) {
        key { it.commitText(text, 1) }
    }

    private fun commitWithAutoSpace(text: String) {
        key { ic ->
            ic.commitText(text, 1)
            // auto-space after punctuation
            if (text in listOf(".", "،", "؟", "!", ":", "؛")) {
                ic.commitText(" ", 1)
            }
        }
    }

    private fun moveCursor(delta: Int) {
        key { ic ->
            val sel = ic.getSelectedText(0)
            val before = ic.getTextBeforeCursor(4096, 0)?.toString() ?: ""
            val after = ic.getTextAfterCursor(4096, 0)?.toString() ?: ""
            val cur = before.length
            val newPos = (cur + delta).coerceIn(0, before.length + after.length)
            ic.setSelection(newPos, newPos)
        }
    }

    private fun openAppForMic() {
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra("request_mic", true)
        }
        try { startActivity(intent) } catch (e: Exception) { Log.e(tag, "E/ime: open app failed: $e") }
    }

    private fun modelsDir(): File = File(getDir("flutter", Context.MODE_PRIVATE), "models")
    private fun dataDir(): File = getDir("flutter", Context.MODE_PRIVATE)

    private fun currentLang(): String {
        return try {
            val f = File(dataDir(), "settings.json")
            if (!f.isFile) return "fa"
            JSONObject(f.readText()).optString("lang", "fa").ifBlank { "fa" }
        } catch (_: Throwable) { "fa" }
    }

    private fun hasMicPermission(): Boolean =
        checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private fun modelsReady(lang: String): Boolean {
        val dir = modelsDir()
        return File(dir, "$lang.tzf").isFile && File(dir, "silero_vad.onnx").isFile
    }

    private fun onMicClick() {
        if (busy) return
        if (recording.get()) stopDictation(commit = true) else startDictation()
    }

    private fun setBusy(value: Boolean) {
        busy = value
        main.post { updateUi(null, null) }
    }

    // ---------- dictation core (unchanged logic) ----------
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
                    if (ptr == 0L) throw IllegalStateException(DictationNative.lastError())
                    enginePtr = ptr
                    engineLang = lang
                }
                if (cancelRequested.get()) { main.post { setBusy(false) }; return@thread }
                val session = DictationNative.start(enginePtr)
                if (session == 0L) throw IllegalStateException(DictationNative.lastError())
                sessionPtr = session

                val minBuf = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
                if (minBuf <= 0) throw IllegalStateException("AudioRecord not supported")
                val rec = AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, 16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf * 2, 4096))
                audioRecord = rec
                if (rec.state != AudioRecord.STATE_INITIALIZED) throw IllegalStateException("microphone is busy or not available")
                rec.startRecording()
                recording.set(true)
                busy = false
                main.post { updateUi(null, null) }

                val shorts = ShortArray(1600)
                while (recording.get() && !cancelRequested.get()) {
                    val n = try { rec.read(shorts, 0, shorts.size) } catch (e: Exception) { if (recording.get()) throw e else 0 }
                    if (n > 0) {
                        val samples = FloatArray(n)
                        for (i in 0 until n) samples[i] = shorts[i] / 32768f
                        val state = DictationNative.push(sessionPtr, samples) ?: throw IllegalStateException(DictationNative.lastError())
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

                try { rec.stop() } catch (_: Throwable) {}
                try { rec.release() } catch (_: Throwable) {}
                audioRecord = null

                val finalText = DictationNative.stop(sessionPtr)?.trim() ?: ""
                DictationNative.freeSession(sessionPtr)
                sessionPtr = 0L
                recording.set(false)

                main.post { finishDictation(finalText); setBusy(false) }
            } catch (e: Throwable) {
                Log.e(tag, "E/ime: dictation failed: $e")
                try { audioRecord?.stop() } catch (_: Throwable) {}
                try { audioRecord?.release() } catch (_: Throwable) {}
                audioRecord = null
                if (sessionPtr != 0L) {
                    try { DictationNative.freeSession(sessionPtr) } catch (_: Throwable) {}
                    sessionPtr = 0L
                }
                recording.set(false)
                main.post { clearComposing(); updateUi("خطا: ${e.message ?: e.toString()}", ""); setBusy(false) }
            }
        }
    }

    private fun stopDictation(commit: Boolean) {
        if (!recording.get()) return
        busy = true
        if (!commit) cancelRequested.set(true)
        updateUi("در حال پردازش…", joinText(sessionCommitted, sessionPartial))
        recording.set(false)
        try { audioRecord?.stop() } catch (_: Throwable) {}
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
        if (!committed.startsWith(committedInField)) committedInField = ""
        val delta = committed.substring(committedInField.length)
        if (delta.isEmpty()) return
        committing = true
        try {
            val toCommit = if (committedInField.isEmpty()) fieldPrefix + delta else delta
            ic.commitText(toCommit, 1)
        } finally { committing = false }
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
            } finally { committing = false }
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
        try { ic.setComposingText("", 1); ic.finishComposingText() } finally { committing = false }
        lastComposingLen = 0
        lastComposingText = null
    }

    // ---------- clipboard ----------
    private fun refreshSuggestion() {
        val bar = suggestionBar ?: return
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val desc = cm.primaryClipDescription
        val hasImage = desc?.hasMimeType("image/*") == true
        val text = if (!hasImage) {
            val clip = cm.primaryClip
            clip?.getItemAt(0)?.text?.toString()?.trim()
        } else null
        if (hasImage) {
            suggestionText?.text = "تصویر در کلیپ‌بورد — برای پیست بزنید"
            bar.visibility = View.VISIBLE
            bar.tag = "image"
        } else if (!text.isNullOrEmpty()) {
            val preview = if (text.length > 40) text.substring(0, 40) + "…" else text
            suggestionText?.text = "کلیپ‌بورد: $preview"
            bar.visibility = View.VISIBLE
            bar.tag = "text"
        } else {
            bar.visibility = View.GONE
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
                        // fallback: paste as text if possible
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
        statusView?.text = status ?: statusText()
        micButton?.apply {
            if (recording.get()) {
                text = "⏹  توقف"
                background = rounded(danger(), 14)
                setTextColor(Color.WHITE)
                isEnabled = true
            } else {
                text = if (busy) "در حال آماده‌سازی…" else "🎤  شروع دیکته"
                background = rounded(if (busy) Color.parseColor("#334155") else accent(), 14)
                setTextColor(if (busy) Color.parseColor("#CBD5E1") else Color.parseColor("#06121C"))
                isEnabled = !busy
            }
        }
        editButtons.forEach { it.isEnabled = !busy && !recording.get(); it.alpha = if (it.isEnabled) 1f else 0.4f }
        if (preview != null) {
            if (preview.isEmpty()) {
                previewView?.text = "متن دیکته این‌جا نمایش داده می‌شود"
                previewView?.setTextColor(textMuted())
            } else {
                val committedLen = if (sessionPartial.isEmpty()) preview.length else (preview.length - sessionPartial.length - 1).coerceAtLeast(0)
                val sp = SpannableStringBuilder(preview)
                if (committedLen < preview.length) {
                    sp.setSpan(ForegroundColorSpan(Color.parseColor("#F2B45C")), committedLen, preview.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
                previewView?.setTextColor(textPrimary())
                previewView?.text = sp
            }
        }
        refreshSuggestion()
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
        if (recording.get() || busy) stopDictation(commit = true)
        super.onFinishInputView(finishingInput)
    }

    override fun onUpdateSelection(oldSelStart: Int, oldSelEnd: Int, newSelStart: Int, newSelEnd: Int, candidatesStart: Int, candidatesEnd: Int) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        if (!committing && !recording.get() && lastComposingText != null) {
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
        try { audioRecord?.stop() } catch (_: Throwable) {}
        try { audioRecord?.release() } catch (_: Throwable) {}
        val t = audioThread
        if (t != null && t !== Thread.currentThread()) {
            try { t.join(1500) } catch (_: InterruptedException) {}
        }
        if (t != null && t.isAlive) { super.onDestroy(); return }
        if (sessionPtr != 0L) {
            try { DictationNative.freeSession(sessionPtr) } catch (_: Throwable) {}
            sessionPtr = 0L
        }
        if (enginePtr != 0L) {
            try { DictationNative.freeEngine(enginePtr) } catch (_: Throwable) {}
            enginePtr = 0L
        }
        super.onDestroy()
    }
}

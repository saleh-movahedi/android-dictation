package com.example.system_dictation

import android.Manifest
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.content.pm.PackageManager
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
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputContentInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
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
    private var micButton: ImageButton? = null
    private var modeKey: Button? = null
    private var spaceKey: Button? = null
    private var clipboardPanel: LinearLayout? = null
    private var clipHistButton: ImageButton? = null
    private var fullContent: LinearLayout? = null
    private var miniBar: LinearLayout? = null
    private var miniPreviewView: TextView? = null
    private var miniMicButton: ImageButton? = null
    private var miniBackspaceButton: Button? = null
    private var miniEnterButton: Button? = null
    private var minimized = false
    private var backspaceButton: Button? = null
    private var enterButton: Button? = null
    private var clipboardItemsContainer: LinearLayout? = null
    private var numbersContainer: LinearLayout? = null
    private var symbolsContainer1: LinearLayout? = null
    private var symbolsContainer2: LinearLayout? = null
    private val keyButtons = mutableListOf<Button>()
    private val clipHistory = mutableListOf<ClipItem>()
    private var layoutMode = 0

    private data class ClipItem(
        val text: String? = null,
        val uri: String? = null,
        val isImage: Boolean = false
    )
    private var clipListener: ClipboardManager.OnPrimaryClipChangedListener? = null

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
        registerClipListener()
        Log.i(tag, "I/ime: service created")
    }

    private fun registerClipListener() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val l = ClipboardManager.OnPrimaryClipChangedListener {
                addCurrentClip(cm)
                main.post {
                    refreshSuggestion()
                    if (clipboardPanel?.visibility == View.VISIBLE) rebuildClipboardPanel()
                }
            }
            cm.addPrimaryClipChangedListener(l)
            clipListener = l
        } catch (_: Throwable) {
        }
    }

    private fun seedClipHistory() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            addCurrentClip(cm)
        } catch (_: Throwable) {
        }
    }

    private fun addCurrentClip(cm: ClipboardManager) {
        try {
            val clip = cm.primaryClip ?: return
            val desc = cm.primaryClipDescription
            val item = if (desc?.hasMimeType("image/*") == true) {
                val uri = clip.getItemAt(0).uri?.toString()
                if (uri.isNullOrEmpty()) null else ClipItem(uri = uri, isImage = true)
            } else {
                val text = clip.getItemAt(0).text?.toString()?.trim()
                if (text.isNullOrEmpty()) null else ClipItem(text = text)
            } ?: return
            clipHistory.removeAll {
                if (item.isImage) it.isImage && it.uri == item.uri
                else !it.isImage && it.text == item.text
            }
            clipHistory.add(0, item)
            if (clipHistory.size > 12) clipHistory.removeAt(clipHistory.lastIndex)
        } catch (_: Throwable) {
        }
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
            setPadding(dp(8), dp(4), dp(8), dp(4))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(40)
            ).apply { marginStart = dp(4); marginEnd = dp(4) }
        }

    private fun keyButton(text: String, bg: Int, fg: Int, size: Float = 15f): Button =
        Button(this).apply {
            this.text = text
            isAllCaps = false
            textSize = size
            setTextColor(fg)
            background = rounded(bg, 10)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(2), dp(2), dp(2), dp(2))
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f).apply {
                marginStart = dp(3); marginEnd = dp(3); topMargin = dp(2); bottomMargin = dp(2)
            }
        }

    override fun onCreateInputView(): View {
        keyButtons.clear()
        seedClipHistory()
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0C1015"))
            setPadding(dp(8), dp(6), dp(8), dp(8))
        }
        val full = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutDirection = View.LAYOUT_DIRECTION_RTL
        }
        fullContent = full

        // Top bar: title, open app, hide keyboard.
        val top = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = label("دیکتهٔ آفلاین", 13, Color.parseColor("#E9F0F7"), true)
        top.addView(title, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val openApp = smallButton("برنامه", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        openApp.setOnClickListener { openAppForMic() }
        top.addView(openApp)
        val minimize = smallButton("کوچک", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        minimize.setOnClickListener { setMinimized(true) }
        top.addView(minimize)
        val close = smallButton("بستن", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        close.setOnClickListener { requestHideSelf(0) }
        top.addView(close)
        full.addView(top)

        // Tool row: mic and clipboard history button on the physical right side.
        val toolRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL or Gravity.RIGHT
        }
        micButton = ImageButton(this).apply {
            setImageResource(R.drawable.ic_mic)
            background = rounded(Color.parseColor("#2DD4A7"), 14)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            layoutParams = LinearLayout.LayoutParams(dp(96), dp(44)).apply {
                marginStart = dp(4); marginEnd = dp(4)
            }
            setOnClickListener { onMicClick() }
        }
        clipHistButton = ImageButton(this).apply {
            setImageResource(R.drawable.ic_clipboard)
            background = rounded(Color.parseColor("#151B24"), 10)
            setPadding(dp(8), dp(4), dp(8), dp(4))
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40)).apply {
                marginStart = dp(4); marginEnd = dp(4)
            }
            visibility = View.GONE
            setOnClickListener { toggleClipboardPanel() }
        }
        toolRow.addView(clipHistButton)
        toolRow.addView(micButton)
        full.addView(toolRow, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ).apply { topMargin = dp(6) })

        // Clipboard history panel (hidden by default).
        clipboardPanel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(Color.parseColor("#151B24"), 10)
            setPadding(dp(8), dp(6), dp(8), dp(6))
            visibility = View.GONE
        }
        val clipHeader = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        clipHeader.addView(label("کلیپ‌بورد", 12, Color.parseColor("#E9F0F7"), true),
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val clearClip = smallButton("پاک کردن", Color.parseColor("#1F2630"), Color.parseColor("#F2B45C"))
        clearClip.setOnClickListener { clipHistory.clear(); rebuildClipboardPanel() }
        clipHeader.addView(clearClip)
        clipboardPanel!!.addView(clipHeader)
        val scroll = ScrollView(this).apply { isFillViewport = true }
        clipboardItemsContainer = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.TOP
        }
        scroll.addView(clipboardItemsContainer, FrameLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ))
        clipboardPanel!!.addView(scroll, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(150)
        ))
        full.addView(clipboardPanel, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ).apply { topMargin = dp(4); bottomMargin = dp(4) })

        // Live preview.
        previewView = TextView(this).apply {
            textSize = 14f
            setTextColor(Color.parseColor("#5B6775"))
            gravity = Gravity.CENTER_VERTICAL or Gravity.START
            textDirection = View.TEXT_DIRECTION_RTL
            background = rounded(Color.parseColor("#151B24"), 12)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            text = "برای دیکته روی میکروفون بزنید"
        }
        full.addView(previewView, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(50)
        ).apply { topMargin = dp(6); bottomMargin = dp(6) })

        // Mode containers: symbols pages + numeric (T9-style) pad.
        symbolsContainer1 = buildSymbolsContainer(symbolsPage1())
        symbolsContainer2 = buildSymbolsContainer(symbolsPage2())
        numbersContainer = buildNumbersContainer()
        full.addView(symbolsContainer1)
        full.addView(symbolsContainer2)
        full.addView(numbersContainer)
        symbolsContainer2!!.visibility = View.GONE
        numbersContainer!!.visibility = View.GONE

        // Bottom row: mode key + space + right column (backspace/enter) + keyboard switch.
        val bottomRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        modeKey = smallButton("123", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        modeKey?.setOnClickListener { cycleMode() }
        bottomRow.addView(modeKey)
        spaceKey = smallButton("فاصله", Color.parseColor("#151B24"), Color.parseColor("#E9F0F7")).apply {
            textSize = 13f
            layoutParams = LinearLayout.LayoutParams(0, dp(44), 1f).apply {
                marginStart = dp(5); marginEnd = dp(5)
            }
        }
        spaceKey?.setOnTouchListener { _, e -> handleSpaceTouch(e) }
        bottomRow.addView(spaceKey)
        val switchIme = ImageButton(this).apply {
            setImageResource(R.drawable.ic_keyboard)
            background = rounded(Color.parseColor("#151B24"), 10)
            setPadding(dp(8), dp(4), dp(8), dp(4))
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40)).apply {
                marginStart = dp(4); marginEnd = dp(4)
            }
        }
        switchIme.setOnClickListener {
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
            imm.showInputMethodPicker()
        }
        bottomRow.addView(switchIme)
        val rightCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
        }
        val backspace = Button(this).apply {
            backspaceButton = this
            text = ""
            isAllCaps = false
            background = rounded(Color.parseColor("#2DD4A7"), 10)
            setCompoundDrawablesWithIntrinsicBounds(R.drawable.ic_backspace, 0, 0, 0)
            compoundDrawableTintList = ColorStateList.valueOf(Color.parseColor("#06121C"))
            compoundDrawablePadding = dp(0)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(6), dp(2), dp(6), dp(2))
            layoutParams = LinearLayout.LayoutParams(dp(64), dp(44)).apply {
                marginStart = dp(5); marginEnd = dp(5); bottomMargin = dp(2)
            }
        }
        backspace.setOnTouchListener { v, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    editKey { deleteBackspace(it) }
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
        rightCol.addView(backspace)
        val enter = Button(this).apply {
            enterButton = this
            text = ""
            isAllCaps = false
            background = rounded(Color.parseColor("#2DD4A7"), 10)
            setCompoundDrawablesWithIntrinsicBounds(R.drawable.ic_enter, 0, 0, 0)
            compoundDrawableTintList = ColorStateList.valueOf(Color.parseColor("#06121C"))
            compoundDrawablePadding = dp(0)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(6), dp(2), dp(6), dp(2))
            layoutParams = LinearLayout.LayoutParams(dp(64), dp(44)).apply {
                marginStart = dp(5); marginEnd = dp(5); topMargin = dp(2)
            }
        }
        enter.setOnClickListener {
            editKey { it.commitText("\n", 1) }
        }
        rightCol.addView(enter)
        bottomRow.addView(rightCol)
        full.addView(bottomRow, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ).apply { topMargin = dp(6) })

        statusView = label("", 10, Color.parseColor("#8C99A8")).apply {
            gravity = Gravity.CENTER_HORIZONTAL
        }
        full.addView(statusView, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ))
        root.addView(full)

        // Compact bar shown when the keyboard is minimized. The IME stays
        // bound to the text field, so speech still commits to the other app.
        // It has its own processing box, backspace and newline keys.
        miniBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
        }
        miniPreviewView = TextView(this).apply {
            textSize = 14f
            setTextColor(Color.parseColor("#5B6775"))
            gravity = Gravity.CENTER_VERTICAL or Gravity.START
            textDirection = View.TEXT_DIRECTION_RTL
            background = rounded(Color.parseColor("#151B24"), 12)
            setPadding(dp(10), dp(4), dp(10), dp(4))
            text = "برای دیکته روی میکروفون بزنید"
        }
        miniBar!!.addView(miniPreviewView, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, dp(38)
        ).apply { bottomMargin = dp(4) })
        val miniRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL or Gravity.RIGHT
        }
        miniRow.addView(label("دیکته", 13, Color.parseColor("#E9F0F7"), true),
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val expand = smallButton("باز کردن", Color.parseColor("#151B24"), Color.parseColor("#9AA7B5"))
        expand.setOnClickListener { setMinimized(false) }
        miniRow.addView(expand)
        miniBackspaceButton = Button(this).apply {
            text = ""
            isAllCaps = false
            background = rounded(Color.parseColor("#2DD4A7"), 10)
            setCompoundDrawablesWithIntrinsicBounds(R.drawable.ic_backspace, 0, 0, 0)
            compoundDrawableTintList = ColorStateList.valueOf(Color.parseColor("#06121C"))
            compoundDrawablePadding = dp(0)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(6), dp(2), dp(6), dp(2))
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(44)).apply {
                marginStart = dp(4); marginEnd = dp(4)
            }
        }
        miniBackspaceButton!!.setOnTouchListener { v, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    editKey { deleteBackspace(it) }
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
        miniRow.addView(miniBackspaceButton)
        miniEnterButton = Button(this).apply {
            text = ""
            isAllCaps = false
            background = rounded(Color.parseColor("#2DD4A7"), 10)
            setCompoundDrawablesWithIntrinsicBounds(R.drawable.ic_enter, 0, 0, 0)
            compoundDrawableTintList = ColorStateList.valueOf(Color.parseColor("#06121C"))
            compoundDrawablePadding = dp(0)
            minWidth = 0
            minimumWidth = 0
            setPadding(dp(6), dp(2), dp(6), dp(2))
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(44)).apply {
                marginStart = dp(4); marginEnd = dp(4)
            }
        }
        miniEnterButton!!.setOnClickListener {
            editKey { it.commitText("\n", 1) }
        }
        miniRow.addView(miniEnterButton)
        miniMicButton = ImageButton(this).apply {
            setImageResource(R.drawable.ic_mic)
            background = rounded(Color.parseColor("#2DD4A7"), 14)
            setPadding(dp(8), dp(6), dp(8), dp(6))
            layoutParams = LinearLayout.LayoutParams(dp(80), dp(44)).apply {
                marginStart = dp(4); marginEnd = dp(4)
            }
            setOnClickListener { onMicClick() }
        }
        miniRow.addView(miniMicButton)
        miniBar!!.addView(miniRow, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ))
        root.addView(miniBar, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT
        ))

        switchMode(0)
        updateUi("برای دیکته روی میکروفون بزنید", "")
        refreshSuggestion()
        return root
    }

    private fun buildNumbersContainer(): LinearLayout {
        // T9-style 3x4 numeric keypad.
        val rows = listOf(
            listOf("1", "2", "3"),
            listOf("4", "5", "6"),
            listOf("7", "8", "9"),
            listOf(".", "0", "-")
        )
        return buildKeyGrid(rows)
    }

    private fun symbolsPage1(): List<List<String>> = listOf(
        listOf(".", ",", "؟", "!", ";", ":"),
        listOf("(", ")", "\"", "'", "@", "#"),
        listOf("&", "*", "-", "+", "=", "/")
    )

    private fun symbolsPage2(): List<List<String>> = listOf(
        listOf("$", "%", "^", "_", "~", "`"),
        listOf("[", "]", "{", "}", "\\", "|"),
        listOf("<", ">", "،", "؛", "«", "»")
    )

    private fun buildSymbolsContainer(rows: List<List<String>>): LinearLayout =
        buildKeyGrid(rows)

    private fun buildKeyGrid(rows: List<List<String>>): LinearLayout {
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
        }
        for (row in rows) {
            val r = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER
            }
            for (k in row) {
                val b = keyButton(k, Color.parseColor("#232A33"), Color.parseColor("#E9F0F7"))
                b.setOnClickListener {
                    if (k == "فاصله") key { it.commitText(" ", 1) } else key { commitWithAutoSpace(k) }
                }
                keyButtons.add(b)
                r.addView(b)
            }
            container.addView(r)
        }
        return container
    }

    private fun setMinimized(value: Boolean) {
        minimized = value
        fullContent?.visibility = if (value) View.GONE else View.VISIBLE
        miniBar?.visibility = if (value) View.VISIBLE else View.GONE
        updateKeypadVisibility()
    }

    private fun toggleClipboardPanel() {
        val p = clipboardPanel ?: return
        p.visibility = if (p.visibility == View.VISIBLE) View.GONE else View.VISIBLE
        if (p.visibility == View.VISIBLE) rebuildClipboardPanel()
        updateKeypadVisibility()
    }

    /// Hide the symbol/number keypad while the clipboard panel is open,
    /// so the third-party app stays visible.
    private fun updateKeypadVisibility() {
        val hide = clipboardPanel?.visibility == View.VISIBLE
        symbolsContainer1?.visibility = if (!hide && layoutMode == 0) View.VISIBLE else View.GONE
        numbersContainer?.visibility = if (!hide && layoutMode == 1) View.VISIBLE else View.GONE
        symbolsContainer2?.visibility = if (!hide && layoutMode == 2) View.VISIBLE else View.GONE
    }

    private fun rebuildClipboardPanel() {
        val c = clipboardItemsContainer ?: return
        c.removeAllViews()
        if (clipHistory.isEmpty()) {
            c.addView(label("خالی", 12, Color.parseColor("#5B6775")))
            return
        }
        // Staggered two-column layout: each tile keeps its own height.
        val colA = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val colB = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        var hA = 0
        var hB = 0
        for (item in clipHistory) {
            val tile = buildClipTile(item)
            val lp = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { topMargin = dp(5); bottomMargin = dp(5) }
            if (hA <= hB) {
                colA.addView(tile, lp)
                hA += estimateTileHeight(item)
            } else {
                colB.addView(tile, lp)
                hB += estimateTileHeight(item)
            }
        }
        c.addView(colA, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
            marginEnd = dp(5)
        })
        c.addView(colB, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
            marginStart = dp(5)
        })
    }

    private fun estimateTileHeight(item: ClipItem): Int {
        if (item.isImage) return dp(104)
        val len = item.text?.length ?: 0
        val charsPerLine = 22
        val lines = ((len + charsPerLine - 1) / charsPerLine).coerceAtLeast(1)
        return lines * dp(20) + dp(26)
    }

    private fun buildClipTile(item: ClipItem): View {
        val tile = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(Color.parseColor("#1F2630"), 10)
            setPadding(dp(8), dp(7), dp(8), dp(7))
            isClickable = true
            setOnClickListener {
                insertClipItem(item)
                clipboardPanel?.visibility = View.GONE
                updateKeypadVisibility()
            }
        }
        if (item.isImage) {
            val iv = ImageView(this).apply {
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, dp(88)
                )
                scaleType = ImageView.ScaleType.CENTER_CROP
                setBackgroundColor(Color.parseColor("#151B24"))
                contentDescription = "تصویر کلیپ‌بورد"
            }
            try {
                val uri = Uri.parse(item.uri)
                iv.setImageURI(uri)
            } catch (_: Throwable) {
            }
            tile.addView(iv)
        } else {
            val tv = label(item.text ?: "", 12, Color.parseColor("#E9F0F7"))
            tv.layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
            tile.addView(tv)
        }
        return tile
    }

    private fun insertClipItem(item: ClipItem) {
        if (item.isImage) {
            val uriStr = item.uri ?: return
            key { ic ->
                try {
                    val uri = Uri.parse(uriStr)
                    val info = InputContentInfo(uri, ClipDescription("image", arrayOf("image/*")), null)
                    ic.commitContent(info, 0, null)
                } catch (e: Throwable) {
                    Log.e(tag, "E/ime: commitContent failed: $e")
                }
            }
        } else {
            val t = item.text
            if (!t.isNullOrEmpty()) key { it.commitText(t, 1) }
        }
    }

    private fun cycleMode() {
        val next = (layoutMode + 1) % 3
        switchMode(next)
    }

    private fun switchMode(mode: Int) {
        layoutMode = mode
        updateKeypadVisibility()
        spaceKey?.visibility = View.VISIBLE
        modeKey?.text = when (mode) {
            0 -> "123"
            1 -> "#+="
            else -> "=<"
        }
    }

    private var spaceDownX = 0f
    private var spaceMoved = false
    private var spaceLongTriggered = false
    private var spaceLongRunnable: Runnable? = null

    private fun handleSpaceTouch(e: MotionEvent): Boolean {
        when (e.action) {
            MotionEvent.ACTION_DOWN -> {
                spaceDownX = e.x
                spaceMoved = false
                spaceLongTriggered = false
                val r = Runnable {
                    spaceLongTriggered = true
                    key { it.commitText(".", 1); it.commitText(" ", 1) }
                }
                spaceLongRunnable = r
                main.postDelayed(r, 450L)
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                if (Math.abs(e.x - spaceDownX) > dp(24)) {
                    spaceMoved = true
                    spaceLongRunnable?.let { main.removeCallbacks(it) }
                }
                return true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                spaceLongRunnable?.let { main.removeCallbacks(it) }
                spaceLongRunnable = null
                if (spaceLongTriggered) {
                    // already handled
                } else if (spaceMoved) {
                    val delta = e.x - spaceDownX
                    val steps = (Math.abs(delta) / dp(30)).toInt().coerceAtLeast(1).coerceAtMost(12)
                    moveCursor(if (delta < 0) -steps else steps)
                } else {
                    key { it.commitText(" ", 1) }
                }
                return true
            }
            else -> return false
        }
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
                editKey { deleteBackspace(it) }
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

    /// All keys stay usable while recording, so the user can insert numbers,
    /// symbols or edit text during dictation. Only the short processing step
    /// blocks input.
    private fun key(action: (InputConnection) -> Unit) {
        if (busy) return
        val ic = currentInputConnection ?: return
        action(ic)
    }

    private fun editKey(action: (InputConnection) -> Unit) = key(action)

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
        updateUi("در حال پردازش…", sessionPartial)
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

    private fun showLive(committed: String, partial: String) {
        // Finalized words go to the destination field; the preview box only
        // shows the text that is still being processed (in yellow).
        commitFinalized(committed)
        updateUi(null, partial)
    }

    private fun commitFinalized(committed: String) {
        if (committed.isEmpty()) return
        val ic = currentInputConnection ?: return
        if (committed == committedInField) return
        if (!committed.startsWith(committedInField)) {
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
        sessionCommitted = ""
        sessionPartial = ""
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
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val desc = cm.primaryClipDescription
        val hasImage = desc?.hasMimeType("image/*") == true
        val text = if (!hasImage) cm.primaryClip?.getItemAt(0)?.text?.toString()?.trim() else null
        val hasData = hasImage || !text.isNullOrEmpty()
        clipHistButton?.visibility = if (hasData) View.VISIBLE else View.GONE
        if (!hasData) {
            clipboardPanel?.visibility = View.GONE
            updateKeypadVisibility()
        }
    }

    private fun updateUi(status: String?, preview: String?) {
        refreshSuggestion()
        statusView?.text = status ?: statusText()
        listOf(micButton, miniMicButton).forEach { btn ->
            btn?.apply {
                if (recording.get()) {
                    setImageResource(R.drawable.ic_stop)
                    background = rounded(Color.parseColor("#E11D48"), 14)
                    isEnabled = true
                } else {
                    setImageResource(R.drawable.ic_mic)
                    background = rounded(
                        if (busy) Color.parseColor("#334155") else Color.parseColor("#2DD4A7"),
                        14
                    )
                    isEnabled = !busy
                }
            }
        }
        // Keep every key active while recording. Only the short processing
        // step disables them.
        val enabled = !busy
        keyButtons.forEach { it.isEnabled = enabled; it.alpha = if (enabled) 1f else 0.4f }
        listOf(backspaceButton, enterButton, miniBackspaceButton, miniEnterButton).forEach {
            it?.isEnabled = enabled
            it?.alpha = if (enabled) 1f else 0.4f
        }
        if (preview != null) {
            renderPreview(previewView, preview)
            renderPreview(miniPreviewView, preview)
        }
    }

    /// Show processing text in yellow; an empty box shows a short hint.
    private fun renderPreview(view: TextView?, text: String) {
        if (view == null) return
        val t = text.trim()
        if (t.isEmpty()) {
            view.text = when {
                recording.get() -> "در حال شنیدن…"
                busy -> "در حال پردازش…"
                else -> "برای دیکته روی میکروفون بزنید"
            }
            view.setTextColor(Color.parseColor("#5B6775"))
        } else {
            view.text = t
            view.setTextColor(Color.parseColor("#F2B45C"))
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
        try { clipListener?.let { (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).removePrimaryClipChangedListener(it) } } catch (_: Throwable) {}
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

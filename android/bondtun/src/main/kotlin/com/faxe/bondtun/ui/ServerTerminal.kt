package com.faxe.bondtun.ui

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.Base64
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONObject
import serverctl.Client
import serverctl.Stream
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import kotlin.concurrent.thread

/**
 * Bondtun's terminal page (terminal/terminal.html) joined to something running
 * on the server: the shell, or a button's output ([button], view only).
 */
@SuppressLint("SetJavaScriptEnabled", "ViewConstructor")
class ServerTerminal(ctx: Context, private val client: Client, private val button: String?) : WebView(ctx) {
    private val main = Handler(Looper.getMainLooper())
    private val typing = Executors.newSingleThreadExecutor()
    /** One piece of output at a time: the next is read once this one is on screen. */
    private val shown = Semaphore(0)
    private var started = false
    @Volatile private var stopped = false
    @Volatile private var stream: Stream? = null

    init {
        setBackgroundColor(0xFF0E1116.toInt())
        settings.javaScriptEnabled = true
        settings.allowFileAccess = false
        settings.allowContentAccess = false
        settings.blockNetworkLoads = true
        // the page only ever shows itself
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true

            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                stop()
                return true
            }
        }
        addJavascriptInterface(Host(), "BondtunHost")
        val page = ctx.assets.open("terminal.html").bufferedReader().use { it.readText() }
        loadDataWithBaseURL(null, page, "text/html", "utf-8", null)
    }

    /** Letters go through as they are typed: no suggestions, no autocorrect. */
    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection? {
        val c = super.onCreateInputConnection(outAttrs)
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or
            InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = outAttrs.imeOptions or EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI
        return c
    }

    fun stop() {
        if (stopped) return
        stopped = true
        val s = stream
        runCatching { typing.execute { s?.close() } }
        typing.shutdown()
        shown.release()
    }

    private fun js(call: String, text: String) {
        if (!stopped) evaluateJavascript("bt.$call(${JSONObject.quote(text)})", null)
    }

    private inner class Host {
        // called on a thread of the web view's
        @JavascriptInterface
        fun post(text: String) {
            val m = JSONObject(text)
            when (m.getString("t")) {
                "ack" -> shown.release()
                "in" -> {
                    val s = stream ?: return
                    val d = Base64.decode(m.getString("d"), Base64.DEFAULT)
                    runCatching { typing.execute { runCatching { s.write(d) } } }
                }
                "size" -> main.post { size(m.getLong("c"), m.getLong("r")) }
                "copy" -> main.post { copyText(context, "Bondtun server", m.getString("d")) }
                "paste" -> main.post { clipboardText(context)?.let { js("paste", it) } }
                "keyboard" -> main.post {
                    requestFocus()
                    context.getSystemService(InputMethodManager::class.java)?.showSoftInput(this@ServerTerminal, 0)
                }
            }
        }
    }

    private fun size(cols: Long, rows: Long) {
        if (stopped) return
        val s = stream
        if (s != null) {
            if (button == null) runCatching { typing.execute { s.resize(cols, rows) } }
            return
        }
        if (started) return
        started = true
        if (button != null) evaluateJavascript("bt.view()", null)
        thread(name = "bondtun-server") { run(cols, rows) }
    }

    private fun run(cols: Long, rows: Long) {
        val s = try {
            if (button != null) client.run(button) else client.shell(cols, rows)
        } catch (e: Exception) {
            main.post { js("end", "Couldn't start: ${e.message}") }
            return
        }
        stream = s
        if (stopped) {
            s.close()
            return
        }
        while (true) {
            val d = try {
                s.read()
            } catch (e: Exception) {
                break
            }
            val text = Base64.encodeToString(d, Base64.NO_WRAP)
            main.post { js("out", text) }
            shown.acquireUninterruptibly()
        }
        val why = s.result()
        main.post { js("end", if (why.isEmpty()) "— finished —" else "— $why —") }
    }
}

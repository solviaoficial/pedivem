package com.solvia.pedivem.pos

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.view.WindowManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import org.json.JSONObject

/**
 * Pedivem na maquininha: abre o painel do garçom (o mesmo do site) e
 * entrega para ele a função de cobrar no cartão/Pix da própria maquininha.
 */
class MainActivity : AppCompatActivity(), PosSink {

    private lateinit var web: WebView
    private lateinit var pos: Pos
    private val panel: Uri = Uri.parse(BuildConfig.PANEL_URL)
    private val prefs by lazy { getSharedPreferences("pedivem_pos", Context.MODE_PRIVATE) }
    @Volatile private var pageReady = false

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        pos = Pos(this, this)
        web = WebView(this)
        setContentView(web)

        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            mediaPlaybackRequiresUserGesture = false
            userAgentString = "$userAgentString PedivemPOS/${BuildConfig.VERSION_NAME} (${BuildConfig.VENDOR})"
        }
        web.addJavascriptInterface(Bridge(), "PedivemPOS")
        web.webChromeClient = WebChromeClient()
        web.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, req: WebResourceRequest): Boolean {
                val u = req.url
                if (u.host == panel.host) return false
                // Links de fora (WhatsApp, mapas...) abrem fora do app; a ponte de pagamento fica só no Pedivem.
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, u)) }
                return true
            }

            override fun onPageFinished(view: WebView, url: String) {
                pageReady = Uri.parse(url).host == panel.host
                if (pageReady) deliverPending()
            }

            override fun onReceivedError(view: WebView, req: WebResourceRequest, err: WebResourceError) {
                if (req.isForMainFrame) {
                    pageReady = false
                    view.loadDataWithBaseURL(
                        null,
                        """<html><body style="font-family:sans-serif;text-align:center;padding:48px 24px;color:#0b4a56">
                        <h2>Sem internet</h2><p>A maquininha não conseguiu abrir o Pedivem.<br>Confira o Wi-Fi ou o chip.</p>
                        <button style="font-size:18px;padding:14px 28px;border-radius:14px;border:0;background:#0b4a56;color:#fff"
                        onclick="location.href='${BuildConfig.PANEL_URL}'">Tentar de novo</button></body></html>""",
                        "text/html", "utf-8", null
                    )
                }
            }
        }

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (web.canGoBack()) web.goBack()
            }
        })

        if (savedInstanceState != null) web.restoreState(savedInstanceState) else web.loadUrl(BuildConfig.PANEL_URL)
        pos.handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        pos.handleIntent(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        web.saveState(outState)
    }

    // ---------- resultado do pagamento → página ----------

    override fun event(message: String) {
        val js = "window.pvPosEvent&&pvPosEvent(${JSONObject.quote(message)})"
        runOnUiThread { if (pageReady) web.evaluateJavascript(js, null) }
    }

    override fun result(ref: String, ok: Boolean, message: String?, brand: String?, code: String?) {
        val json = JSONObject().apply {
            put("ref", ref); put("ok", ok)
            message?.let { put("message", it) }
            brand?.let { put("brand", it) }
            code?.let { put("code", it) }
        }.toString()
        // Guarda até a página confirmar (ack), para não perder o resultado se o app for reaberto.
        prefs.edit().putString("result", json).apply()
        runOnUiThread { deliverPending() }
    }

    private fun deliverPending() {
        val json = prefs.getString("result", null) ?: return
        if (pageReady) web.evaluateJavascript("window.pvPosResult&&pvPosResult($json)", null)
    }

    /** O que a página do Pedivem enxerga como window.PedivemPOS. */
    inner class Bridge {
        private fun allowed(): Boolean = pageReady

        @JavascriptInterface
        fun vendor(): String = BuildConfig.VENDOR

        @JavascriptInterface
        fun version(): String = BuildConfig.VERSION_NAME

        @JavascriptInterface
        fun charge(payload: String) {
            if (!allowed()) return
            val o = runCatching { JSONObject(payload) }.getOrNull() ?: return
            val ref = o.optString("ref").take(10)
            val amount = o.optInt("amount", 0)
            if (ref.isBlank() || amount <= 0) {
                result(ref.ifBlank { "?" }, false, "Valor inválido.")
                return
            }
            runOnUiThread { pos.charge(ref, amount, o.optString("method", "credito"), o.optString("label")) }
        }

        @JavascriptInterface
        fun takeResult(): String = if (allowed()) prefs.getString("result", "") ?: "" else ""

        @JavascriptInterface
        fun ack(ref: String) {
            val cur = prefs.getString("result", null) ?: return
            if (runCatching { JSONObject(cur).optString("ref") }.getOrNull() == ref) {
                prefs.edit().remove("result").apply()
            }
        }
    }
}

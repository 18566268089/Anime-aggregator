package com.local.animeaggregator.anime_aggregator

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView

class PixivLoginActivity : Activity() {
    companion object {
        const val EXTRA_LOGIN_URL = "login_url"
        const val EXTRA_AUTH_CODE = "auth_code"
    }

    private var webView: WebView? = null
    private var completed = false

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val loginUrl = intent.getStringExtra(EXTRA_LOGIN_URL)
        if (loginUrl.isNullOrBlank()) {
            setResult(RESULT_CANCELED)
            finish()
            return
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0D0F14"))
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
            fitsSystemWindows = true
        }

        // Top Obsidian Header Bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#12151E"))
            val padH = (12 * resources.displayMetrics.density).toInt()
            val padV = (10 * resources.displayMetrics.density).toInt()
            setPadding(padH, padV, padH, padV)
        }

        val closeBtn = Button(this).apply {
            text = "取消"
            setTextColor(Color.parseColor("#A1A1AA"))
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener {
                setResult(RESULT_CANCELED)
                finish()
            }
        }

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            val padStart = (8 * resources.displayMetrics.density).toInt()
            setPadding(padStart, 0, padStart, 0)
        }
        val titleTv = TextView(this).apply {
            text = "登录 Pixiv（自动获取 Token）"
            textSize = 15f
            setTextColor(Color.parseColor("#F4F4F5"))
        }
        val subTv = TextView(this).apply {
            text = "登录成功后会自动拦截回调并保存，无需手动复制"
            textSize = 11f
            setTextColor(Color.parseColor("#A1A1AA"))
        }
        titleCol.addView(titleTv)
        titleCol.addView(subTv)

        topBar.addView(closeBtn)
        topBar.addView(titleCol)

        val progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                (3 * resources.displayMetrics.density).toInt()
            )
        }

        val wv = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                0,
                1f
            )
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.databaseEnabled = true
            settings.useWideViewPort = true
            settings.loadWithOverviewMode = true
            // Use standard Android Chrome mobile UA to avoid WebView login rejections
            settings.userAgentString =
                "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
        }

        CookieManager.getInstance().apply {
            setAcceptCookie(true)
            setAcceptThirdPartyCookies(wv, true)
        }

        wv.webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView?, newProgress: Int) {
                progressBar.progress = newProgress
                progressBar.visibility = if (newProgress >= 100) View.GONE else View.VISIBLE
            }
        }

        wv.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                view: WebView?,
                request: WebResourceRequest?
            ): Boolean {
                val uri = request?.url ?: return false
                return handleCallbackUri(uri)
            }

            @Deprecated("Deprecated in Java")
            override fun shouldOverrideUrlLoading(view: WebView?, url: String?): Boolean {
                if (url.isNullOrBlank()) return false
                return handleCallbackUri(Uri.parse(url))
            }
        }

        root.addView(topBar)
        root.addView(progressBar)
        root.addView(wv)
        setContentView(root)

        webView = wv
        wv.loadUrl(loginUrl)
    }

    private fun handleCallbackUri(uri: Uri): Boolean {
        val scheme = uri.scheme?.lowercase() ?: ""
        val urlStr = uri.toString()
        val isPixivCallback = scheme == "pixiv" ||
            urlStr.contains("callbacks/auth/pixiv")
        if (isPixivCallback) {
            val code = uri.getQueryParameter("code")
            if (!code.isNullOrBlank() && !completed) {
                completed = true
                val data = Intent().apply {
                    putExtra(EXTRA_AUTH_CODE, code)
                }
                setResult(RESULT_OK, data)
                finish()
                return true
            }
            return true
        }
        return false
    }

    override fun onDestroy() {
        webView?.destroy()
        webView = null
        super.onDestroy()
    }
}

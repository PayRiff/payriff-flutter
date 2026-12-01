package com.payriff.flutter

import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import java.lang.ref.WeakReference

/**
 * Observes the requests of webview_flutter's visible 3-D Secure WebView (CONTRACT §16.8, revision 13), which the Dart
 * side names by `AndroidWebViewController.webViewIdentifier`. Android reports neither the bank's `cres` POST to
 * Payriff's gateway callback nor its redirect as a navigation, so the WebView's client is wrapped in an
 * [ObservingWebViewClient]. Main-frame requests, and subframe requests to the callback, go to [send] from a WebView
 * network thread; the plugin passes them to Dart on the main thread.
 *
 * [observe] and [stop] run on the main thread. Only weak references to the WebViews are kept, so a sheet that went
 * away leaves nothing alive here.
 */
internal class ThreeDsRequestObserver(private val send: (id: Long, url: String, isMainFrame: Boolean) -> Unit) {

    private class Entry(val webView: WeakReference<WebView>, val client: ObservingWebViewClient)

    private val observed = HashMap<Long, Entry>()

    /**
     * Wraps the client of [webView], the WebView [id], for the API on [apiHost]. Called before every page load, so a
     * client that webview_flutter replaced since is wrapped again; a client that is wrapped already stays as it is.
     * Returns `false` when this WebView cannot tell its client (no `GET_WEB_VIEW_CLIENT`).
     */
    fun observe(webView: WebView, id: Long, apiHost: String): Boolean {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.GET_WEB_VIEW_CLIENT)) return false
        observed.entries.removeAll { it.value.webView.get() == null }
        val current: WebViewClient = WebViewCompat.getWebViewClient(webView)
        val entry = observed[id]
        if (entry != null && entry.webView.get() === webView && current === entry.client) return true
        // Never a wrapper around a wrapper: each request is reported once.
        val original = if (current is ObservingWebViewClient) current.original else current
        val host = ThreeDsCallback.normalizeHost(apiHost)
        val client = ObservingWebViewClient(original) { request -> report(id, host, request) }
        webView.webViewClient = client
        observed[id] = Entry(WeakReference(webView), client)
        return true
    }

    /** Puts webview_flutter's client back on the WebView [id], unless it was replaced since, and forgets it. */
    fun stop(id: Long) {
        val entry = observed.remove(id) ?: return
        val webView = entry.webView.get() ?: return
        if (WebViewCompat.getWebViewClient(webView) === entry.client) webView.webViewClient = entry.client.original
    }

    /** [stop] for every observed WebView: the plugin left the engine. */
    fun stopAll() {
        for (id in observed.keys.toList()) stop(id)
    }

    /** On a WebView network thread. */
    private fun report(id: Long, apiHost: String, request: WebResourceRequest) {
        val url = request.url?.toString() ?: return
        val isMainFrame = request.isForMainFrame
        if (ThreeDsCallback.shouldReport(url, isMainFrame, apiHost)) send(id, url, isMainFrame)
    }
}

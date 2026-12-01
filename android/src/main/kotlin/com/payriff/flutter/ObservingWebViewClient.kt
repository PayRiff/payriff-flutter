package com.payriff.flutter

import android.annotation.TargetApi
import android.graphics.Bitmap
import android.net.http.SslError
import android.os.Build
import android.os.Message
import android.view.KeyEvent
import android.webkit.ClientCertRequest
import android.webkit.HttpAuthHandler
import android.webkit.RenderProcessGoneDetail
import android.webkit.SafeBrowsingResponse
import android.webkit.SslErrorHandler
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import java.net.URI
import java.net.URLDecoder
import java.util.Locale

/**
 * webview_flutter's [WebViewClient] with one addition (CONTRACT §16.8, revision 13): every request goes to [onRequest]
 * first, from [shouldInterceptRequest]. Android reports neither a POST navigation (the bank's `cres` POST to Payriff's
 * gateway callback) nor its redirect as a navigation, but every request passes through here. Every call, this one
 * included, goes on to [original] unchanged, and so does every answer.
 *
 * [onRequest] runs on a WebView network thread and must not block.
 */
internal class ObservingWebViewClient(
    val original: WebViewClient,
    private val onRequest: (WebResourceRequest) -> Unit,
) : WebViewClient() {

    @Deprecated("Deprecated in Java")
    @Suppress("DEPRECATION")
    override fun shouldOverrideUrlLoading(view: WebView?, url: String?): Boolean =
        original.shouldOverrideUrlLoading(view, url)

    override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean =
        original.shouldOverrideUrlLoading(view, request)

    override fun onPageStarted(view: WebView?, url: String?, favicon: Bitmap?) =
        original.onPageStarted(view, url, favicon)

    override fun onPageFinished(view: WebView?, url: String?) = original.onPageFinished(view, url)

    override fun onLoadResource(view: WebView?, url: String?) = original.onLoadResource(view, url)

    override fun onPageCommitVisible(view: WebView?, url: String?) = original.onPageCommitVisible(view, url)

    @Deprecated("Deprecated in Java")
    @Suppress("DEPRECATION")
    override fun shouldInterceptRequest(view: WebView?, url: String?): WebResourceResponse? =
        original.shouldInterceptRequest(view, url)

    /** Runs on a WebView network thread. Observes only: the answer is [original]'s, normally `null`. */
    override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse? {
        if (request != null) {
            try {
                onRequest(request)
            } catch (e: RuntimeException) {
                // Observing must never break the bank page.
            }
        }
        return original.shouldInterceptRequest(view, request)
    }

    @Deprecated("Deprecated in Java")
    @Suppress("DEPRECATION")
    override fun onTooManyRedirects(view: WebView?, cancelMsg: Message?, continueMsg: Message?) =
        original.onTooManyRedirects(view, cancelMsg, continueMsg)

    @Deprecated("Deprecated in Java")
    @Suppress("DEPRECATION")
    override fun onReceivedError(view: WebView?, errorCode: Int, description: String?, failingUrl: String?) =
        original.onReceivedError(view, errorCode, description, failingUrl)

    override fun onReceivedError(view: WebView?, request: WebResourceRequest?, error: WebResourceError?) =
        original.onReceivedError(view, request, error)

    override fun onReceivedHttpError(view: WebView?, request: WebResourceRequest?, errorResponse: WebResourceResponse?) =
        original.onReceivedHttpError(view, request, errorResponse)

    override fun onFormResubmission(view: WebView?, dontResend: Message?, resend: Message?) =
        original.onFormResubmission(view, dontResend, resend)

    override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) =
        original.doUpdateVisitedHistory(view, url, isReload)

    override fun onReceivedSslError(view: WebView?, handler: SslErrorHandler?, error: SslError?) =
        original.onReceivedSslError(view, handler, error)

    override fun onReceivedClientCertRequest(view: WebView?, request: ClientCertRequest?) =
        original.onReceivedClientCertRequest(view, request)

    override fun onReceivedHttpAuthRequest(view: WebView?, handler: HttpAuthHandler?, host: String?, realm: String?) =
        original.onReceivedHttpAuthRequest(view, handler, host, realm)

    override fun shouldOverrideKeyEvent(view: WebView?, event: KeyEvent?): Boolean =
        original.shouldOverrideKeyEvent(view, event)

    override fun onUnhandledKeyEvent(view: WebView?, event: KeyEvent?) = original.onUnhandledKeyEvent(view, event)

    override fun onScaleChanged(view: WebView?, oldScale: Float, newScale: Float) =
        original.onScaleChanged(view, oldScale, newScale)

    override fun onReceivedLoginRequest(view: WebView?, realm: String?, account: String?, args: String?) =
        original.onReceivedLoginRequest(view, realm, account, args)

    @TargetApi(Build.VERSION_CODES.O)
    override fun onRenderProcessGone(view: WebView?, detail: RenderProcessGoneDetail?): Boolean =
        original.onRenderProcessGone(view, detail)

    @TargetApi(Build.VERSION_CODES.O_MR1)
    override fun onSafeBrowsingHit(
        view: WebView?,
        request: WebResourceRequest?,
        threatType: Int,
        callback: SafeBrowsingResponse?,
    ) = original.onSafeBrowsingHit(view, request, threatType, callback)
}

/**
 * Payriff's gateway callback (CONTRACT §16.8, `card_3ds_navigation.json`): an https URL on the API host
 * (case-insensitive, without a trailing dot, default port) whose path starts with `/api/v3/gateway/` and has a
 * `callback` segment. The same rule as the Dart side. Pure Kotlin, so JVM unit tests run it.
 */
internal object ThreeDsCallback {
    private const val PREFIX = "/api/v3/gateway/"

    /** [host] in lower case, without one trailing dot. */
    fun normalizeHost(host: String): String = host.lowercase(Locale.ROOT).removeSuffix(".")

    /** Whether [url] is the gateway callback of the API on [apiHost] (normalized, see [normalizeHost]). */
    fun isCallback(url: String, apiHost: String): Boolean {
        val uri = try {
            URI(url.trim())
        } catch (e: Exception) {
            return false
        }
        if (!"https".equals(uri.scheme, ignoreCase = true)) return false
        val host = uri.host ?: return false
        if (normalizeHost(host) != apiHost) return false
        if (uri.port != -1 && uri.port != HTTPS_PORT) return false
        val path = uri.rawPath ?: return false
        if (!path.startsWith(PREFIX)) return false
        // The segments after `api`, `v3` and `gateway`.
        val segments = path.removePrefix("/").split('/').map { decode(it) }
        return segments.size > GATEWAY_SEGMENTS && segments.drop(GATEWAY_SEGMENTS).contains("callback")
    }

    /**
     * Whether a request goes to the Dart side: every main-frame request, which may be the callback or a page the
     * website data cleanup must know (CONTRACT §9.1a), and subframe requests to the callback.
     */
    fun shouldReport(url: String, isMainFrame: Boolean, apiHost: String): Boolean =
        isMainFrame || isCallback(url, apiHost)

    /** A path segment with its `%XX` escapes decoded, as Dart's `Uri.pathSegments`; `+` stays a plus. */
    private fun decode(segment: String): String = try {
        URLDecoder.decode(segment.replace("+", "%2B"), "UTF-8")
    } catch (e: IllegalArgumentException) {
        segment
    }

    private const val HTTPS_PORT = 443
    private const val GATEWAY_SEGMENTS = 3
}

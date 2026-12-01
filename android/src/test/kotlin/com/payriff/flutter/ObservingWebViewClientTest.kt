package com.payriff.flutter

import android.graphics.Bitmap
import android.net.Uri
import android.net.http.SslError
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
import java.lang.reflect.Method
import java.lang.reflect.Modifier
import java.net.URI
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** CONTRACT §16.8 (revision 13): the observing client in front of webview_flutter's WebViewClient. */
class ObservingWebViewClientTest {

    @Test
    fun everyOverridableMethodGoesToTheOriginalUnchanged() {
        val methods = WebViewClient::class.java.declaredMethods.filter {
            val modifiers = it.modifiers
            (Modifier.isPublic(modifiers) || Modifier.isProtected(modifiers)) &&
                !Modifier.isStatic(modifiers) &&
                !Modifier.isFinal(modifiers) &&
                !it.isSynthetic
        }
        // The public API of android.jar 36; a new callback fails here until it is forwarded.
        assertEquals(methods.joinToString { key(it) }, 23, methods.size)
        for (method in methods) {
            val declared = ObservingWebViewClient::class.java.getDeclaredMethod(method.name, *method.parameterTypes)
            assertNotNull(key(method), declared)
            val original = RecordingClient()
            val client = ObservingWebViewClient(original) {}
            val arguments = argumentsFor(method)
            val answer = declared.invoke(client, *arguments)
            assertEquals(key(method), listOf(key(method) to arguments.toList()), original.calls)
            when (method.returnType) {
                // WebViewClient's own answers are false and null: these are the original's.
                java.lang.Boolean.TYPE -> assertEquals(key(method), true, answer)
                WebResourceResponse::class.java -> assertSame(key(method), original.response, answer)
                Void.TYPE -> Unit
                else -> throw AssertionError("Unexpected return type of ${key(method)}")
            }
        }
    }

    @Test
    fun shouldInterceptRequestReportsTheRequestThenAnswersLikeTheOriginal() {
        val original = RecordingClient()
        val seen = mutableListOf<WebResourceRequest>()
        val client = ObservingWebViewClient(original) { seen += it }
        val request = FakeRequest(isMainFrame = true)
        assertSame(original.response, client.shouldInterceptRequest(null, request))
        assertEquals(listOf<WebResourceRequest>(request), seen)
        assertEquals(
            listOf("shouldInterceptRequest(WebView,WebResourceRequest)" to listOf<Any?>(null, request)),
            original.calls,
        )
        // A failing observer never breaks the page.
        val failing = ObservingWebViewClient(original) { throw IllegalStateException("observer") }
        assertSame(original.response, failing.shouldInterceptRequest(null, request))
        // The deprecated URL overload only forwards.
        seen.clear()
        @Suppress("DEPRECATION")
        assertSame(original.response, client.shouldInterceptRequest(null, "https://acs.bank.example/"))
        assertTrue(seen.isEmpty())
    }

    @Test
    fun theCallbackRuleIsThatOfTheNavigationVectors() {
        @Suppress("UNCHECKED_CAST")
        val cases = TestVectors.load("card_3ds_navigation.json")["cases"] as List<Map<String, Any?>>
        var callbacks = 0
        var others = 0
        for (case in cases) {
            val apiHost = ThreeDsCallback.normalizeHost(URI(case["apiBase"] as String).host)
            @Suppress("UNCHECKED_CAST")
            for (step in case["steps"] as List<Map<String, Any?>>) {
                if (step["isMainFrame"] != true) continue
                val url = step["url"] as String
                val callback = step["expected"] == "allowCallback"
                if (callback) callbacks++ else others++
                assertEquals("${case["name"]}: $url", callback, ThreeDsCallback.isCallback(url, apiHost))
            }
        }
        assertTrue(callbacks >= 10)
        assertTrue(others >= 10)
        val host = ThreeDsCallback.normalizeHost("API.Payriff.com.")
        assertEquals("api.payriff.com", host)
        assertTrue(ThreeDsCallback.isCallback("https://api.payriff.com:443/api/v3/gateway/kapital/callback", host))
        assertTrue(ThreeDsCallback.isCallback("https://api.payriff.com./api/v3/gateway/kapital/%63allback/1", host))
        assertFalse(ThreeDsCallback.isCallback("https://api.payriff.com:8443/api/v3/gateway/kapital/callback", host))
        // As the Dart rule: a `callback` segment anywhere after `gateway`.
        assertTrue(ThreeDsCallback.isCallback("https://api.payriff.com/api/v3/gateway/callback", host))
        assertFalse(ThreeDsCallback.isCallback("https://api.payriff.com/api/v3/gateway/", host))
        assertFalse(ThreeDsCallback.isCallback("https://api.payriff.com/api/v3/gatewayx/a/callback", host))
        assertFalse(ThreeDsCallback.isCallback("not a url", host))
    }

    @Test
    fun everyMainFrameRequestIsReportedAndOfTheSubframesOnlyTheCallback() {
        val host = "api.payriff.com"
        val callback = "https://api.payriff.com/api/v3/gateway/kapital/callback/ORD-1"
        assertTrue(ThreeDsCallback.shouldReport(callback, isMainFrame = true, apiHost = host))
        assertTrue(ThreeDsCallback.shouldReport("https://limitsim.example/payment/success", true, host))
        assertTrue(ThreeDsCallback.shouldReport(callback, isMainFrame = false, apiHost = host))
        assertFalse(ThreeDsCallback.shouldReport("https://acs.bank.example/frame", false, host))
        assertFalse(ThreeDsCallback.shouldReport("https://cdn.bank.example/app.js", false, host))
    }

    private fun key(method: Method): String =
        method.name + method.parameterTypes.joinToString(",", "(", ")") { it.simpleName }

    /** Values unlike WebViewClient's defaults, so a value that does not arrive unchanged shows. */
    private fun argumentsFor(method: Method): Array<Any?> =
        method.parameterTypes.mapIndexed { index, type ->
            when (type) {
                String::class.java -> "${method.name}-$index"
                java.lang.Integer.TYPE -> 40 + index
                java.lang.Float.TYPE -> 1.5f + index
                java.lang.Boolean.TYPE -> true
                else -> null
            }
        }.toTypedArray()

    private class FakeRequest(private val isMainFrame: Boolean) : WebResourceRequest {
        override fun getUrl(): Uri? = null

        override fun isForMainFrame(): Boolean = isMainFrame

        override fun isRedirect(): Boolean = false

        override fun hasGesture(): Boolean = false

        override fun getMethod(): String = "POST"

        override fun getRequestHeaders(): Map<String, String> = emptyMap()
    }

    /** Records each call by its signature and arguments; answers unlike WebViewClient's defaults. */
    private class RecordingClient : WebViewClient() {
        val calls = mutableListOf<Pair<String, List<Any?>>>()
        val response = WebResourceResponse("text/plain", "utf-8", null)

        private fun record(key: String, vararg arguments: Any?) {
            calls += key to arguments.toList()
        }

        @Deprecated("Deprecated in Java")
        override fun shouldOverrideUrlLoading(view: WebView?, url: String?): Boolean {
            record("shouldOverrideUrlLoading(WebView,String)", view, url)
            return true
        }

        override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
            record("shouldOverrideUrlLoading(WebView,WebResourceRequest)", view, request)
            return true
        }

        override fun onPageStarted(view: WebView?, url: String?, favicon: Bitmap?) =
            record("onPageStarted(WebView,String,Bitmap)", view, url, favicon)

        override fun onPageFinished(view: WebView?, url: String?) = record("onPageFinished(WebView,String)", view, url)

        override fun onLoadResource(view: WebView?, url: String?) = record("onLoadResource(WebView,String)", view, url)

        override fun onPageCommitVisible(view: WebView?, url: String?) =
            record("onPageCommitVisible(WebView,String)", view, url)

        @Deprecated("Deprecated in Java")
        override fun shouldInterceptRequest(view: WebView?, url: String?): WebResourceResponse {
            record("shouldInterceptRequest(WebView,String)", view, url)
            return response
        }

        override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse {
            record("shouldInterceptRequest(WebView,WebResourceRequest)", view, request)
            return response
        }

        @Deprecated("Deprecated in Java")
        override fun onTooManyRedirects(view: WebView?, cancelMsg: Message?, continueMsg: Message?) =
            record("onTooManyRedirects(WebView,Message,Message)", view, cancelMsg, continueMsg)

        @Deprecated("Deprecated in Java")
        override fun onReceivedError(view: WebView?, errorCode: Int, description: String?, failingUrl: String?) =
            record("onReceivedError(WebView,int,String,String)", view, errorCode, description, failingUrl)

        override fun onReceivedError(view: WebView?, request: WebResourceRequest?, error: WebResourceError?) =
            record("onReceivedError(WebView,WebResourceRequest,WebResourceError)", view, request, error)

        override fun onReceivedHttpError(
            view: WebView?,
            request: WebResourceRequest?,
            errorResponse: WebResourceResponse?,
        ) = record("onReceivedHttpError(WebView,WebResourceRequest,WebResourceResponse)", view, request, errorResponse)

        override fun onFormResubmission(view: WebView?, dontResend: Message?, resend: Message?) =
            record("onFormResubmission(WebView,Message,Message)", view, dontResend, resend)

        override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) =
            record("doUpdateVisitedHistory(WebView,String,boolean)", view, url, isReload)

        override fun onReceivedSslError(view: WebView?, handler: SslErrorHandler?, error: SslError?) =
            record("onReceivedSslError(WebView,SslErrorHandler,SslError)", view, handler, error)

        override fun onReceivedClientCertRequest(view: WebView?, request: ClientCertRequest?) =
            record("onReceivedClientCertRequest(WebView,ClientCertRequest)", view, request)

        override fun onReceivedHttpAuthRequest(view: WebView?, handler: HttpAuthHandler?, host: String?, realm: String?) =
            record("onReceivedHttpAuthRequest(WebView,HttpAuthHandler,String,String)", view, handler, host, realm)

        override fun shouldOverrideKeyEvent(view: WebView?, event: KeyEvent?): Boolean {
            record("shouldOverrideKeyEvent(WebView,KeyEvent)", view, event)
            return true
        }

        override fun onUnhandledKeyEvent(view: WebView?, event: KeyEvent?) =
            record("onUnhandledKeyEvent(WebView,KeyEvent)", view, event)

        override fun onScaleChanged(view: WebView?, oldScale: Float, newScale: Float) =
            record("onScaleChanged(WebView,float,float)", view, oldScale, newScale)

        override fun onReceivedLoginRequest(view: WebView?, realm: String?, account: String?, args: String?) =
            record("onReceivedLoginRequest(WebView,String,String,String)", view, realm, account, args)

        override fun onRenderProcessGone(view: WebView?, detail: RenderProcessGoneDetail?): Boolean {
            record("onRenderProcessGone(WebView,RenderProcessGoneDetail)", view, detail)
            return true
        }

        override fun onSafeBrowsingHit(
            view: WebView?,
            request: WebResourceRequest?,
            threatType: Int,
            callback: SafeBrowsingResponse?,
        ) = record(
            "onSafeBrowsingHit(WebView,WebResourceRequest,int,SafeBrowsingResponse)",
            view,
            request,
            threatType,
            callback,
        )
    }
}

package com.payriff.flutter

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.WebStorage
import android.webkit.WebView
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Native half of the payriff plugin, channel `payriff/native` (CONTRACT §16.11):
 *
 * - `encryptCard` {card: bytes, spki: bytes} -> {encryptedMessage, wrappedKey} (Base64, §16.6)
 * - `appId` -> the package name, for `X-Client-App-Id`
 * - `setSecure` {secure: bool} -> null, reference-counted FLAG_SECURE on the activity window
 * - `openExternal` {url} -> bool, hardened hand-off to another app (§7.5, §16.0 item 5)
 * - `clearWebsiteData` {hosts, origins, urls} -> null when done: removes the website data of the
 *   sites a payment's 3-D Secure WebViews loaded (§9.1a)
 * - `deviceIntegrity` -> {compromised: bool, signals: [String]}: root, hooking and debugger
 *   checks (§16.16, [DeviceIntegrity]), run off the main thread; an error when they cannot
 *   complete, which the Dart side counts as a compromised device
 * - `appName` -> the application label: the last fallback of the Google Pay sheet's merchant
 *   name (§17.4)
 * - `googlePayIsReady` and `googlePayLoad`: the Google Pay API (§17.5, [GooglePay])
 * - `isSupported` -> bool: Android 7.0 (API 24) or later, for `Payriff.isSupported` (§18.8)
 * - `observeThreeDsRequests` {id, apiHost} -> bool and `stopObservingThreeDsRequests` {id} -> null: the request
 *   observer of the visible 3-D Secure WebView (§16.8, revision 13, [ThreeDsRequestObserver]), which calls
 *   `threeDsRequest` {id, url, mainFrame} on the Dart side
 * - `playIntegrityToken` {cloudProjectNumber, requestHash} -> {token} | {error: reason} and
 *   `playIntegrityPrepare` {cloudProjectNumber} -> {prepared: true} | {error: reason}: Play Integrity's
 *   Standard API for device attestation (§21.4, §21.7, [PlayIntegrity]); Dart decides everything else
 *
 * The platform view `payriff/google_pay_button` is Google's `PayButton` ([GooglePayButtonFactory],
 * §17.10).
 *
 * Nothing here logs. Error messages are fixed strings without input data. The Google Pay token, the
 * Play Integrity token and its request hash are only passed on.
 */
class PayriffPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener {
    private var channel: MethodChannel? = null
    private var applicationContext: Context? = null
    private var flutterBinding: FlutterPlugin.FlutterPluginBinding? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private val googlePay = GooglePay()
    private val mainHandler = Handler(Looper.getMainLooper())

    /** CONTRACT §16.8 (revision 13): its reports reach Dart on the main thread. */
    private val threeDsRequests = ThreeDsRequestObserver { id, url, isMainFrame ->
        mainHandler.post {
            channel?.invokeMethod(
                "threeDsRequest",
                mapOf("id" to id, "url" to url, "mainFrame" to isMainFrame),
            )
        }
    }

    /** Number of open `setSecure(true)` requests; protection is on while it is above zero. */
    private var secureCount = 0

    /** True when this plugin added FLAG_SECURE to the current window (it was not set before). */
    private var addedSecureFlag = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = binding.applicationContext
        flutterBinding = binding
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        binding.platformViewRegistry.registerViewFactory(
            GooglePayButtonFactory.VIEW_TYPE,
            GooglePayButtonFactory(binding.binaryMessenger),
        )
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        threeDsRequests.stopAll()
        flutterBinding = null
        secureCount = 0
        releaseWindow()
        applicationContext = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
        applySecureFlag()
    }

    override fun onDetachedFromActivityForConfigChanges() {
        releaseWindow()
        detachActivityBinding()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        // A Google Pay sheet that is still open reports to the new activity.
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        releaseWindow()
        detachActivityBinding()
        googlePay.cancel()
    }

    private fun detachActivityBinding() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean =
        googlePay.onActivityResult(requestCode, resultCode, data)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        when (call.method) {
            "encryptCard" -> encryptCard(args, result)
            "appId" -> result.success(applicationContext?.packageName)
            "setSecure" -> {
                val secure = args?.get("secure") as? Boolean
                if (secure == null) {
                    result.error("invalid_argument", "setSecure expects {secure: bool}.", null)
                    return
                }
                setSecure(secure)
                result.success(null)
            }
            "openExternal" -> {
                val url = args?.get("url") as? String
                result.success(url != null && openExternal(url))
            }
            "clearWebsiteData" -> {
                val origins = (args?.get("origins") as? List<*>)?.filterIsInstance<String>()
                val urls = (args?.get("urls") as? List<*>)?.filterIsInstance<String>()
                if (origins == null || urls == null) {
                    result.error(
                        "invalid_argument",
                        "clearWebsiteData expects {origins: [String], urls: [String]}.",
                        null,
                    )
                    return
                }
                // WebView, CookieManager and WebStorage belong to the main thread.
                Handler(Looper.getMainLooper()).post { clearWebsiteData(origins, urls, result) }
            }
            "deviceIntegrity" -> deviceIntegrity(result)
            "appName" -> result.success(appName())
            "isSupported" -> result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.N)
            "googlePayIsReady" ->
                googlePay.isReady(
                    activity,
                    applicationContext,
                    args?.get("environment") as? String,
                    args?.get("request") as? String,
                    result,
                )
            "googlePayLoad" ->
                googlePay.load(
                    activity,
                    args?.get("environment") as? String,
                    args?.get("request") as? String,
                    result,
                )
            "observeThreeDsRequests" ->
                result.success(
                    observeThreeDsRequests(
                        (args?.get("id") as? Number)?.toLong(),
                        args?.get("apiHost") as? String,
                    ),
                )
            "stopObservingThreeDsRequests" -> {
                (args?.get("id") as? Number)?.toLong()?.let(threeDsRequests::stop)
                result.success(null)
            }
            "playIntegrityToken" -> playIntegrityToken(args, result)
            "playIntegrityPrepare" -> playIntegrityPrepare(args, result)
            else -> result.notImplemented()
        }
    }

    // Device attestation (§21.4) ---------------------------------------------------------------

    /**
     * A Play Integrity token for the request hash Dart computed (§21.3), or the reason there is
     * none. Arguments that cannot be used reply `PLAY_INTEGRITY_ERROR:UNKNOWN`.
     */
    private fun playIntegrityToken(args: Map<*, *>?, result: MethodChannel.Result) {
        val project = cloudProjectNumberOf(args)
        val requestHash = args?.get("requestHash") as? String
        val integrity = applicationContext?.let(::playIntegrityFor)
        if (project == null || requestHash.isNullOrEmpty() || integrity == null) {
            result.success(mapOf("error" to PlayIntegrityErrors.UNKNOWN))
            return
        }
        integrity.token(project, requestHash) { result.success(it) }
    }

    /** Prepares the provider ahead of a payment (§21.2, warm-up). */
    private fun playIntegrityPrepare(args: Map<*, *>?, result: MethodChannel.Result) {
        val project = cloudProjectNumberOf(args)
        val integrity = applicationContext?.let(::playIntegrityFor)
        if (project == null || integrity == null) {
            result.success(mapOf("error" to PlayIntegrityErrors.UNKNOWN))
            return
        }
        integrity.prepare(project) { result.success(it) }
    }

    /** The positive project number Dart sent; the codec gives an Int or a Long. */
    private fun cloudProjectNumberOf(args: Map<*, *>?): Long? =
        (args?.get("cloudProjectNumber") as? Number)?.toLong()?.takeIf { it > 0 }

    /**
     * CONTRACT §16.8 (revision 13): the request observer on webview_flutter's WebView [id]. `false` when that
     * WebView or its client cannot be reached; the Dart side then polls the status while the bank page shows.
     */
    private fun observeThreeDsRequests(id: Long?, apiHost: String?): Boolean {
        if (id == null || apiHost.isNullOrEmpty()) return false
        val binding = flutterBinding ?: return false
        return try {
            // The binding overload needs webview_flutter_android 4.13 and Flutter 3.44; this one exists in every 4.x.
            @Suppress("DEPRECATION")
            val webView = WebViewFlutterAndroidExternalApi.getWebView(binding.flutterEngine, id) ?: return false
            threeDsRequests.observe(webView, id, apiHost)
        } catch (e: Exception) {
            false
        } catch (e: LinkageError) {
            // An app without the androidx.webkit or webview_flutter classes this needs.
            false
        }
    }

    /** The application label, trimmed; null when it has none. */
    private fun appName(): String? {
        val context = applicationContext ?: return null
        return try {
            context.applicationInfo.loadLabel(context.packageManager).toString().trim()
                .ifEmpty { null }
        } catch (e: Exception) {
            null
        }
    }

    private fun encryptCard(args: Map<*, *>?, result: MethodChannel.Result) {
        val card = args?.get("card") as? ByteArray
        val spki = args?.get("spki") as? ByteArray
        try {
            if (card == null || spki == null) throw CardCrypto.EncryptionException()
            val output = CardCrypto.encrypt(card, spki)
            result.success(
                mapOf(
                    "encryptedMessage" to Base64.encodeToString(output.encryptedMessage, Base64.NO_WRAP),
                    "wrappedKey" to Base64.encodeToString(output.wrappedKey, Base64.NO_WRAP),
                ),
            )
        } catch (e: Exception) {
            // Fixed message only: the cause may describe the input.
            result.error(ENCRYPTION_FAILED, "Card encryption failed.", null)
        } finally {
            // This array is the codec's copy of the plaintext and belongs to this call.
            card?.fill(0)
        }
    }

    // Screen protection (§16.0 item 4) --------------------------------------------------------

    private fun setSecure(secure: Boolean) {
        secureCount = if (secure) secureCount + 1 else maxOf(0, secureCount - 1)
        applySecureFlag()
    }

    private fun applySecureFlag() {
        val window = activity?.window ?: return
        if (secureCount > 0) {
            if (!addedSecureFlag) {
                val alreadySecure =
                    (window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE) != 0
                if (!alreadySecure) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    addedSecureFlag = true
                }
            }
        } else {
            releaseWindow()
        }
    }

    /** Removes FLAG_SECURE only when this plugin added it, so a host app's own flag stays. */
    private fun releaseWindow() {
        if (addedSecureFlag) {
            activity?.window?.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            addedSecureFlag = false
        }
    }

    // External launches (§7.5, §16.0 item 5) --------------------------------------------------

    private fun openExternal(url: String): Boolean {
        if (!ExternalUrlPolicy.mayLaunch(url)) return false
        val context: Context = activity ?: applicationContext ?: return false
        return try {
            val intent = if (ExternalUrlPolicy.schemeOf(url) == "intent") {
                Intent.parseUri(url, Intent.URI_INTENT_SCHEME)
            } else {
                Intent(Intent.ACTION_VIEW, Uri.parse(url))
            }
            harden(intent)
            // An intent: URL can carry its own data scheme (`;scheme=content;`).
            val dataScheme: String? = intent.scheme
            if (dataScheme != null && ExternalUrlPolicy.isRefusedScheme(dataScheme)) return false
            if (context !is Activity) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            false
        } catch (e: Exception) {
            // URISyntaxException from parseUri, SecurityException and any other RuntimeException:
            // a launch failure must never crash the host app.
            false
        }
    }

    /**
     * Only activities that accept web links (BROWSABLE) may receive the intent. No explicit
     * component or selector, no URI permission grants from the host app, and only the launch
     * flags of [ExternalUrlPolicy.allowedLaunchFlags].
     */
    private fun harden(intent: Intent) {
        intent.addCategory(Intent.CATEGORY_BROWSABLE)
        intent.component = null
        intent.selector = null
        intent.clipData = null
        intent.flags = ExternalUrlPolicy.allowedLaunchFlags(intent.flags)
    }

    // 3-D Secure website data (§9.1a) ----------------------------------------------------------

    /**
     * WebView data is per app, so what the 3-D Secure pages left is removed per site: the web
     * storage of every origin, every cookie [CookieManager] returns for a visited URL (see
     * [WebsiteData]), and the WebView HTTP cache, which is the whole app's. Data of the same sites
     * that the app stored itself goes with it. Each step runs even when another one fails.
     */
    private fun clearWebsiteData(
        origins: List<String>,
        urls: List<String>,
        result: MethodChannel.Result,
    ) {
        var failed = false
        try {
            val storage = WebStorage.getInstance()
            origins.forEach { storage.deleteOrigin(it) }
        } catch (e: Exception) {
            failed = true
        }
        try {
            val cookies = CookieManager.getInstance()
            for (url in urls) {
                val uri = Uri.parse(url)
                val host = uri.host ?: continue
                val secure = uri.scheme.equals("https", ignoreCase = true)
                val expired =
                    WebsiteData.expiredCookies(cookies.getCookie(url), host, uri.encodedPath, secure)
                for (cookie in expired) {
                    cookies.setCookie(url, cookie)
                }
            }
            cookies.flush()
        } catch (e: Exception) {
            failed = true
        }
        try {
            val context = applicationContext
            if (context != null) {
                val webView = WebView(context)
                try {
                    webView.clearCache(true)
                } finally {
                    webView.destroy()
                }
            }
        } catch (e: Exception) {
            failed = true
        }
        if (failed) {
            // Fixed message only: the cause may quote a URL.
            result.error(WEBSITE_DATA_FAILED, "Removing the 3-D Secure website data failed.", null)
        } else {
            result.success(null)
        }
    }

    // Device integrity (§16.16) ---------------------------------------------------------------

    /**
     * Runs the checks on the plugin's own thread (they read files and try a TCP connection to
     * frida-server) and replies `{compromised, signals}` on the main thread. Signal names only:
     * no paths or file contents. When the checks cannot complete it replies an error, never a
     * clean device: the Dart side fails closed (`check failed`).
     */
    private fun deviceIntegrity(result: MethodChannel.Result) {
        val context = applicationContext
        if (context == null) {
            result.error(UNAVAILABLE, "The plugin is not attached.", null)
            return
        }
        val integrity = integrityFor(context)
        integrityThread.execute {
            val signals =
                try {
                    integrity.signals()
                } catch (e: Throwable) {
                    // Every probe handles its own failures; this is a last resort, and it must
                    // still reply.
                    null
                }
            Handler(Looper.getMainLooper()).post {
                if (signals == null) {
                    result.error(INTEGRITY_FAILED, "The device checks failed.", null)
                } else {
                    result.success(
                        mapOf("compromised" to signals.isNotEmpty(), "signals" to signals),
                    )
                }
            }
        }
    }

    private companion object {
        const val CHANNEL = "payriff/native"
        const val ENCRYPTION_FAILED = "encryption_failed"
        const val WEBSITE_DATA_FAILED = "website_data_failed"
        const val UNAVAILABLE = "unavailable"
        const val INTEGRITY_FAILED = "integrity_failed"

        /** One per process, so the root results are kept for the process (§16.16). */
        private var integrity: DeviceIntegrity? = null

        /** One per process: its providers are kept per project number (§21.4). Main thread only. */
        private var playIntegrity: PlayIntegrity<*>? = null

        fun playIntegrityFor(context: Context): PlayIntegrity<*> =
            playIntegrity ?: PlayIntegrity(PlayIntegrityStandardApi(context)).also { playIntegrity = it }

        @Synchronized
        fun integrityFor(context: Context): DeviceIntegrity =
            integrity
                ?: DeviceIntegrity(AndroidIntegrityProbes(context.applicationContext)).also {
                    integrity = it
                }

        /** Runs the checks one at a time, off the main thread. */
        val integrityThread: ExecutorService =
            Executors.newSingleThreadExecutor { runnable ->
                Thread(runnable, "payriff-integrity").apply { isDaemon = true }
            }
    }
}

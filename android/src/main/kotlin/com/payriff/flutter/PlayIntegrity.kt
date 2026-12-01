package com.payriff.flutter

import android.content.Context
import com.google.android.gms.tasks.Task
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.StandardIntegrityException
import com.google.android.play.core.integrity.StandardIntegrityManager
import com.google.android.play.core.integrity.model.StandardIntegrityErrorCode

/**
 * Play Integrity's Standard API for device attestation (CONTRACT §21.4, §21.7). The plugin only
 * prepares a token provider and requests a token for the request hash Dart computed. Dart decides
 * the rest: which orders attest, the headers, the 10 s limit, `PLAY_INTEGRITY_ERROR:TIMEOUT` and
 * `PLAY_INTEGRITY_ERROR:NO_CLOUD_PROJECT`.
 *
 * - One prepared provider per process and cloud project number. A project is never prepared twice
 *   at the same time: a caller that needs its provider while it is being prepared waits for it.
 * - A token request that fails with `INTEGRITY_TOKEN_PROVIDER_INVALID` prepares the provider again
 *   and requests again, once.
 * - Every call replies exactly once: `{token}`, `{prepared: true}` or `{error: <reason>}` with the
 *   reasons of [PlayIntegrityErrors].
 *
 * Main thread only: method calls arrive there, and the Play tasks report there. Nothing is logged;
 * the request hash and the token are only passed on.
 */
internal class PlayIntegrity<P : Any>(private val api: Api<P>) {
    /** The Play Integrity calls, behind an interface so that unit tests can fake them. */
    interface Api<P> {
        /** Prepares a token provider for [cloudProjectNumber]. */
        fun prepare(cloudProjectNumber: Long, done: (Outcome<P>) -> Unit)

        /** Requests a token for [requestHash] from [provider]. */
        fun request(provider: P, requestHash: String, done: (Outcome<String>) -> Unit)
    }

    /** The result of a Play Integrity call. */
    sealed class Outcome<out T> {
        /** The call returned [value]. */
        data class Ok<T>(val value: T) : Outcome<T>()

        /**
         * The call failed: [errorCode] is the [StandardIntegrityErrorCode] of a
         * [StandardIntegrityException], or null for any other exception.
         */
        data class Failed(val errorCode: Int?) : Outcome<Nothing>()
    }

    private val providers = HashMap<Long, P>()
    private val preparing = HashMap<Long, MutableList<(Outcome<P>) -> Unit>>()

    /** A token for [requestHash] from the provider of [cloudProjectNumber], prepared when needed. */
    fun token(cloudProjectNumber: Long, requestHash: String, reply: (Map<String, Any>) -> Unit) {
        withProvider(cloudProjectNumber) { prepared ->
            when (prepared) {
                is Outcome.Failed -> reply(failure(prepared.errorCode))
                is Outcome.Ok ->
                    request(cloudProjectNumber, prepared.value, requestHash, retried = false, reply)
            }
        }
    }

    /** Prepares the provider of [cloudProjectNumber] ahead of a payment (CONTRACT §21.2, warm-up). */
    fun prepare(cloudProjectNumber: Long, reply: (Map<String, Any>) -> Unit) {
        withProvider(cloudProjectNumber) { prepared ->
            reply(
                when (prepared) {
                    is Outcome.Ok -> mapOf("prepared" to true)
                    is Outcome.Failed -> failure(prepared.errorCode)
                },
            )
        }
    }

    private fun request(
        cloudProjectNumber: Long,
        provider: P,
        requestHash: String,
        retried: Boolean,
        reply: (Map<String, Any>) -> Unit,
    ) {
        api.request(provider, requestHash) { result ->
            when (result) {
                is Outcome.Ok -> reply(mapOf("token" to result.value))
                is Outcome.Failed ->
                    if (!retried && PlayIntegrityErrors.isProviderInvalid(result.errorCode)) {
                        // The provider expired: prepare again (unless another caller already did)
                        // and request again, once.
                        if (providers[cloudProjectNumber] === provider) {
                            providers.remove(cloudProjectNumber)
                        }
                        withProvider(cloudProjectNumber) { again ->
                            when (again) {
                                is Outcome.Failed -> reply(failure(again.errorCode))
                                is Outcome.Ok ->
                                    request(cloudProjectNumber, again.value, requestHash, retried = true, reply)
                            }
                        }
                    } else {
                        reply(failure(result.errorCode))
                    }
            }
        }
    }

    /** The kept provider of [cloudProjectNumber], or the one being prepared, or a new prepare. */
    private fun withProvider(cloudProjectNumber: Long, done: (Outcome<P>) -> Unit) {
        val kept = providers[cloudProjectNumber]
        if (kept != null) {
            done(Outcome.Ok(kept))
            return
        }
        val waiting = preparing[cloudProjectNumber]
        if (waiting != null) {
            waiting.add(done)
            return
        }
        preparing[cloudProjectNumber] = mutableListOf(done)
        api.prepare(cloudProjectNumber) { result ->
            // A failed prepare is not kept: the next caller prepares again.
            if (result is Outcome.Ok) providers[cloudProjectNumber] = result.value
            preparing.remove(cloudProjectNumber)?.forEach { it(result) }
        }
    }

    private fun failure(errorCode: Int?): Map<String, Any> =
        mapOf("error" to PlayIntegrityErrors.reason(errorCode))
}

/** The `X-Integrity-Error` reasons the plugin gives (CONTRACT §21.4, `attestation.json` → `androidErrors`). */
internal object PlayIntegrityErrors {
    /** No Google Play on the device, for example Huawei. */
    const val PLAY_SERVICES_UNAVAILABLE = "PLAY_SERVICES_UNAVAILABLE"

    /** Any exception that is not a [StandardIntegrityException]. */
    const val UNKNOWN = "PLAY_INTEGRITY_ERROR:UNKNOWN"

    /**
     * The reason for a failure with [errorCode], a [StandardIntegrityErrorCode], or null for any
     * other exception: `PLAY_SERVICES_UNAVAILABLE` without Google Play, otherwise
     * `PLAY_INTEGRITY_ERROR:<code>`.
     */
    fun reason(errorCode: Int?): String =
        when (errorCode) {
            null -> UNKNOWN
            StandardIntegrityErrorCode.API_NOT_AVAILABLE,
            StandardIntegrityErrorCode.PLAY_STORE_NOT_FOUND,
            StandardIntegrityErrorCode.PLAY_SERVICES_NOT_FOUND,
            -> PLAY_SERVICES_UNAVAILABLE
            else -> "PLAY_INTEGRITY_ERROR:$errorCode"
        }

    /** Whether [errorCode] says the provider must be prepared again. */
    fun isProviderInvalid(errorCode: Int?): Boolean =
        errorCode == StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID

    /** The [StandardIntegrityErrorCode] of [error], or null when it is another exception. */
    fun errorCodeOf(error: Throwable?): Int? = (error as? StandardIntegrityException)?.errorCode
}

/** [PlayIntegrity.Api] on Google's library: `IntegrityManagerFactory.createStandard`. */
internal class PlayIntegrityStandardApi(context: Context) :
    PlayIntegrity.Api<StandardIntegrityManager.StandardIntegrityTokenProvider> {
    private val appContext = context.applicationContext
    private var manager: StandardIntegrityManager? = null

    override fun prepare(
        cloudProjectNumber: Long,
        done: (PlayIntegrity.Outcome<StandardIntegrityManager.StandardIntegrityTokenProvider>) -> Unit,
    ) {
        val task =
            try {
                val standard = manager ?: IntegrityManagerFactory.createStandard(appContext).also { manager = it }
                standard.prepareIntegrityToken(
                    StandardIntegrityManager.PrepareIntegrityTokenRequest.builder()
                        .setCloudProjectNumber(cloudProjectNumber)
                        .build(),
                )
            } catch (e: Exception) {
                done(PlayIntegrity.Outcome.Failed(PlayIntegrityErrors.errorCodeOf(e)))
                return
            }
        task.addOnCompleteListener { done(outcomeOf(it) { provider -> provider }) }
    }

    override fun request(
        provider: StandardIntegrityManager.StandardIntegrityTokenProvider,
        requestHash: String,
        done: (PlayIntegrity.Outcome<String>) -> Unit,
    ) {
        val task =
            try {
                provider.request(
                    StandardIntegrityManager.StandardIntegrityTokenRequest.builder()
                        .setRequestHash(requestHash)
                        .build(),
                )
            } catch (e: Exception) {
                done(PlayIntegrity.Outcome.Failed(PlayIntegrityErrors.errorCodeOf(e)))
                return
            }
        task.addOnCompleteListener { done(outcomeOf(it) { token -> token.token() }) }
    }

    /** The task's value through [read]; a failed or cancelled task, or a null value, is a failure. */
    private fun <T, R : Any> outcomeOf(task: Task<T>, read: (T) -> R?): PlayIntegrity.Outcome<R> =
        try {
            if (task.isSuccessful) {
                val value = task.result?.let(read)
                if (value != null) PlayIntegrity.Outcome.Ok(value) else PlayIntegrity.Outcome.Failed(null)
            } else {
                PlayIntegrity.Outcome.Failed(PlayIntegrityErrors.errorCodeOf(task.exception))
            }
        } catch (e: Exception) {
            PlayIntegrity.Outcome.Failed(PlayIntegrityErrors.errorCodeOf(e))
        }
}

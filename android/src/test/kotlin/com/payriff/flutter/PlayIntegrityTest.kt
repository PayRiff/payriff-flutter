package com.payriff.flutter

import com.google.android.play.core.integrity.model.StandardIntegrityErrorCode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The plugin's side of Play Integrity (CONTRACT §21.4, §21.7): `attestation.json` → `androidErrors`
 * against the library's [StandardIntegrityErrorCode] constants, one provider per project number,
 * never two prepares at once, and the one re-prepare after `INTEGRITY_TOKEN_PROVIDER_INVALID`.
 * Play Integrity itself is a fake; the timeout and the missing project number are Dart's and
 * tested there.
 */
class PlayIntegrityTest {
    private val vectors = TestVectors.load("attestation.json")

    /** Records the calls; the test completes them. */
    private class FakeApi : PlayIntegrity.Api<String> {
        val prepares = mutableListOf<Pair<Long, (PlayIntegrity.Outcome<String>) -> Unit>>()
        val requests = mutableListOf<Triple<String, String, (PlayIntegrity.Outcome<String>) -> Unit>>()

        override fun prepare(cloudProjectNumber: Long, done: (PlayIntegrity.Outcome<String>) -> Unit) {
            prepares += cloudProjectNumber to done
        }

        override fun request(
            provider: String,
            requestHash: String,
            done: (PlayIntegrity.Outcome<String>) -> Unit,
        ) {
            requests += Triple(provider, requestHash, done)
        }
    }

    private val api = FakeApi()
    private val integrity = PlayIntegrity(api)
    private val replies = mutableListOf<Map<String, Any>>()

    private fun ok(value: String) = PlayIntegrity.Outcome.Ok(value)

    private fun failed(code: Int?) = PlayIntegrity.Outcome.Failed(code)

    /** The library constant called [name]: fails when the library has no such code. */
    private fun constant(name: String): Int =
        StandardIntegrityErrorCode::class.java.getField(name).getInt(null)

    @Test
    fun everyAndroidErrorOfTheVectorsMapsToItsReason() {
        @Suppress("UNCHECKED_CAST")
        val cases = vectors["androidErrors"] as List<Map<String, Any?>>
        val decidedInDart = setOf("timeout", "no valid androidCloudProjectNumber")
        var checked = 0
        for (case in cases) {
            val name = case["errorCode"] as String
            val header = case["header"] as String
            when {
                name in decidedInDart ->
                    assertTrue(header, header.startsWith("PLAY_INTEGRITY_ERROR:"))
                name == "any other exception" ->
                    assertEquals(header, PlayIntegrityErrors.reason(null))
                else -> {
                    val code = constant(name)
                    assertEquals(name, header.replace("{code}", code.toString()), PlayIntegrityErrors.reason(code))
                    checked++
                }
            }
        }
        assertEquals(7, checked)
        assertEquals("PLAY_INTEGRITY_ERROR:UNKNOWN", PlayIntegrityErrors.UNKNOWN)
    }

    @Test
    fun withoutGooglePlayTheReasonIsPlayServicesUnavailable() {
        for (code in listOf(
            StandardIntegrityErrorCode.API_NOT_AVAILABLE,
            StandardIntegrityErrorCode.PLAY_STORE_NOT_FOUND,
            StandardIntegrityErrorCode.PLAY_SERVICES_NOT_FOUND,
        )) {
            assertEquals("PLAY_SERVICES_UNAVAILABLE", PlayIntegrityErrors.reason(code))
        }
        // Every other library code carries its number.
        assertEquals("PLAY_INTEGRITY_ERROR:-3", PlayIntegrityErrors.reason(StandardIntegrityErrorCode.NETWORK_ERROR))
        assertEquals("PLAY_INTEGRITY_ERROR:-100", PlayIntegrityErrors.reason(StandardIntegrityErrorCode.INTERNAL_ERROR))
        assertEquals(
            "PLAY_INTEGRITY_ERROR:-16",
            PlayIntegrityErrors.reason(StandardIntegrityErrorCode.CLOUD_PROJECT_NUMBER_IS_INVALID),
        )
        // Any other exception has no code.
        assertEquals("PLAY_INTEGRITY_ERROR:UNKNOWN", PlayIntegrityErrors.reason(null))
        assertEquals(null, PlayIntegrityErrors.errorCodeOf(IllegalStateException("x")))
        assertEquals(null, PlayIntegrityErrors.errorCodeOf(null))
    }

    @Test
    fun aTokenFromANewProviderForTheRequestHash() {
        integrity.token(123456789012L, "HASH") { replies += it }
        assertEquals(listOf(123456789012L), api.prepares.map { it.first })
        api.prepares.single().second(ok("provider-1"))
        assertEquals("provider-1", api.requests.single().first)
        assertEquals("HASH", api.requests.single().second)
        api.requests.single().third(ok("TOKEN"))
        assertEquals(listOf(mapOf<String, Any>("token" to "TOKEN")), replies)
    }

    @Test
    fun oneProviderPerProjectNumberAndNeverTwoPreparesAtOnce() {
        integrity.token(1L, "A") { replies += it }
        integrity.token(1L, "B") { replies += it }
        integrity.prepare(1L) { replies += it }
        // The second and third callers wait for the prepare in flight.
        assertEquals(1, api.prepares.size)
        api.prepares.single().second(ok("p1"))
        assertEquals(listOf("A", "B"), api.requests.map { it.second })
        assertEquals(listOf(mapOf<String, Any>("prepared" to true)), replies)

        // The provider is kept for the process.
        integrity.token(1L, "C") { replies += it }
        assertEquals(1, api.prepares.size)
        assertEquals("p1", api.requests.last().first)

        // Another project number has a provider of its own.
        integrity.token(2L, "D") { replies += it }
        assertEquals(listOf(1L, 2L), api.prepares.map { it.first })
    }

    @Test
    fun anInvalidProviderIsPreparedAgainAndTheTokenRequestedAgainOnce() {
        integrity.token(1L, "HASH") { replies += it }
        api.prepares[0].second(ok("old"))
        api.requests[0].third(failed(StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID))
        assertEquals(2, api.prepares.size)
        assertTrue(replies.isEmpty())
        api.prepares[1].second(ok("new"))
        assertEquals(listOf("old", "new"), api.requests.map { it.first })
        assertEquals(listOf("HASH", "HASH"), api.requests.map { it.second })
        api.requests[1].third(ok("TOKEN"))
        assertEquals(listOf(mapOf<String, Any>("token" to "TOKEN")), replies)

        // The new provider is the one kept.
        integrity.token(1L, "NEXT") { replies += it }
        assertEquals(2, api.prepares.size)
        assertEquals("new", api.requests.last().first)
    }

    @Test
    fun anInvalidProviderTwiceGivesItsCode() {
        integrity.token(1L, "HASH") { replies += it }
        api.prepares[0].second(ok("old"))
        api.requests[0].third(failed(StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID))
        api.prepares[1].second(ok("new"))
        api.requests[1].third(failed(StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID))
        assertEquals(2, api.prepares.size)
        assertEquals(2, api.requests.size)
        assertEquals(
            listOf(mapOf<String, Any>("error" to "PLAY_INTEGRITY_ERROR:${StandardIntegrityErrorCode.INTEGRITY_TOKEN_PROVIDER_INVALID}")),
            replies,
        )
    }

    @Test
    fun otherRequestFailuresAreNotRetried() {
        integrity.token(1L, "HASH") { replies += it }
        api.prepares[0].second(ok("p"))
        api.requests[0].third(failed(StandardIntegrityErrorCode.TOO_MANY_REQUESTS))
        integrity.token(1L, "HASH") { replies += it }
        api.requests[1].third(failed(null))
        assertEquals(1, api.prepares.size)
        assertEquals(2, api.requests.size)
        assertEquals(
            listOf<Map<String, Any>>(
                mapOf("error" to "PLAY_INTEGRITY_ERROR:-8"),
                mapOf("error" to "PLAY_INTEGRITY_ERROR:UNKNOWN"),
            ),
            replies,
        )
    }

    @Test
    fun aFailedPrepareRepliesToEveryWaiterAndIsNotKept() {
        integrity.token(1L, "A") { replies += it }
        integrity.prepare(1L) { replies += it }
        api.prepares.single().second(failed(StandardIntegrityErrorCode.PLAY_STORE_NOT_FOUND))
        assertTrue(api.requests.isEmpty())
        assertEquals(
            listOf<Map<String, Any>>(
                mapOf("error" to "PLAY_SERVICES_UNAVAILABLE"),
                mapOf("error" to "PLAY_SERVICES_UNAVAILABLE"),
            ),
            replies,
        )
        // The next payment prepares again.
        integrity.token(1L, "B") { replies += it }
        assertEquals(listOf(1L, 1L), api.prepares.map { it.first })
    }
}

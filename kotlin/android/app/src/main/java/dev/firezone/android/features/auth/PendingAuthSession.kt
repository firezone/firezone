// Licensed under Apache 2.0 (C) 2026 Firezone, Inc.
package dev.firezone.android.features.auth

import android.net.Uri
import dev.firezone.android.core.data.model.SignInSettings
import java.security.MessageDigest
import javax.inject.Inject
import javax.inject.Singleton

internal const val AUTH_CALLBACK_SCHEME = "firezone-fd0020211111"
internal const val AUTH_CALLBACK_HOST = "handle_client_sign_in_callback"

@Singleton
internal class PendingAuthSession
    @Inject
    constructor() {
        private val lock = Any()
        private var pendingRequest: PendingRequest? = null

        fun begin(
            nonce: String,
            state: String,
            signedInWith: SignInSettings,
        ) {
            require(nonce.isNotBlank())
            require(state.isNotBlank())

            synchronized(lock) {
                pendingRequest = PendingRequest(nonce = nonce, state = state, signedInWith = signedInWith)
            }
        }

        fun complete(uri: Uri?): AuthCallbackOutcome {
            if (uri?.scheme != AUTH_CALLBACK_SCHEME || uri.host != AUTH_CALLBACK_HOST) {
                return AuthCallbackOutcome.Unsolicited("Unknown authentication callback URI")
            }

            val state = uri.getQueryParameter(QUERY_CLIENT_STATE)
            if (state.isNullOrBlank()) {
                return AuthCallbackOutcome.Unsolicited("State parameter was missing or empty")
            }

            val fragment = uri.getQueryParameter(QUERY_CLIENT_AUTH_FRAGMENT)

            return synchronized(lock) {
                val request =
                    pendingRequest
                        ?: return@synchronized AuthCallbackOutcome.Unsolicited("No pending authentication request")

                if (!constantTimeEquals(request.state, state)) {
                    return@synchronized AuthCallbackOutcome.Unsolicited("Invalid state parameter")
                }

                if (fragment.isNullOrBlank()) {
                    return@synchronized AuthCallbackOutcome.Error("Auth fragment was missing or empty")
                }

                pendingRequest = null
                AuthCallbackOutcome.Success(request.nonce + fragment, request.signedInWith)
            }
        }

        fun cancel(state: String) {
            synchronized(lock) {
                val request = pendingRequest ?: return@synchronized
                if (constantTimeEquals(request.state, state)) {
                    pendingRequest = null
                }
            }
        }

        fun hasPendingRequest(): Boolean = synchronized(lock) { pendingRequest != null }

        private fun constantTimeEquals(
            expected: String,
            actual: String,
        ): Boolean =
            MessageDigest.isEqual(
                expected.toByteArray(Charsets.UTF_8),
                actual.toByteArray(Charsets.UTF_8),
            )

        private data class PendingRequest(
            val nonce: String,
            val state: String,
            val signedInWith: SignInSettings,
        )

        private companion object {
            const val QUERY_CLIENT_STATE = "state"
            const val QUERY_CLIENT_AUTH_FRAGMENT = "fragment"
        }
    }

internal sealed interface AuthCallbackOutcome {
    data class Success(
        val token: String,
        val signedInWith: SignInSettings,
    ) : AuthCallbackOutcome

    data class Error(
        val errors: List<String>,
    ) : AuthCallbackOutcome {
        constructor(vararg errors: String) : this(errors.toList())
    }

    // Any app can open the callback URI, so one without the pending state is not the user's sign-in.
    data class Unsolicited(
        val reason: String,
    ) : AuthCallbackOutcome
}

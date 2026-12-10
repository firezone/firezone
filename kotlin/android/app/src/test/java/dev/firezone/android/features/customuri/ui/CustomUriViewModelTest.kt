// Licensed under Apache 2.0 (C) 2026 Firezone, Inc.
package dev.firezone.android.features.customuri.ui

import android.app.Application
import android.content.Context
import android.content.Intent
import android.net.Uri
import dev.firezone.android.core.data.Repository
import dev.firezone.android.core.data.TokenStore
import dev.firezone.android.core.data.model.SignInSettings
import dev.firezone.android.features.auth.AUTH_CALLBACK_HOST
import dev.firezone.android.features.auth.AUTH_CALLBACK_SCHEME
import dev.firezone.android.features.auth.AuthCallbackHandler
import dev.firezone.android.features.auth.PendingAuthSession
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class)
class CustomUriViewModelTest {
    private val session = PendingAuthSession()

    @Test
    fun `a callback without the pending state is ignored and keeps the sign-in`() {
        session.begin(nonce = "nonce-", state = "expected-state", signedInWith = SIGN_IN_SETTINGS)

        listOf(
            callbackUri(state = null, fragment = null),
            callbackUri(state = "other-state", fragment = "fragment"),
        ).forEach { uri ->
            val viewModel = viewModel()

            viewModel.parseCustomUri(Intent(Intent.ACTION_VIEW, uri))

            assertEquals(CustomUriViewModel.ViewAction.Ignored, viewModel.actionStateFlow.value)
        }
        assertTrue(session.hasPendingRequest())
    }

    @Test
    fun `a callback with no sign-in in progress is ignored`() {
        val viewModel = viewModel()

        viewModel.parseCustomUri(Intent(Intent.ACTION_VIEW, callbackUri(state = "state", fragment = "fragment")))

        assertEquals(CustomUriViewModel.ViewAction.Ignored, viewModel.actionStateFlow.value)
    }

    private fun viewModel(): CustomUriViewModel {
        val context = RuntimeEnvironment.getApplication()
        val preferences = context.getSharedPreferences("custom-uri-view-model-test", Context.MODE_PRIVATE)
        preferences.edit().clear().commit()
        val repository = Repository(context, Dispatchers.Unconfined, preferences)
        return CustomUriViewModel(AuthCallbackHandler(session, TokenStore(preferences), repository))
    }

    private fun callbackUri(
        state: String?,
        fragment: String?,
    ): Uri =
        Uri
            .Builder()
            .scheme(AUTH_CALLBACK_SCHEME)
            .authority(AUTH_CALLBACK_HOST)
            .apply {
                state?.let { appendQueryParameter("state", it) }
                fragment?.let { appendQueryParameter("fragment", it) }
            }.build()

    private companion object {
        val SIGN_IN_SETTINGS = SignInSettings("example-corp", "https://app.firezone.dev", "wss://api.firezone.dev")
    }
}

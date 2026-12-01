// Licensed under Apache 2.0 (C) 2026 Firezone, Inc.
package dev.firezone.android.e2e

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import androidx.test.core.app.ApplicationProvider
import androidx.test.espresso.intent.Intents.intended
import androidx.test.espresso.intent.matcher.IntentMatchers.hasComponent
import androidx.test.espresso.intent.matcher.IntentMatchers.hasFlag
import androidx.test.espresso.intent.matcher.IntentMatchers.hasFlags
import androidx.test.espresso.intent.rule.IntentsRule
import dagger.hilt.android.testing.HiltAndroidRule
import dagger.hilt.android.testing.HiltAndroidTest
import dev.firezone.android.core.data.TokenStore
import dev.firezone.android.core.presentation.MainActivity
import dev.firezone.android.features.auth.PendingAuthSession
import dev.firezone.android.features.auth.ui.AuthActivity
import dev.firezone.android.tunnel.FakeSession
import dev.firezone.android.tunnel.FakeSessionFactory
import dev.firezone.android.tunnel.TestRestrictions
import dev.firezone.android.tunnel.awaitResumed
import dev.firezone.android.tunnel.awaitTextOnScreen
import dev.firezone.android.tunnel.finishAllActivities
import dev.firezone.android.tunnel.grantNotificationPermission
import dev.firezone.android.tunnel.grantVpnConsent
import dev.firezone.android.tunnel.stopTunnelService
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.hamcrest.Matcher
import org.hamcrest.Matchers.allOf
import org.hamcrest.Matchers.not
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import javax.inject.Inject

@HiltAndroidTest
class AuthFlowE2eTest {
    @get:Rule(order = 0)
    val hiltRule = HiltAndroidRule(this)

    @get:Rule(order = 1)
    val intentsRule = IntentsRule()

    @Inject
    internal lateinit var tokenStore: TokenStore

    @Inject
    lateinit var preferences: SharedPreferences

    @Inject
    internal lateinit var pendingAuthSession: PendingAuthSession

    @Before
    fun setUp() {
        hiltRule.inject()
        grantVpnConsent()
        grantNotificationPermission()
        FakeSessionFactory.reset()
        finishAllActivities()
        stopTunnelService()
        preferences.edit().clear().commit()
        TestRestrictions.bundle.clear()
    }

    @After
    fun tearDown() {
        setFakeBrowserEnabled(false)
    }

    @Test
    fun authTabResultCompletesSignInWithCustomSchemeCallback() = authTabResultCompletesSignIn(AuthCallback.CUSTOM_SCHEME)

    @Test
    fun authTabResultCompletesSignInWithHttpsCallback() {
        setFakeBrowserEnabled(true)
        preferences.edit().putString("authUrl", "https://app.firezone.dev").commit()

        authTabResultCompletesSignIn(AuthCallback.HTTPS)
    }

    private fun authTabResultCompletesSignIn(callback: AuthCallback) =
        runBlocking {
            val attempt = stubAuthTab(Activity.RESULT_OK, callback)

            launchAuthActivity()

            val session = awaitSession()
            val captured = checkNotNull(attempt.get())
            assertTrue(captured.isToken(tokenStore.get()))
            assertEquals(tokenStore.get(), session.config.token)
            assertFalse(pendingAuthSession.hasPendingRequest())
            intended(authTabIntent(callback))
            intended(mainActivityHandoffIntent())
            awaitSessionScreen()
        }

    @Test
    fun regularCustomTabFallbackCompletesSignInAfterCanceledResult() =
        runBlocking {
            val attempt = stubAuthTab(Activity.RESULT_CANCELED)

            launchAuthActivity()

            awaitResumed(MainActivity::class.java)
            intended(mainActivityReturnIntent())
            val captured = checkNotNull(attempt.get())
            assertTrue(pendingAuthSession.hasPendingRequest())

            targetContext.startActivity(
                Intent(Intent.ACTION_VIEW, callbackUri(captured.state))
                    .setPackage(targetContext.packageName)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )

            val session = awaitSession()
            assertTrue(captured.isToken(tokenStore.get()))
            assertEquals(tokenStore.get(), session.config.token)
            assertFalse(pendingAuthSession.hasPendingRequest())
            intended(authTabIntent())
            intended(mainActivityHandoffIntent())
            awaitSessionScreen()
        }

    private fun launchAuthActivity() {
        targetContext.startActivity(
            Intent(targetContext, AuthActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK),
        )
    }

    private suspend fun awaitSession(): FakeSession = withTimeout(TIMEOUT_MS) { FakeSessionFactory.awaitSession() }

    // Where the handoff lands. A test that returns before it does leaves the launch in flight, and
    // it then arrives after the Hilt component is torn down and takes the whole process with it.
    private fun awaitSessionScreen() = awaitTextOnScreen("Resources")

    private fun mainActivityReturnIntent(): Matcher<Intent> =
        allOf(
            hasComponent(MainActivity::class.java.name),
            not(hasFlag(Intent.FLAG_ACTIVITY_CLEAR_TASK)),
        )

    private fun mainActivityHandoffIntent(): Matcher<Intent> =
        allOf(
            hasComponent(MainActivity::class.java.name),
            hasFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK),
        )

    private val targetContext: Context
        get() = ApplicationProvider.getApplicationContext()

    private companion object {
        const val TIMEOUT_MS = 20_000L
    }
}

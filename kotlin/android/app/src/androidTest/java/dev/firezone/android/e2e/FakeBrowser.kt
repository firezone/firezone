// Licensed under Apache 2.0 (C) 2026 Firezone, Inc.
package dev.firezone.android.e2e

import android.app.Activity
import android.app.Service
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.os.IBinder
import androidx.test.platform.app.InstrumentationRegistry

// Never started: Espresso Intents answers the Auth Tab launch before it reaches the browser.
class FakeBrowserActivity : Activity()

class FakeBrowserService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null
}

// Makes the test package the default browser with Auth Tab support, so the app asks for the https callback.
internal fun setFakeBrowserEnabled(enabled: Boolean) {
    val context = InstrumentationRegistry.getInstrumentation().context
    val state =
        if (enabled) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED
    for (component in listOf(FakeBrowserActivity::class.java, FakeBrowserService::class.java)) {
        context.packageManager.setComponentEnabledSetting(
            ComponentName(context, component),
            state,
            PackageManager.DONT_KILL_APP,
        )
    }
}

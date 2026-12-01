// Licensed under Apache 2.0 (C) 2024 Firezone, Inc.
package dev.firezone.android.tunnel

import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.provider.Settings
import androidx.core.content.ContextCompat
import com.google.android.gms.tasks.Tasks
import com.google.firebase.installations.FirebaseInstallations
import com.squareup.moshi.Moshi
import com.squareup.moshi.adapter
import dagger.hilt.android.AndroidEntryPoint
import dev.firezone.android.BuildConfig
import dev.firezone.android.core.Log
import dev.firezone.android.core.Telemetry
import dev.firezone.android.core.data.Repository
import dev.firezone.android.core.data.ResourceState
import dev.firezone.android.core.data.TokenStore
import dev.firezone.android.core.data.isEnabled
import dev.firezone.android.core.x509.X509Identity
import dev.firezone.android.core.x509.X509IdentityException
import dev.firezone.android.tunnel.model.Cidr
import dev.firezone.android.tunnel.model.Resource
import dev.firezone.android.tunnel.model.Site
import dev.firezone.android.tunnel.model.isInternetResource
import dev.firezone.android.tunnel.model.toModel
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ClosedReceiveChannelException
import kotlinx.coroutines.channels.produce
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withContext
import uniffi.connlib.AndroidSessionConfig
import uniffi.connlib.ConnlibException
import uniffi.connlib.DeviceInfo
import uniffi.connlib.Event
import uniffi.connlib.EventStream
import uniffi.connlib.ProtectSocket
import uniffi.connlib.SessionInterface
import uniffi.connlib.configureLogger
import uniffi.connlib.enforceLogSizeCap
import uniffi.connlib.isLogStreamingActive
import uniffi.connlib.logCleanupDefaultIntervalSecs
import uniffi.connlib.logCleanupDefaultMaxSizeMb
import uniffi.connlib.startTelemetry
import uniffi.connlib.stopTelemetry
import uniffi.connlib.use
import java.nio.file.Files
import java.nio.file.Paths
import javax.inject.Inject
import kotlin.coroutines.cancellation.CancellationException

@AndroidEntryPoint
@OptIn(ExperimentalStdlibApi::class)
class TunnelService : VpnService() {
    enum class StartSource {
        BOOT,
        CONNECT_ON_START,
        AUTH_TAB,
        AUTH_CALLBACK,
    }

    @Inject
    internal lateinit var repo: Repository

    @Inject
    internal lateinit var tokenStore: TokenStore

    @Inject
    internal lateinit var appRestrictions: Bundle

    @Inject
    internal lateinit var moshi: Moshi

    @Inject
    internal lateinit var sessionFactory: SessionFactory

    @Inject
    internal lateinit var x509Identity: X509Identity

    private var tunnelIpv4Address: String? = null
    private var tunnelIpv6Address: String? = null
    private var tunnelDnsAddresses: MutableList<String> = mutableListOf()
    private var tunnelSearchDomain: String? = null
    private var tunnelRoutes: MutableList<Cidr> = mutableListOf()
    private var acceptedFamilies: Set<AddressFamily>? = null
    private var resourceState: ResourceState = ResourceState.UNSET

    // While the network holds us behind a captive portal, the interface carries no routes and no
    // DNS servers, so the user's browser reaches the sign-in page on the network itself.
    private var captivePortal: Boolean = false

    // For reacting to changes to the network
    private var networkCallback: NetworkMonitor? = null

    private var logCleanupJob: Job? = null
    private var featureFlagPollJob: Job? = null

    var startedByUser: Boolean = false
    private var commandChannel: Channel<TunnelCommand>? = null
    private var sessionJob: Job? = null

    // A `SupervisorJob` keeps one failed child from cancelling its siblings, but an exception it
    // does not handle still reaches the thread's default handler and takes the process with it.
    // Reporting the failure and leaving the service to reset its own state is always better than
    // killing the app underneath the user.
    private val serviceExceptionHandler =
        CoroutineExceptionHandler { _, throwable ->
            Log.e(TAG, "Unhandled exception in the tunnel service", throwable)
        }
    private val serviceScope = CoroutineScope(SupervisorJob() + serviceExceptionHandler)

    private val _serviceState = MutableStateFlow(State.DOWN)
    private val _resourcesState = MutableStateFlow<List<Resource>>(emptyList())
    private val _actorNameState = MutableStateFlow<String?>(null)

    // Not persisted, so it lasts as long as this service and is re-applied to every session it opens.
    private val _forceRelayedConnections = MutableStateFlow(false)

    // A `StateFlow` replays its current value to every new collector, so a newly bound session screen catches up on its own.
    val serviceState: StateFlow<State> = _serviceState.asStateFlow()
    val resourcesState: StateFlow<List<Resource>> = _resourcesState.asStateFlow()
    val actorNameState: StateFlow<String?> = _actorNameState.asStateFlow()
    val forceRelayedConnections: StateFlow<Boolean> = _forceRelayedConnections.asStateFlow()

    var tunnelResources: List<Resource>
        get() = _resourcesState.value
        set(value) {
            _resourcesState.value = value
        }
    var tunnelActorName: String?
        get() = _actorNameState.value
        set(value) {
            _actorNameState.value = value
        }
    var tunnelState: State
        get() = _serviceState.value
        set(value) {
            _serviceState.value = value
        }

    // For binding the session screen to this service
    private val binder = LocalBinder()

    inner class LocalBinder : Binder() {
        fun getService(): TunnelService = this@TunnelService
    }

    // The system binds with `SERVICE_INTERFACE` to obtain `VpnService`'s own binder, which is what
    // it transacts on to dispatch `onRevoke`. Only the session screen's bind gets `LocalBinder`.
    override fun onBind(intent: Intent): IBinder? =
        if (intent.action == VpnService.SERVICE_INTERFACE) {
            super.onBind(intent)
        } else {
            binder
        }

    private fun vpnBuilder(families: Set<AddressFamily>): Builder {
        fun handleApplications(
            appRestrictions: Bundle,
            key: String,
            action: (String) -> Unit,
        ) {
            appRestrictions.getString(key)?.takeIf { it.isNotBlank() }?.split(",")?.forEach { p ->
                p.trim().takeIf { it.isNotBlank() }?.let(action)
            }
        }

        val routes =
            if (captivePortal) {
                emptyList()
            } else {
                tunnelRoutes.filter { familyOf(it.address) in families }
            }

        return Builder()
            .apply {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    setMetered(false) // Inherit the metered status from the underlying networks.
                }

                if (routes.all { it.prefix != 0 }) {
                    // Allow traffic to bypass the VPN interface when Always-on VPN is enabled only
                    // if full-route is not enabled.
                    allowBypass()
                }

                setUnderlyingNetworks(null) // Use all available networks.

                setSession(SESSION_NAME)
                setMtu(MTU)

                handleApplications(appRestrictions, "allowedApplications") { addAllowedApplication(it) }
                handleApplications(
                    appRestrictions,
                    "disallowedApplications",
                ) { addDisallowedApplication(it) }

                // Never route GCM notifications through the tunnel.
                addDisallowedApplication("com.google.android.gms") // Google Mobile Services
                addDisallowedApplication("com.google.firebase.messaging") // Firebase Cloud Messaging
                addDisallowedApplication("com.google.android.gsf") // Google Services Framework

                routes.forEach {
                    addRoute(it.address, it.prefix)
                }

                if (!captivePortal) {
                    tunnelDnsAddresses.filter { familyOf(it) in families }.forEach { dns ->
                        addDnsServer(dns)
                    }

                    tunnelSearchDomain?.let {
                        addSearchDomain(it)
                    }
                }

                if (AddressFamily.V4 in families) {
                    addAddress(tunnelIpv4Address!!, 32)
                }

                if (AddressFamily.V6 in families) {
                    addAddress(tunnelIpv6Address!!, 128)
                }
            }
    }

    private fun buildVpnService() {
        if (tunnelIpv4Address == null || tunnelIpv6Address == null) {
            // A managed-configuration change can land before connlib has handed us an interface.
            Log.d(TAG, "Not building the VPN interface: connlib has not configured one yet")
            return
        }

        // Android hands the addresses to the kernel one at a time and discards the ones it already
        // applied as soon as one is rejected, so a device that refuses IPv6 fails the entire
        // interface. Dropping the family it will not take is the only way to get a TUN device there.
        //
        // A rejected `establish` also tears down the interface we already have, so stay on the
        // families this device accepted rather than re-running the doomed attempts on every update.
        val attempts = acceptedFamilies?.let { listOf(it) } ?: ADDRESS_FAMILY_ATTEMPTS
        var lastFailure: Throwable? = null

        for (families in attempts) {
            val fd =
                try {
                    vpnBuilder(families).establish()
                } catch (e: Exception) {
                    Log.d(TAG, "Cannot establish the VPN interface for $families", e)
                    lastFailure = e
                    continue
                }

            if (fd == null) {
                // `establish` only returns null once our VPN consent is gone, and no narrower
                // interface wins it back.
                Log.e(TAG, "VpnService.Builder.establish() returned null")
                TunnelNotification.showVpnPermissionRequiredNotification(this)
                disconnect()
                return
            }

            if (families != ALL_ADDRESS_FAMILIES) {
                Log.i(TAG, "Established the VPN interface with $families only")
            }

            acceptedFamilies = families
            sendTunnelCommand(TunnelCommand.SetTun(fd.detachFd()))
            return
        }

        // Whatever we learned about this device no longer holds, so start over next time.
        acceptedFamilies = null

        Log.e(TAG, "Cannot establish the VPN interface", checkNotNull(lastFailure))
        showErrorNotification(
            "Could not create the VPN interface",
            "This device rejected Firezone's tunnel configuration. Contact your administrator for support.",
        )
        disconnect()
    }

    // Android 14+ lets the user swipe away a foreground service's notification; put it back
    // for as long as the tunnel is up.
    private val notificationDismissedReceiver =
        object : BroadcastReceiver() {
            override fun onReceive(
                context: Context,
                intent: Intent,
            ) {
                if (tunnelState == State.UP) {
                    startConnectedNotification()
                }
            }
        }

    private val restrictionsFilter = IntentFilter(Intent.ACTION_APPLICATION_RESTRICTIONS_CHANGED)

    private val restrictionsReceiver =
        object : BroadcastReceiver() {
            override fun onReceive(
                context: Context,
                intent: Intent,
            ) {
                // Only change VPN if appRestrictions have changed
                val restrictionsManager = context.getSystemService(Context.RESTRICTIONS_SERVICE) as android.content.RestrictionsManager
                val newAppRestrictions = restrictionsManager.applicationRestrictions
                serviceScope.launch { repo.saveManagedConfiguration(newAppRestrictions).collect {} }
                val changed = MANAGED_CONFIGURATIONS.any { newAppRestrictions.getString(it) != appRestrictions.getString(it) }
                // The next `connect()` reads the token and the certificate alias off this bundle,
                // so refresh it even when the tunnel itself stays as it is.
                appRestrictions = newAppRestrictions
                if (!changed) {
                    return
                }

                buildVpnService()
            }
        }

    // Primary callback used to start and stop the VPN service
    // This can be called either from the UI or from the system
    // via AlwaysOnVpn.
    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        val source =
            StartSource.entries.firstOrNull { it.name == intent?.getStringExtra(START_SOURCE_EXTRA) }?.name
                ?: when {
                    intent == null -> "SERVICE_RESTART"
                    intent.action == VpnService.SERVICE_INTERFACE -> "VPN_SERVICE"
                    else -> "UNKNOWN"
                }
        Log.i(
            TAG,
            "Service start received: source=$source startId=$startId flags=$flags " +
                "state=$tunnelState sessionLive=${sessionJob?.isCompleted == false}",
        )
        if (intent?.getBooleanExtra("startedByUser", false) == true) {
            startedByUser = true
        }
        connect()
        return START_STICKY
    }

    override fun onCreate() {
        super.onCreate()
        activeService = this
        registerReceiver(restrictionsReceiver, restrictionsFilter)
        ContextCompat.registerReceiver(
            this,
            notificationDismissedReceiver,
            IntentFilter(TunnelNotification.ACTION_CONNECTED_NOTIFICATION_DISMISSED),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )

        // `Telemetry.start` honours this for the Kotlin side; connlib's telemetry is a separate
        // client, so without this a build stamped as not reporting still reports.
        if (!BuildConfig.NO_TELEMETRY) {
            startTelemetry(protectSocketCallback)
        }
    }

    override fun onDestroy() {
        Log.i(TAG, "Service destroyed")

        activeService = null
        unregisterReceiver(restrictionsReceiver)
        unregisterReceiver(notificationDismissedReceiver)
        serviceScope.cancel()

        if (!BuildConfig.NO_TELEMETRY) {
            stopTelemetry()
        }
        super.onDestroy()
    }

    override fun onRevoke() {
        Log.i(TAG, "VPN permission revoked")

        disconnect()
        super.onRevoke()
    }

    fun internetState(): ResourceState = resourceState

    private fun internetResource(): Resource? = tunnelResources.firstOrNull { it.isInternetResource() }

    // UI updates for resources
    fun resourcesUpdated() {
        sendTunnelCommand(
            TunnelCommand.SetInternetResourceState(resourceState.isEnabled()),
        )
    }

    fun internetResourceToggled(state: ResourceState) {
        resourceState = state

        repo.saveInternetResourceStateSync(resourceState)

        resourcesUpdated()
    }

    // Call this to stop the tunnel and shutdown the service, leaving the token intact.
    fun disconnect() {
        sendTunnelCommand(TunnelCommand.Disconnect)
    }

    fun setDns(dnsList: List<String>) {
        sendTunnelCommand(TunnelCommand.SetDns(dnsList))
    }

    fun setCaptivePortal(captivePortal: Boolean) {
        sendTunnelCommand(TunnelCommand.SetCaptivePortal(captivePortal))
    }

    fun reset(reason: String) {
        sendTunnelCommand(TunnelCommand.Reset(reason))
    }

    fun setForceRelayedConnections(enabled: Boolean) {
        _forceRelayedConnections.value = enabled
        sendTunnelCommand(TunnelCommand.SetForceRelayedConnections(enabled))
    }

    private fun connect() {
        if (sessionJob?.isCompleted == false) {
            Log.i(TAG, "Ignoring repeated start because a session is already live")
            return
        }

        val managedToken = appRestrictions.getString("token")
        val token =
            (managedToken ?: tokenStore.get())
                ?.takeUnless(String::isBlank)
        val certificateAlias = repo.getX509CertificateAliasSync(appRestrictions)
        val config = repo.getConfigSync()
        val apiUrl =
            if (managedToken != null) {
                config.apiUrl
            } else {
                repo.getActiveSignInSettingsSync()?.apiUrl ?: config.apiUrl
            }
        resourceState = repo.getInternetResourceStateSync()

        if (token != null) {
            tunnelState = State.CONNECTING
            // Dismiss any previous disconnected notifications
            TunnelNotification.dismissDisconnectedNotification(this)

            commandChannel = Channel<TunnelCommand>(Channel.UNLIMITED)

            val context = this

            sessionJob =
                serviceScope.launch {
                    try {
                        // Set telemetry environment and user context
                        val deviceIdValue = deviceId()
                        Telemetry.start(this@TunnelService, apiUrl)
                        Telemetry.setFirezoneId(deviceIdValue)
                        // The portal names the account in `init`; until then this session has none.
                        Telemetry.setAccountSlug(null)

                        configureLogger(
                            logDir(this@TunnelService),
                            config.logFilter,
                            flowLogsDir(this@TunnelService),
                        )

                        val deviceInfo =
                            DeviceInfo(
                                firebaseInstallationId = firebaseInstallationId(),
                                deviceUuid = null,
                                deviceSerial = null,
                                identifierForVendor = null,
                            )

                        // An administrator who requires a certificate wants no session without one.
                        if (certificateAlias == null && repo.isX509CertificateRequired(appRestrictions)) {
                            throw X509IdentityException(
                                "Your administrator requires a device certificate, and none has been released to Firezone yet.",
                            )
                        }

                        // The KeyChain blocks on a system service and connlib reads the identity while
                        // it constructs the session, so load it before we get there.
                        val certificate =
                            withContext(Dispatchers.IO) { x509Identity.load(certificateAlias) }

                        sessionFactory
                            .open(
                                AndroidSessionConfig(
                                    apiUrl = apiUrl,
                                    token = token,
                                    deviceId = deviceIdValue,
                                    deviceName = getDeviceName(),
                                    isInternetResourceActive = resourceState.isEnabled(),
                                    deviceInfo = deviceInfo,
                                ),
                                // The token authenticates the user. A configured certificate attests
                                // the device, and the portal decides whether to accept it.
                                tlsIdentity = certificate?.tlsIdentity,
                            ).use { (session, events) ->
                                if (_forceRelayedConnections.value) {
                                    session.setForceRelayedConnections(true)
                                }
                                startNetworkMonitoring()
                                startLogCleanup()
                                startFeatureFlagPoll()

                                val stopReason = eventLoop(session, events, commandChannel!!)

                                Log.i(TAG, "Event-loop finished: $stopReason")

                                val message =
                                    when (stopReason) {
                                        is StopReason.Disconnected -> stopReason.message

                                        StopReason.Error -> UNRECOVERABLE_ERROR

                                        StopReason.ExplicitDisconnect,
                                        StopReason.EventChannelClosed,
                                        StopReason.CommandChannelClosed,
                                        -> null
                                    }

                                if (startedByUser && message != null) {
                                    TunnelNotification.showDisconnectedNotification(context, message)
                                }
                            }
                    } catch (e: ConnlibException) {
                        Log.e(TAG, "Failed to start session", e)
                        e.close()
                    } catch (e: X509IdentityException) {
                        Log.e(TAG, "Failed to load the client certificate", e)
                        val advice = "Contact your administrator for support."
                        showErrorNotification(
                            "Client certificate unavailable",
                            e.message?.takeUnless(String::isBlank)?.let { "$it $advice" } ?: advice,
                        )
                    } finally {
                        commandChannel = null
                        tunnelState = State.DOWN
                        captivePortal = false

                        stopNetworkMonitoring()
                        stopFeatureFlagPoll()

                        // Stop the foreground notification
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopLogCleanup()
                        stopSelf()
                    }
                }
        }
    }

    private fun sendTunnelCommand(command: TunnelCommand) {
        val commandName = command.javaClass.name

        if (commandChannel == null) {
            Log.d(TAG, "Cannot send $commandName: No active connlib session")
            return
        }

        try {
            commandChannel?.trySend(command)?.getOrThrow()
        } catch (e: Exception) {
            Log.w(TAG, "Cannot send $commandName: ${e.message}")
        }
    }

    private fun startNetworkMonitoring() {
        networkCallback = NetworkMonitor(this)
        val networkRequest = NetworkRequest.Builder()
        val connectivityManager =
            getSystemService(ConnectivityManager::class.java) as ConnectivityManager
        // Listens for changes *not* including VPN networks
        connectivityManager.requestNetwork(
            networkRequest.addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build(),
            networkCallback!!,
        )
    }

    private fun stopNetworkMonitoring() {
        networkCallback?.let {
            val connectivityManager =
                getSystemService(ConnectivityManager::class.java) as ConnectivityManager
            connectivityManager.unregisterNetworkCallback(it)

            networkCallback = null
        }
    }

    private fun startLogCleanup() {
        logCleanupJob =
            serviceScope.launch(Dispatchers.IO) {
                try {
                    val dir = logDir(this@TunnelService)
                    val maxSizeMb = logCleanupDefaultMaxSizeMb()
                    val intervalMs = logCleanupDefaultIntervalSecs().toLong() * 1000
                    while (isActive) {
                        try {
                            val bytesDeleted = enforceLogSizeCap(listOf(dir), maxSizeMb)
                            if (bytesDeleted > 0u) {
                                Log.d(TAG, "Log cleanup deleted $bytesDeleted bytes")
                            }
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            Log.w(TAG, "Log cleanup failed", e)
                        }
                        delay(intervalMs)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    Log.e(TAG, "Log cleanup could not start", e)
                }
            }
    }

    private fun stopLogCleanup() {
        logCleanupJob?.cancel()
        logCleanupJob = null
    }

    private fun startFeatureFlagPoll() {
        featureFlagPollJob =
            serviceScope.launch(Dispatchers.IO) {
                while (isActive) {
                    val active = isLogStreamingActive()
                    Log.setStreamingActive(active)
                    delay(FEATURE_FLAG_POLL_INTERVAL_MS)
                }
            }
    }

    private fun stopFeatureFlagPoll() {
        featureFlagPollJob?.cancel()
        featureFlagPollJob = null
        Log.setStreamingActive(false)
    }

    // `Tasks.await` throws when called on the main thread, which is the thread `onStartCommand`
    // runs `connect` on.
    private suspend fun firebaseInstallationId(): String? =
        withContext(Dispatchers.IO) {
            runCatching { Tasks.await(FirebaseInstallations.getInstance().id) }
                .getOrElse { exception ->
                    Log.d(TAG, "Failed to obtain firebase installation id: $exception")
                    null
                }
        }

    private fun deviceId(): String {
        // Get the deviceId from the preferenceRepository, or save a new UUIDv4 and return that if it doesn't exist
        val deviceId =
            repo.getDeviceIdSync() ?: run {
                val newDeviceId =
                    java.util.UUID
                        .randomUUID()
                        .toString()
                repo.saveDeviceIdSync(newDeviceId)
                newDeviceId
            }

        return deviceId
    }

    private fun startConnectedNotification() {
        val notification = TunnelNotification.createConnectedNotification(this)
        startForeground(TunnelNotification.CONNECTED_NOTIFICATION_ID, notification)
    }

    private fun getDeviceName(): String {
        val managedName = appRestrictions.getString("deviceName")
        if (!managedName.isNullOrBlank() && managedName != "null") {
            return managedName
        }

        val userName = Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)
        if (!userName.isNullOrBlank()) {
            return userName
        }

        return Build.MODEL
    }

    sealed class TunnelCommand {
        data object Disconnect : TunnelCommand()

        data class SetInternetResourceState(
            val active: Boolean,
        ) : TunnelCommand()

        data class SetDns(
            val dnsServers: List<String>,
        ) : TunnelCommand()

        data class SetLogDirectives(
            val directives: String,
        ) : TunnelCommand()

        data class SetTun(
            val fd: Int,
        ) : TunnelCommand()

        data class Reset(
            val reason: String,
        ) : TunnelCommand()

        data class SetForceRelayedConnections(
            val enabled: Boolean,
        ) : TunnelCommand()

        data class SetCaptivePortal(
            val captivePortal: Boolean,
        ) : TunnelCommand()
    }

    sealed class StopReason {
        data object ExplicitDisconnect : StopReason()

        data class Disconnected(
            val message: String,
        ) : StopReason()

        data object EventChannelClosed : StopReason()

        data object CommandChannelClosed : StopReason()

        data object Error : StopReason()
    }

    private fun resourceById(resourceId: String): Pair<Resource, Site>? {
        val resource = tunnelResources.find { it.id == resourceId } ?: return null
        val site = resource.sites?.firstOrNull() ?: return null
        return Pair(resource, site)
    }

    private fun showErrorNotification(
        title: String,
        message: String,
    ) {
        TunnelNotification.showErrorNotification(this, title, message)
    }

    private suspend fun eventLoop(
        session: SessionInterface,
        events: EventStream,
        commandChannel: Channel<TunnelCommand>,
    ): StopReason {
        @OptIn(ExperimentalCoroutinesApi::class)
        val eventChannel =
            serviceScope.produce {
                while (isActive) {
                    send(events.next())
                }
            }

        var explicitDisconnect = false
        var stopReason: StopReason? = null

        while (stopReason == null) {
            try {
                select<Unit> {
                    commandChannel.onReceive { command ->
                        Log.d(TAG, "Forwarding $command to session")

                        when (command) {
                            is TunnelCommand.Disconnect -> {
                                explicitDisconnect = true
                                session.disconnect()

                                // Sending disconnect will close the event-stream which will exit this loop.
                                // We don't want to bail out here right away to allow connlib to clean up after itself.
                            }

                            is TunnelCommand.SetInternetResourceState -> {
                                session.setInternetResourceState(command.active)
                            }

                            is TunnelCommand.SetDns -> {
                                session.setDns(command.dnsServers)
                            }

                            is TunnelCommand.SetLogDirectives -> {
                                configureLogger(
                                    logDir(this@TunnelService),
                                    command.directives,
                                    flowLogsDir(this@TunnelService),
                                )
                            }

                            is TunnelCommand.SetTun -> {
                                session.setTun(command.fd)

                                // connlib only moves packets once it holds the TUN device, so this
                                // is the first moment the tunnel is actually carrying traffic.
                                if (tunnelState != State.UP) {
                                    tunnelState = State.UP
                                    startConnectedNotification()
                                }
                            }

                            is TunnelCommand.Reset -> {
                                session.reset(command.reason)
                            }

                            is TunnelCommand.SetForceRelayedConnections -> {
                                session.setForceRelayedConnections(command.enabled)
                            }

                            is TunnelCommand.SetCaptivePortal -> {
                                if (captivePortal != command.captivePortal) {
                                    captivePortal = command.captivePortal
                                    Log.i(TAG, if (captivePortal) "Pausing the tunnel for a captive portal" else "Resuming the tunnel")
                                    buildVpnService()

                                    if (!captivePortal) {
                                        session.reset("captive-portal")
                                    }
                                }
                            }
                        }
                    }
                    eventChannel.onReceive { event ->
                        event.use { event ->
                            when (event) {
                                is Event.ResourcesUpdated -> {
                                    tunnelResources = event.resources.map { it.toModel() }
                                    resourcesUpdated()
                                }

                                is Event.TunInterfaceUpdated -> {
                                    tunnelDnsAddresses = event.dns.toMutableList()
                                    tunnelSearchDomain = event.searchDomain
                                    tunnelIpv4Address = event.ipv4
                                    tunnelIpv6Address = event.ipv6
                                    tunnelRoutes.clear()
                                    tunnelRoutes.addAll(
                                        event.ipv4Routes.map { cidr ->
                                            Cidr(
                                                address = cidr.address,
                                                prefix = cidr.prefix.toInt(),
                                            )
                                        },
                                    )
                                    tunnelRoutes.addAll(
                                        event.ipv6Routes.map { cidr ->
                                            Cidr(
                                                address = cidr.address,
                                                prefix = cidr.prefix.toInt(),
                                            )
                                        },
                                    )
                                    buildVpnService()
                                }

                                is Event.ConnectedToPortal -> {
                                    Telemetry.setAccountSlug(event.accountSlug)
                                    tunnelActorName = event.actorName
                                }

                                is Event.PortalUnreachable -> {
                                    networkCallback?.reportUnreachable(
                                        getSystemService(ConnectivityManager::class.java) as ConnectivityManager,
                                    )
                                }

                                is Event.Disconnected -> {
                                    Log.i(TAG, "Disconnected by connlib: ${event.error.logMessage()}")

                                    if (event.error.requiresSignIn()) {
                                        tokenStore.clear()
                                        repo.clearActiveSignInSettingsSync()
                                    }

                                    stopReason = StopReason.Disconnected(event.error.userMessage())
                                }

                                is Event.GatewayVersionMismatch -> {
                                    val (resource, site) = resourceById(event.resourceId) ?: return@use

                                    showErrorNotification(
                                        "Failed to connect to '${resource.name}'",
                                        "Your Firezone Client is incompatible with all Gateways in the site '${site.name}'. Please update your Client to the latest version and contact your administrator if the issue persists.",
                                    )
                                }

                                is Event.AllGatewaysOffline -> {
                                    val (resource, site) = resourceById(event.resourceId) ?: return@use

                                    showErrorNotification(
                                        "Failed to connect to '${resource.name}'",
                                        "All Gateways in the site '${site.name}' are offline. Contact your administrator to resolve this issue.",
                                    )
                                }

                                null -> {
                                    Log.i(TAG, "Event channel closed")
                                    stopReason = StopReason.EventChannelClosed
                                }
                            }
                        }
                    }
                }
            } catch (e: ClosedReceiveChannelException) {
                stopReason = StopReason.CommandChannelClosed
            } catch (e: CancellationException) {
                stopReason = StopReason.CommandChannelClosed
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "Error in event loop", e)
                stopReason = StopReason.Error
            }
        }

        return if (explicitDisconnect) {
            StopReason.ExplicitDisconnect
        } else {
            stopReason
        }
    }

    companion object {
        enum class State {
            CONNECTING,
            UP,
            DOWN,
        }

        enum class AddressFamily {
            V4,
            V6,
        }

        private val ALL_ADDRESS_FAMILIES = setOf(AddressFamily.V4, AddressFamily.V6)

        // Ordered from the interface we want to the ones we settle for.
        private val ADDRESS_FAMILY_ATTEMPTS =
            listOf(
                ALL_ADDRESS_FAMILIES,
                setOf(AddressFamily.V4),
                setOf(AddressFamily.V6),
            )

        private fun familyOf(address: String): AddressFamily = if (address.contains(':')) AddressFamily.V6 else AddressFamily.V4

        private const val SESSION_NAME: String = "Firezone Connection"
        private const val MTU: Int = 1280
        private const val TAG: String = "TunnelService"
        private const val START_SOURCE_EXTRA = "startSource"

        // Whatever the event loop threw reads like a stack trace, so the user is told that the
        // session ended rather than what raised it.
        private const val UNRECOVERABLE_ERROR: String = "Firezone ran into an unrecoverable error."
        private const val FEATURE_FLAG_POLL_INTERVAL_MS: Long = 5_000

        fun logDir(context: Context): String {
            val logDir = context.cacheDir.absolutePath + "/logs"
            Files.createDirectories(Paths.get(logDir))
            return logDir
        }

        // Under `filesDir` (persistent) and outside the log directory so exported
        // log bundles never sweep the spool up.
        fun flowLogsDir(context: Context): String {
            val flowLogsDir = context.filesDir.absolutePath + "/flow_logs"
            Files.createDirectories(Paths.get(flowLogsDir))
            return flowLogsDir
        }

        private val MANAGED_CONFIGURATIONS =
            arrayOf("token", "allowedApplications", "disallowedApplications", "deviceName")

        @Volatile
        private var activeService: TunnelService? = null

        // Protects through the one live service; the session, telemetry, and
        // flow-log drains all share it. Without a running service our VPN cannot
        // be up, so the no-op is the correct bypass then too.
        val protectSocketCallback: ProtectSocket = VpnProtectSocket { fd -> activeService?.protect(fd) }

        // FIXME: Find another way to check if we're running
        @SuppressWarnings("deprecation")
        fun isRunning(context: Context): Boolean {
            val manager = context.getSystemService(ACTIVITY_SERVICE) as ActivityManager
            for (service in manager.getRunningServices(Int.MAX_VALUE)) {
                if (TunnelService::class.java.name == service.service.className) {
                    return true
                }
            }

            return false
        }

        fun start(
            context: Context,
            source: StartSource,
        ) {
            val intent = Intent(context, TunnelService::class.java)
            intent.putExtra(START_SOURCE_EXTRA, source.name)
            intent.putExtra("startedByUser", source != StartSource.BOOT)
            context.startService(intent)
        }
    }
}

package io.github.shrljamil.hyprconnect_mobile

import android.app.ActivityManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/// Keeps this process at foreground-service importance so Android
/// does not kill the discovery broadcaster and the TCP listener
/// while the app is in the background, the same approach KDE
/// Connect uses. The service holds a multicast lock (so UDP
/// discovery broadcasts are received with the screen off) and a
/// Wi-Fi lock, shows the mandatory persistent notification, and
/// owns the Flutter engine through EngineHost, so a revived
/// service revives the connection itself, not just the process.
///
/// Every lifecycle outcome is recorded to SharedPreferences so the
/// Dart side can show it in the in-app log: on OEM builds (MIUI /
/// HyperOS above all) a foreground service can be started and still
/// be killed by the vendor's own power manager, and the difference
/// between "never started", "crashed" and "killed later" decides
/// what the user has to change.
class KeepAliveService : Service() {
    private var multicastLock: WifiManager.MulticastLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onCreate() {
        super.onCreate()
        // The locks are an optimisation (reliable broadcast
        // reception, Wi-Fi staying awake); a failure to take one
        // must never take the service itself down.
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wifi.createMulticastLock("hyprconnect:discovery").apply {
                setReferenceCounted(false)
                acquire()
            }
            // Low-latency mode on API 29+: the plain full mode
            // still lets the radio doze, and the presenter stream
            // showed what that costs - motion packets held for
            // ~130 ms and flushed in bursts on a ~200 ms rhythm,
            // which no amount of desktop smoothing can undo.
            // Low-latency keeps the radio awake for exactly this
            // kind of real-time traffic while this foreground
            // service runs.
            val wifiMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL
            }
            @Suppress("DEPRECATION")
            wifiLock = wifi.createWifiLock(wifiMode, "hyprconnect:connection").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (e: Exception) {
            // Continue without the locks.
        }
        try {
            startForegroundWithNotification()
            record(this, "foreground since ${now()}")
        } catch (e: Exception) {
            record(this, "startForeground failed: ${e.javaClass.simpleName}: ${e.message}")
            throw e
        }
        // The service owns the connection's survival, so it also
        // owns the Flutter engine: (re)creating it here is what
        // brings the Dart side, and with it the TCP listener and
        // discovery, back after the system killed the process.
        // Before this, a revived service held locks and a
        // notification while nothing listened anymore.
        EngineHost.ensureStarted(applicationContext)
    }

    private fun startForegroundWithNotification() {
        val notification = buildNotification(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // The user swiped the app away: restart the service so the
        // connection survives without the task. Whether the OEM
        // honours this is exactly what the status record shows.
        record(this, "task removed at ${now()}, restarting")
        start(this)
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        record(this, "destroyed at ${now()}")
        multicastLock?.release()
        wifiLock?.release()
        super.onDestroy()
    }

    override fun onConfigurationChanged(
        newConfig: android.content.res.Configuration,
    ) {
        super.onConfigurationChanged(newConfig)
        // Locale changed: re-post so the wording follows the new
        // system language instead of the one at service start.
        updateConnectedDevices(this, connectedNames)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        const val CHANNEL_ID = "connection"
        const val NOTIFICATION_ID = 1
        private const val PREFS = "keep_alive"
        private const val KEY_STATUS = "status"

        private fun now(): String =
            java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
                .format(java.util.Date())

        fun record(context: Context, status: String) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_STATUS, status)
                .apply()
        }

        fun status(context: Context): String =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_STATUS, "never started") ?: "never started"

        /// Names of the paired devices currently connected, as
        /// last reported by the Dart side. Drives the persistent
        /// notification's text; empty means not connected.
        @Volatile
        private var connectedNames: List<String> = emptyList()

        /// Record the live connection state and refresh the
        /// persistent notification in place. Called by the Dart
        /// side on every connect, pair and disconnect. All wording
        /// comes from string resources, so the system locale picks
        /// the language; only the device names cross the bridge.
        fun updateConnectedDevices(context: Context, names: List<String>) {
            connectedNames = names
            // No isRunning guard: getRunningServices is
            // unreliable on OEM builds and silently skipped
            // the refresh, leaving "not connected" up while
            // the device was connected.
            try {
                val manager =
                    context.getSystemService(NotificationManager::class.java)
                manager.notify(NOTIFICATION_ID, buildNotification(context))
            } catch (e: Exception) {
                // Notification permission absent or revoked: the
                // service itself must keep running regardless.
            }
        }

        /// The persistent foreground notification: ongoing (not
        /// clearable), low priority, tap opens the app, text names
        /// the connected device(s) or the disconnected state.
        fun buildNotification(rawContext: Context): android.app.Notification {
            // A Service context does not follow the per-app locale
            // on its own; wrap it so string resources resolve in
            // the language the OS/app locale selects.
            val context = if (Build.VERSION.SDK_INT >=
                Build.VERSION_CODES.TIRAMISU
            ) {
                val locales = rawContext
                    .getSystemService(android.app.LocaleManager::class.java)
                    ?.applicationLocales
                val locale = if (locales != null && !locales.isEmpty) {
                    locales[0]
                } else {
                    null
                }
                if (locale != null) {
                    val config = android.content.res.Configuration()
                    // Android resource matching still keys Indonesian
                    // under its legacy language code.
                    val resourceLocale = if (locale.language == "id") {
                        java.util.Locale("in", locale.country)
                    } else {
                        locale
                    }
                    config.setLocales(
                        android.os.LocaleList(resourceLocale, locale),
                    )
                    rawContext.createConfigurationContext(config)
                } else {
                    rawContext
                }
            } else {
                rawContext
            }
            val manager =
                context.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    context.getString(R.string.notif_channel_connection),
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
            val launch = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
            val contentIntent = PendingIntent.getActivity(
                context,
                0,
                launch,
                PendingIntent.FLAG_UPDATE_CURRENT or
                    PendingIntent.FLAG_IMMUTABLE,
            )
            val names = connectedNames
            val text = if (names.isEmpty()) {
                context.getString(R.string.service_notif_not_connected)
            } else {
                context.getString(
                    R.string.service_notif_connected_to,
                    names.joinToString(", "),
                )
            }
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(
                    context.getString(R.string.service_notif_title),
                )
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setContentIntent(contentIntent)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .build()
        }

        fun isRunning(context: Context): Boolean {
            val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            @Suppress("DEPRECATION")
            return manager.getRunningServices(Int.MAX_VALUE).any {
                it.service.className == KeepAliveService::class.java.name
            }
        }

        /// Start (or nudge) the service and report what happened, so
        /// the caller can log it instead of guessing.
        fun start(context: Context): String {
            return try {
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, KeepAliveService::class.java),
                )
                "start requested at ${now()}, running=${isRunning(context)}"
            } catch (e: Exception) {
                val message = "start failed: ${e.javaClass.simpleName}: ${e.message}"
                record(context, message)
                message
            }
        }
    }
}

package io.github.shrljamil.hyprconnect_mobile

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.admin.DeviceAdminReceiver
import android.app.admin.DevicePolicyManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.Settings
import android.telephony.PhoneStateListener
import android.telephony.SignalStrength
import android.telephony.SubscriptionManager
import android.telephony.TelephonyCallback
import android.telephony.TelephonyDisplayInfo
import android.telephony.TelephonyManager
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/// Batch 2 native pieces: this phone's volume streams as
/// kdeconnect.systemvolume sinks, desktop notifications posted
/// on this phone (receivenotifications), device-admin locking
/// (lockdevice), the cellular connectivity report, and the
/// extra SFTP roots (SD card volumes plus user-chosen SAF
/// folders). Everything is lazy: listeners register only when
/// the Dart side asks, and nothing polls.

/// This phone's audio streams in the KDE sink shape:
/// {name, description, volume, maxVolume, muted, enabled}.
/// Volume is in stream steps (maxVolume is the step count),
/// exactly like a PulseAudio sink reports raw units.
object PhoneVolume {
    private val streams = listOf(
        Triple("music", AudioManager.STREAM_MUSIC, R.string.volume_stream_music),
        Triple("ring", AudioManager.STREAM_RING, R.string.volume_stream_ring),
        Triple(
            "notification",
            AudioManager.STREAM_NOTIFICATION,
            R.string.volume_stream_notification,
        ),
        Triple("alarm", AudioManager.STREAM_ALARM, R.string.volume_stream_alarm),
        Triple("call", AudioManager.STREAM_VOICE_CALL, R.string.volume_stream_call),
    )

    private var observer: ContentObserver? = null
    private var lastEmitMs = 0L

    fun sinks(context: Context): List<Map<String, Any>> {
        val audio = context.getSystemService(AudioManager::class.java)
            ?: return emptyList()
        return streams.map { (name, stream, labelRes) ->
            mapOf(
                "name" to name,
                "description" to context.getString(labelRes),
                "volume" to audio.getStreamVolume(stream),
                "maxVolume" to audio.getStreamMaxVolume(stream),
                "muted" to audio.isStreamMute(stream),
                "enabled" to (name == "music"),
            )
        }
    }

    /// Apply one desktop request ({name, volume} or
    /// {name, muted}); returns the sink's new state, or null
    /// for an unknown stream.
    fun apply(context: Context, name: String, volume: Int?, muted: Boolean?): Map<String, Any>? {
        val audio = context.getSystemService(AudioManager::class.java) ?: return null
        val entry = streams.firstOrNull { it.first == name } ?: return null
        val stream = entry.second
        try {
            if (volume != null) {
                val clamped = volume.coerceIn(0, audio.getStreamMaxVolume(stream))
                audio.setStreamVolume(stream, clamped, 0)
                // Setting the volume unmutes, like the desktop side.
                if (audio.isStreamMute(stream)) {
                    audio.adjustStreamVolume(stream, AudioManager.ADJUST_UNMUTE, 0)
                }
            } else if (muted != null) {
                audio.adjustStreamVolume(
                    stream,
                    if (muted) AudioManager.ADJUST_MUTE else AudioManager.ADJUST_UNMUTE,
                    0,
                )
            }
        } catch (_: SecurityException) {
            // Do-not-disturb can refuse ring/notification changes.
        }
        return sinks(context).firstOrNull { it["name"] == name }
    }

    /// Watch for volume changes made on the phone itself and
    /// tell Dart (throttled), so the desktop sliders stay true.
    fun startWatching(context: Context) {
        if (observer != null) return
        val obs = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                val now = System.currentTimeMillis()
                if (now - lastEmitMs < 300) return
                lastEmitMs = now
                NativeBridge.emit("phoneVolumeChanged", null)
            }
        }
        try {
            context.contentResolver.registerContentObserver(
                Settings.System.CONTENT_URI,
                true,
                obs,
            )
            observer = obs
        } catch (_: Exception) {
        }
    }
}

/// Desktop notifications shown on this phone
/// (receivenotifications). Posted local-only so the
/// notification listener never forwards them back, with a
/// delete intent so a swipe-away syncs the dismissal to the
/// desktop.
object DesktopNotifications {
    private const val CHANNEL_ID = "desktop_notifications"
    private const val TAG_PREFIX = "hyprconnect-desktop:"

    private fun intId(id: String): Int = id.hashCode() and 0x3fffffff

    fun show(context: Context, id: String, appName: String, title: String, text: String) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    context.getString(R.string.notif_channel_desktop),
                    NotificationManager.IMPORTANCE_DEFAULT,
                ),
            )
        }
        val openIntent = PendingIntent.getActivity(
            context,
            intId(id),
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val deleteIntent = PendingIntent.getBroadcast(
            context,
            intId(id),
            Intent(context, DesktopNotificationReceiver::class.java)
                .putExtra("id", id),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val heading = title.ifEmpty { appName }
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(heading)
            .setContentText(text)
            .setSubText(if (title.isNotEmpty() && appName.isNotEmpty()) appName else null)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setContentIntent(openIntent)
            .setDeleteIntent(deleteIntent)
            .setAutoCancel(true)
            .setLocalOnly(true)
            .build()
        try {
            manager.notify(TAG_PREFIX + id, intId(id), notification)
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS not granted.
        }
    }

    fun cancel(context: Context, id: String) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.cancel(TAG_PREFIX + id, intId(id))
    }
}

/// Swipe-away of a desktop notification on this phone.
class DesktopNotificationReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getStringExtra("id") ?: return
        NativeBridge.emit("desktopNotificationDismissed", mapOf("id" to id))
    }
}

/// Device-admin receiver for the lockdevice plugin. Only the
/// force-lock policy is requested; the user grants it on the
/// system device-admin page from the plugin settings.
class LockAdminReceiver : DeviceAdminReceiver()

object PhoneLock {
    fun adminComponent(context: Context): ComponentName =
        ComponentName(context, LockAdminReceiver::class.java)

    fun status(context: Context): Map<String, Any> {
        val policy = context.getSystemService(DevicePolicyManager::class.java)
        val keyguard = context.getSystemService(KeyguardManager::class.java)
        return mapOf(
            "adminActive" to (policy?.isAdminActive(adminComponent(context)) ?: false),
            "locked" to (keyguard?.isKeyguardLocked ?: false),
        )
    }

    /// Lock this phone now. False when device admin is not
    /// granted yet (the settings page explains the setup).
    fun lockNow(context: Context): Boolean {
        val policy = context.getSystemService(DevicePolicyManager::class.java)
            ?: return false
        if (!policy.isAdminActive(adminComponent(context))) return false
        return try {
            policy.lockNow()
            true
        } catch (_: SecurityException) {
            false
        }
    }

    fun openAdminSettings(context: Context) {
        val intent = Intent(DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN)
            .putExtra(DevicePolicyManager.EXTRA_DEVICE_ADMIN, adminComponent(context))
            .putExtra(
                DevicePolicyManager.EXTRA_ADD_EXPLANATION,
                context.getString(R.string.lock_admin_explanation),
            )
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            context.startActivity(intent)
        } catch (_: Exception) {
        }
    }
}

/// Cellular signal report in the KDE connectivity_report
/// shape: {"signalStrengths": {"<subId>": {"networkType":
/// "4G", "signalStrength": 3}}}. Needs READ_PHONE_STATE;
/// without it the report says so and carries nothing.
object ConnectivityReport {
    private var watching = false

    fun hasPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) ==
            PackageManager.PERMISSION_GRANTED

    fun report(context: Context): Map<String, Any> {
        if (!hasPermission(context)) {
            return mapOf("permission" to false, "signalStrengths" to emptyMap<String, Any>())
        }
        val strengths = HashMap<String, Any>()
        try {
            val subscriptions = context.getSystemService(SubscriptionManager::class.java)
            val telephony = context.getSystemService(TelephonyManager::class.java)
            val active = subscriptions?.activeSubscriptionInfoList ?: emptyList()
            if (active.isEmpty() && telephony != null) {
                // Emulators and single-SIM devices without an
                // active subscription list still report through
                // the default TelephonyManager.
                strengths["0"] = entry(telephony)
            } else {
                for (info in active) {
                    val manager = telephony?.createForSubscriptionId(info.subscriptionId)
                        ?: continue
                    strengths[info.subscriptionId.toString()] = entry(manager)
                }
            }
        } catch (_: SecurityException) {
        } catch (_: Exception) {
        }
        return mapOf("permission" to true, "signalStrengths" to strengths)
    }

    private fun entry(manager: TelephonyManager): Map<String, Any> {
        val level = try {
            manager.signalStrength?.level ?: 0
        } catch (_: Exception) {
            0
        }
        val type = try {
            @Suppress("DEPRECATION")
            networkTypeName(manager.dataNetworkType)
        } catch (_: Exception) {
            "Unknown"
        }
        return mapOf("networkType" to type, "signalStrength" to level)
    }

    /// Network type names as the stock plugin reports them.
    fun networkTypeName(type: Int): String = when (type) {
        TelephonyManager.NETWORK_TYPE_GPRS,
        TelephonyManager.NETWORK_TYPE_EDGE,
        TelephonyManager.NETWORK_TYPE_CDMA,
        TelephonyManager.NETWORK_TYPE_1xRTT,
        TelephonyManager.NETWORK_TYPE_IDEN,
        TelephonyManager.NETWORK_TYPE_GSM -> "2G"
        TelephonyManager.NETWORK_TYPE_UMTS,
        TelephonyManager.NETWORK_TYPE_EVDO_0,
        TelephonyManager.NETWORK_TYPE_EVDO_A,
        TelephonyManager.NETWORK_TYPE_HSDPA,
        TelephonyManager.NETWORK_TYPE_HSUPA,
        TelephonyManager.NETWORK_TYPE_HSPA,
        TelephonyManager.NETWORK_TYPE_EVDO_B,
        TelephonyManager.NETWORK_TYPE_EHRPD,
        TelephonyManager.NETWORK_TYPE_HSPAP,
        TelephonyManager.NETWORK_TYPE_TD_SCDMA -> "3G"
        TelephonyManager.NETWORK_TYPE_LTE,
        TelephonyManager.NETWORK_TYPE_IWLAN -> "4G"
        TelephonyManager.NETWORK_TYPE_NR -> "5G"
        TelephonyManager.NETWORK_TYPE_UNKNOWN -> "Unknown"
        else -> "Unknown"
    }

    /// Report changes as they happen; Dart throttles and
    /// dedupes before sending. Registered once, only with
    /// permission.
    fun startWatching(context: Context) {
        if (watching || !hasPermission(context)) return
        val telephony = context.getSystemService(TelephonyManager::class.java) ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val callback = object : TelephonyCallback(),
                    TelephonyCallback.SignalStrengthsListener,
                    TelephonyCallback.DisplayInfoListener {
                    override fun onSignalStrengthsChanged(signalStrength: SignalStrength) {
                        NativeBridge.emit("connectivityChanged", null)
                    }

                    override fun onDisplayInfoChanged(
                        telephonyDisplayInfo: TelephonyDisplayInfo,
                    ) {
                        NativeBridge.emit("connectivityChanged", null)
                    }
                }
                telephony.registerTelephonyCallback(context.mainExecutor, callback)
            } else {
                @Suppress("DEPRECATION")
                telephony.listen(
                    object : PhoneStateListener() {
                        @Deprecated("Deprecated in Java")
                        override fun onSignalStrengthsChanged(
                            signalStrength: SignalStrength?,
                        ) {
                            NativeBridge.emit("connectivityChanged", null)
                        }

                        @Deprecated("Deprecated in Java")
                        override fun onDataConnectionStateChanged(state: Int, networkType: Int) {
                            NativeBridge.emit("connectivityChanged", null)
                        }
                    },
                    PhoneStateListener.LISTEN_SIGNAL_STRENGTHS or
                        PhoneStateListener.LISTEN_DATA_CONNECTION_STATE,
                )
            }
            watching = true
        } catch (_: SecurityException) {
        } catch (_: Exception) {
        }
    }
}

/// Extra SFTP roots: every storage volume (internal storage,
/// SD card when present) plus user-chosen folders picked
/// through the system document-tree picker. The picker's
/// persisted URI grant is kept, and the folder's real path is
/// resolved so the native-filesystem SFTP server can serve it
/// and the desktop can mount it by path (multiPaths).
object SftpRoots {
    private const val PREFS = "sftp_roots"
    private const val KEY = "roots"

    fun volumes(context: Context): List<Map<String, Any>> {
        val storage = context.getSystemService(StorageManager::class.java)
            ?: return emptyList()
        return storage.storageVolumes.mapNotNull { volume ->
            val dir: File = volume.directory ?: return@mapNotNull null
            mapOf(
                "name" to volume.getDescription(context),
                "path" to dir.absolutePath,
                "primary" to volume.isPrimary,
                "removable" to volume.isRemovable,
            )
        }
    }

    fun custom(context: Context): List<Map<String, Any>> =
        read(context).map { root ->
            mapOf(
                "name" to root.optString("name"),
                "uri" to root.optString("uri"),
                "path" to root.optString("path"),
            )
        }

    private fun read(context: Context): List<JSONObject> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY, "[]") ?: "[]"
        return try {
            val array = JSONArray(raw)
            (0 until array.length()).map { array.getJSONObject(it) }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun write(context: Context, roots: List<JSONObject>) {
        val array = JSONArray()
        roots.forEach { array.put(it) }
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY, array.toString())
            .apply()
    }

    /// Store a folder the user just picked, taking the
    /// persisted grant so it survives reboots.
    fun addPicked(context: Context, uri: Uri, flags: Int): Map<String, Any>? {
        try {
            val takeFlags = flags and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            context.contentResolver.takePersistableUriPermission(uri, takeFlags)
        } catch (_: SecurityException) {
        }
        val path = resolvePath(uri) ?: return null
        val name = displayName(context, uri)
            ?: path.substringAfterLast('/').ifEmpty { path }
        val roots = read(context).filter { it.optString("uri") != uri.toString() }
            .toMutableList()
        val root = JSONObject()
            .put("name", name)
            .put("uri", uri.toString())
            .put("path", path)
        roots.add(root)
        write(context, roots)
        return mapOf("name" to name, "uri" to uri.toString(), "path" to path)
    }

    fun remove(context: Context, uriString: String) {
        try {
            context.contentResolver.releasePersistableUriPermission(
                Uri.parse(uriString),
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        } catch (_: Exception) {
        }
        write(context, read(context).filter { it.optString("uri") != uriString })
    }

    /// Document-tree URI to a real filesystem path:
    /// primary:Download/x -> /storage/emulated/0/Download/x,
    /// 1234-5678:Music -> /storage/1234-5678/Music (SD card).
    /// Null for providers without a backing path.
    fun resolvePath(uri: Uri): String? {
        return try {
            val documentId = DocumentsContract.getTreeDocumentId(uri)
            val parts = documentId.split(":", limit = 2)
            val volume = parts[0]
            val relative = parts.getOrElse(1) { "" }
            val base = if (volume.equals("primary", ignoreCase = true)) {
                "/storage/emulated/0"
            } else {
                "/storage/$volume"
            }
            if (relative.isEmpty()) base else "$base/$relative"
        } catch (_: Exception) {
            null
        }
    }

    private fun displayName(context: Context, uri: Uri): String? {
        return try {
            val documentUri = DocumentsContract.buildDocumentUriUsingTree(
                uri,
                DocumentsContract.getTreeDocumentId(uri),
            )
            context.contentResolver.query(
                documentUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }
}

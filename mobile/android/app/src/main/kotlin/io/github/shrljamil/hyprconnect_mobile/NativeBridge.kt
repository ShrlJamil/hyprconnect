package io.github.shrljamil.hyprconnect_mobile

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.app.NotificationCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/// The app's MethodChannel, registered on the engine with the
/// application context. It used to live in MainActivity, which
/// meant every native capability died with the activity; the
/// engine is now owned by EngineHost and can be started by the
/// keep-alive service with no activity anywhere, so the handlers
/// must not capture one. Intents that open system pages carry
/// FLAG_ACTIVITY_NEW_TASK for exactly that reason.
object NativeBridge {
    const val CHANNEL = "io.github.shrljamil.hyprconnect/native"
    private const val PAIRING_CHANNEL_ID = "pairing"

    @Volatile
    private var channel: MethodChannel? = null

    /// True while the presentation remote is on screen: the
    /// activity then consumes the volume keys and forwards them
    /// here instead of letting them change the system volume.
    @Volatile
    var presenterVolumeKeys: Boolean = false

    /// Forward one volume-key press to the Dart side. Called from
    /// MainActivity's key handling, on the main thread.
    fun onPresenterVolumeKey(up: Boolean) {
        channel?.invokeMethod("presenterVolumeKey", if (up) "up" else "down")
    }

    /// Events from native components that run before the Dart
    /// side has registered its handler (the notification listener
    /// is bound by the system, possibly into a fresh process):
    /// buffered here and flushed when Dart signals readiness, so
    /// a notification posted during engine startup is not lost.
    private val pendingEvents = ArrayDeque<Pair<String, Any?>>()

    @Volatile
    private var dartReady = false

    /// Forward one native event to Dart, buffering until the Dart
    /// handler exists. Always delivered on the main thread, which
    /// is where the channel requires calls to happen.
    fun emit(method: String, arguments: Any?) {
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            val ch = channel
            if (!dartReady || ch == null) {
                if (pendingEvents.size < 100) {
                    pendingEvents.addLast(method to arguments)
                }
            } else {
                ch.invokeMethod(method, arguments)
            }
        }
    }

    /// The Dart call waiting on the document-tree picker.
    @Volatile
    private var pendingSftpRootResult: MethodChannel.Result? = null

    /// The system folder picker answered (MainActivity
    /// forwards its activity result here).
    fun onSftpRootPicked(resultCode: Int, data: Intent?) {
        val result = pendingSftpRootResult ?: return
        pendingSftpRootResult = null
        val uri = data?.data
        val context = MainActivity.instance?.applicationContext
        if (resultCode != android.app.Activity.RESULT_OK || uri == null || context == null) {
            result.success(null)
            return
        }
        result.success(SftpRoots.addPicked(context, uri, data.flags))
    }

    fun register(engine: FlutterEngine, context: Context) {
        val app = context.applicationContext
        val methodChannel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        channel = methodChannel
        methodChannel
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startKeepAlive" -> {
                        result.success(KeepAliveService.start(app))
                    }
                    "keepAliveStatus" -> {
                        result.success(
                            "running=${KeepAliveService.isRunning(app)}, " +
                                "last: ${KeepAliveService.status(app)}",
                        )
                    }
                    "openAutostartSettings" -> {
                        result.success(openAutostartSettings(app))
                    }
                    "showPairingNotification" -> {
                        val name = call.argument<String>("deviceName") ?: ""
                        val id = call.argument<String>("deviceId") ?: ""
                        showPairingNotification(app, name, id)
                        result.success(null)
                    }
                    "cancelPairingNotification" -> {
                        val id = call.argument<String>("deviceId") ?: ""
                        val manager = app.getSystemService(NotificationManager::class.java)
                        manager.cancel(pairingNotificationId(id))
                        result.success(null)
                    }
                    "isIgnoringBatteryOptimizations" -> {
                        val power = app.getSystemService(Context.POWER_SERVICE) as PowerManager
                        result.success(power.isIgnoringBatteryOptimizations(app.packageName))
                    }
                    "openBatteryOptimizationSettings" -> {
                        openBatteryOptimizationSettings(app)
                        result.success(null)
                    }
                    "openNotificationSettings" -> {
                        openNotificationSettings(app)
                        result.success(null)
                    }
                    "appVersion" -> {
                        result.success(appVersion(app))
                    }
                    "canInstallPackages" -> {
                        result.success(
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                                app.packageManager.canRequestPackageInstalls(),
                        )
                    }
                    "openInstallPermissionSettings" -> {
                        try {
                            app.startActivity(
                                Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:${app.packageName}"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                            )
                        } catch (e: Exception) {
                            // Fall through: the install intent will
                            // surface the same page on its own.
                        }
                        result.success(null)
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path") ?: ""
                        result.success(installApk(app, path))
                    }
                    "setPresenterVolumeKeys" -> {
                        presenterVolumeKeys = call.argument<Boolean>("enabled") ?: false
                        result.success(null)
                    }
                    "batteryStatus" -> {
                        result.success(batteryStatus(app))
                    }
                    "exportToDownloads" -> {
                        val path = call.argument<String>("path") ?: ""
                        val name = call.argument<String>("name") ?: ""
                        result.success(exportToDownloads(app, path, name))
                    }
                    "hasAllFilesAccess" -> {
                        result.success(
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.R ||
                                Environment.isExternalStorageManager(),
                        )
                    }
                    "openAllFilesAccessSettings" -> {
                        openAllFilesAccessSettings(app)
                        result.success(null)
                    }
                    "startSftpServer" -> {
                        // Binding and key generation do not
                        // belong on the platform thread.
                        Thread {
                            val info = SftpServer.start(app.filesDir.absolutePath)
                            android.os.Handler(android.os.Looper.getMainLooper())
                                .post {
                                    result.success(
                                        info?.let {
                                            mapOf(
                                                "port" to it.port,
                                                "user" to it.user,
                                                "password" to it.password,
                                            )
                                        },
                                    )
                                }
                        }.start()
                    }
                    "stopSftpServer" -> {
                        SftpServer.stop()
                        result.success(null)
                    }
                    "eventsReady" -> {
                        dartReady = true
                        val ch = channel
                        while (pendingEvents.isNotEmpty()) {
                            val (method, arguments) = pendingEvents.removeFirst()
                            ch?.invokeMethod(method, arguments)
                        }
                        result.success(null)
                    }
                    "hasNotificationAccess" -> {
                        result.success(NotificationSyncService.hasAccess(app))
                    }
                    "openNotificationAccessSettings" -> {
                        openNotificationAccessSettings(app)
                        result.success(null)
                    }
                    "activeNotifications" -> {
                        result.success(
                            NotificationSyncService.instance
                                ?.activeNotificationBodies()
                                ?: emptyList<Map<String, Any?>>(),
                        )
                    }
                    "mediaSnapshot" -> {
                        result.success(
                            NotificationSyncService.instance?.mediaSnapshot()
                                ?: mapOf(
                                    "playerList" to emptyList<String>(),
                                    "states" to emptyList<Map<String, Any?>>(),
                                ),
                        )
                    }
                    "mediaControl" -> {
                        val player = call.argument<String>("player") ?: ""
                        val action = call.argument<String>("action") ?: ""
                        val value = (call.argument<Number>("value") ?: 0).toLong()
                        result.success(
                            NotificationSyncService.instance
                                ?.control(player, action, value) ?: false,
                        )
                    }
                    "notificationAction" -> {
                        val id = call.argument<String>("id") ?: ""
                        val action = call.argument<String>("action") ?: ""
                        result.success(
                            NotificationSyncService.instance
                                ?.performAction(id, action) ?: false,
                        )
                    }
                    "updateRemoteMedia" -> {
                        @Suppress("UNCHECKED_CAST")
                        val state = call.arguments as? Map<String, Any?>
                        RemoteMediaSession.update(app, state)
                        result.success(null)
                    }
                    "ringPhone" -> {
                        val name = call.argument<String>("deviceName") ?: ""
                        FindMyPhone.start(app, name)
                        result.success(null)
                    }
                    "launcherApps" -> {
                        result.success(launcherApps(app))
                    }
                    "albumArt" -> {
                        val url = call.argument<String>("albumArtUrl") ?: ""
                        // A remote cover is fetched here, off the
                        // platform thread.
                        Thread {
                            val bytes = NotificationSyncService.instance
                                ?.albumArtBytes(url)
                            android.os.Handler(android.os.Looper.getMainLooper())
                                .post { result.success(bytes) }
                        }.start()
                    }
                    "notificationReply" -> {
                        val replyId =
                            call.argument<String>("requestReplyId") ?: ""
                        val message = call.argument<String>("message") ?: ""
                        result.success(
                            NotificationSyncService.instance
                                ?.performReply(replyId, message) ?: false,
                        )
                    }
                    "defaultDeviceName" -> {
                        // The name a fresh identity starts with:
                        // the user's device name when set, else
                        // the phone model, like stock KDE Connect.
                        val global = try {
                            android.provider.Settings.Global.getString(
                                app.contentResolver,
                                android.provider.Settings.Global.DEVICE_NAME,
                            )
                        } catch (_: Exception) {
                            null
                        }
                        result.success(
                            global?.takeIf { it.isNotBlank() }
                                ?: android.os.Build.MODEL,
                        )
                    }
                    // ---- Batch 2 ----
                    "phoneSinks" -> {
                        PhoneVolume.startWatching(app)
                        result.success(PhoneVolume.sinks(app))
                    }
                    "setPhoneSink" -> {
                        val name = call.argument<String>("name") ?: ""
                        val volume = call.argument<Number>("volume")?.toInt()
                        val muted = call.argument<Boolean>("muted")
                        result.success(PhoneVolume.apply(app, name, volume, muted))
                    }
                    "showDesktopNotification" -> {
                        DesktopNotifications.show(
                            app,
                            call.argument<String>("id") ?: "",
                            call.argument<String>("appName") ?: "",
                            call.argument<String>("title") ?: "",
                            call.argument<String>("text") ?: "",
                        )
                        result.success(null)
                    }
                    "cancelDesktopNotification" -> {
                        DesktopNotifications.cancel(
                            app,
                            call.argument<String>("id") ?: "",
                        )
                        result.success(null)
                    }
                    "dismissPhoneNotification" -> {
                        val id = call.argument<String>("id") ?: ""
                        result.success(
                            NotificationSyncService.instance?.dismiss(id) ?: false,
                        )
                    }
                    "lockStatus" -> {
                        result.success(PhoneLock.status(app))
                    }
                    "openLockAdminSettings" -> {
                        PhoneLock.openAdminSettings(app)
                        result.success(null)
                    }
                    "lockPhone" -> {
                        result.success(PhoneLock.lockNow(app))
                    }
                    "connectivityReport" -> {
                        ConnectivityReport.startWatching(app)
                        result.success(ConnectivityReport.report(app))
                    }
                    "requestPhoneStatePermission" -> {
                        val activity = MainActivity.instance
                        if (activity == null) {
                            result.success(false)
                        } else {
                            activity.requestPermissions(
                                arrayOf(Manifest.permission.READ_PHONE_STATE),
                                MainActivity.REQUEST_PHONE_STATE,
                            )
                            result.success(true)
                        }
                    }
                    "sftpRoots" -> {
                        result.success(
                            mapOf(
                                "volumes" to SftpRoots.volumes(app),
                                "custom" to SftpRoots.custom(app),
                            ),
                        )
                    }
                    "pickSftpRoot" -> {
                        val activity = MainActivity.instance
                        if (activity == null) {
                            result.success(null)
                        } else {
                            pendingSftpRootResult = result
                            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                                .addFlags(
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                                )
                            try {
                                @Suppress("DEPRECATION")
                                activity.startActivityForResult(
                                    intent,
                                    MainActivity.REQUEST_SFTP_ROOT,
                                )
                            } catch (e: Exception) {
                                pendingSftpRootResult = null
                                result.success(null)
                            }
                        }
                    }
                    "removeSftpRoot" -> {
                        SftpRoots.remove(app, call.argument<String>("uri") ?: "")
                        result.success(null)
                    }
                    "capturePhoto" -> {
                        PhotoCapture.start(app) { path ->
                            android.os.Handler(android.os.Looper.getMainLooper())
                                .post { result.success(path) }
                        }
                    }
                    "remoteInput" -> {
                        @Suppress("UNCHECKED_CAST")
                        val body = call.argument<Map<String, Any?>>("body")
                            ?: emptyMap()
                        result.success(
                            InputReceiverService.instance?.apply(body) ?: false,
                        )
                    }
                    "accessibilityStatus" -> {
                        result.success(
                            mapOf(
                                "enabled" to InputReceiverService.isEnabled(app),
                                "running" to (InputReceiverService.instance != null),
                            ),
                        )
                    }
                    "openAccessibilitySettings" -> {
                        InputReceiverService.openSettings(app)
                        result.success(null)
                    }
                    "currentSsid" -> {
                        result.success(
                            mapOf(
                                "ssid" to TrustedNetwork.currentSsid(app),
                                "hasLocationPermission" to
                                    TrustedNetwork.hasLocationPermission(app),
                            ),
                        )
                    }
                    "requestLocationPermission" -> {
                        val activity = MainActivity.instance
                        if (activity == null) {
                            result.success(false)
                        } else {
                            activity.requestPermissions(
                                arrayOf(
                                    Manifest.permission.ACCESS_FINE_LOCATION,
                                    Manifest.permission.ACCESS_COARSE_LOCATION,
                                ),
                                MainActivity.REQUEST_LOCATION,
                            )
                            result.success(true)
                        }
                    }
                    "bluetoothStatus" -> {
                        result.success(BluetoothBackend.status(app))
                    }
                    "bluetoothStart" -> {
                        result.success(
                            BluetoothBackend.start(
                                app,
                                call.argument<String>("identity") ?: "",
                            ),
                        )
                    }
                    "bluetoothConnectBonded" -> {
                        result.success(
                            BluetoothBackend.connectBonded(
                                app,
                                call.argument<String>("identity") ?: "",
                            ),
                        )
                    }
                    "bluetoothStop" -> {
                        BluetoothBackend.stop()
                        result.success(null)
                    }
                    "requestBluetoothPermission" -> {
                        val activity = MainActivity.instance
                        if (activity == null ||
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.S
                        ) {
                            result.success(false)
                        } else {
                            activity.requestPermissions(
                                arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
                                MainActivity.REQUEST_BLUETOOTH,
                            )
                            result.success(true)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /// "1.0.0+4": the version name and build number of this
    /// install, in the same shape as the release tags.
    private fun appVersion(context: Context): String {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
        return "${info.versionName}+$code"
    }

    /// Open the system installer on a downloaded update APK.
    private fun installApk(context: Context, path: String): Boolean {
        return try {
            val file = java.io.File(path)
            val uri = androidx.core.content.FileProvider.getUriForFile(
                context,
                "${context.packageName}.fileprovider",
                file,
            )
            context.startActivity(
                Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, "application/vnd.android.package-archive")
                    flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_ACTIVITY_NEW_TASK
                },
            )
            true
        } catch (e: Exception) {
            false
        }
    }

    /// The phone's current battery state for the battery
    /// plugin: the sticky ACTION_BATTERY_CHANGED intent carries
    /// level, scale and charging status without a receiver ever
    /// having to be registered.
    private fun batteryStatus(context: Context): Map<String, Any> {
        val intent = context.registerReceiver(
            null,
            IntentFilter(Intent.ACTION_BATTERY_CHANGED),
        )
        val level = intent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = intent?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val status = intent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val percent = if (level >= 0 && scale > 0) level * 100 / scale else -1
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return mapOf("level" to percent, "charging" to charging)
    }

    /// Copy a file from the app's private staging folder into
    /// the public Download/HyprConnect folder through
    /// MediaStore, so received files are visible in the file
    /// manager. Returns the public display path, or null below
    /// Android 10 or on any failure.
    private fun exportToDownloads(context: Context, path: String, name: String): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val source = java.io.File(path)
        if (!source.exists()) return null
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/HyprConnect")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
            val ext = name.substringAfterLast('.', "")
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (mime != null) put(MediaStore.MediaColumns.MIME_TYPE, mime)
        }
        val uri = resolver.insert(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            values,
        ) ?: return null
        try {
            val stream = resolver.openOutputStream(uri)
            if (stream == null) {
                resolver.delete(uri, null, null)
                return null
            }
            stream.use { out ->
                source.inputStream().use { input -> input.copyTo(out) }
            }
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            // Read the real display name back: MediaStore
            // renames duplicates, and the app shows this path.
            var displayName = name
            resolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) displayName = cursor.getString(0)
            }
            return "Download/HyprConnect/$displayName"
        } catch (e: Exception) {
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            return null
        }
    }

    /// The system page where the user grants this app access
    /// to all files, which the SFTP server needs to serve the
    /// shared storage.
    private fun openAllFilesAccessSettings(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        try {
            context.startActivity(
                Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:${context.packageName}"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (e: Exception) {
            context.startActivity(
                Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }

    private fun pairingNotificationId(deviceId: String): Int =
        1000 + deviceId.hashCode() % 10000

    private fun showPairingNotification(context: Context, deviceName: String, deviceId: String) {
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                PAIRING_CHANNEL_ID,
                context.getString(R.string.notif_channel_pairing),
                NotificationManager.IMPORTANCE_HIGH,
            ),
        )
        val launch = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val contentIntent = PendingIntent.getActivity(
            context,
            pairingNotificationId(deviceId),
            launch,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(context, PAIRING_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(context.getString(R.string.pairing_notif_title))
            .setContentText(context.getString(R.string.pairing_notif_text, deviceName))
            .setContentIntent(contentIntent)
            .setAutoCancel(true)
            .build()
        manager.notify(pairingNotificationId(deviceId), notification)
    }

    /// Xiaomi's HyperOS / MIUI gates background survival behind
    /// its own Autostart switch, separate from the system battery
    /// exemption. Open that page when it exists; otherwise fall
    /// back to this app's system details page.
    private fun openAutostartSettings(context: Context): Boolean {
        val miui = Intent().apply {
            component = android.content.ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart.AutoStartManagementActivity",
            )
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            context.startActivity(miui)
            true
        } catch (e: Exception) {
            try {
                context.startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:${context.packageName}"),
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                true
            } catch (e2: Exception) {
                false
            }
        }
    }

    /// The settings page's "Persistent notification" row: the
    /// system notification settings for this app, where the
    /// keep-alive and pairing notifications are controlled.
    private fun openNotificationSettings(context: Context) {
        try {
            context.startActivity(
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
        } catch (e: Exception) {
            context.startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${context.packageName}"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }

    /// The system page where the user grants notification
    /// access, which the notification and multimedia plugins
    /// need before the listener service is ever bound.
    private fun openNotificationAccessSettings(context: Context) {
        try {
            context.startActivity(
                Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (e: Exception) {
            context.startActivity(
                Intent(Settings.ACTION_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }

    private fun openBatteryOptimizationSettings(context: Context) {
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        if (power.isIgnoringBatteryOptimizations(context.packageName)) return
        try {
            context.startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:${context.packageName}"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (e: Exception) {
            context.startActivity(
                Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        }
    }
    /// Launchable installed apps for the notification filter
    /// list: label plus package, deduplicated by package and
    /// sorted by label. Our own app is left out.
    private fun launcherApps(context: Context): List<Map<String, String>> {
        val intent = Intent(Intent.ACTION_MAIN).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val seen = HashMap<String, String>()
        try {
            val resolved = context.packageManager.queryIntentActivities(intent, 0)
            for (info in resolved) {
                val pkg = info.activityInfo.packageName
                if (pkg == context.packageName) continue
                if (!seen.containsKey(pkg)) {
                    seen[pkg] = info.loadLabel(context.packageManager).toString()
                }
            }
        } catch (_: Exception) {
        }
        return seen.entries
            .map { mapOf("package" to it.key, "label" to it.value) }
            .sortedBy { it["label"]?.lowercase() }
    }

    /// Content shared into this app from the Android share
    /// sheet. Files are copied into the app cache at once (the
    /// URI grants do not outlive the intent), then the share is
    /// handed to Dart, which asks for a target device. Runs on
    /// a background thread: a shared video can be large.
    fun handleShareIntent(context: Context, intent: Intent?) {
        if (intent == null) return
        if (intent.action != Intent.ACTION_SEND &&
            intent.action != Intent.ACTION_SEND_MULTIPLE
        ) {
            return
        }
        val app = context.applicationContext
        Thread {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
            val uris = ArrayList<Uri>()
            @Suppress("DEPRECATION")
            val single = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            if (single != null) uris.add(single)
            @Suppress("DEPRECATION")
            val multiple =
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            if (multiple != null) uris.addAll(multiple)
            val clip = intent.clipData
            if (clip != null) {
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i).uri?.let { uris.add(it) }
                }
            }
            val files = ArrayList<Map<String, Any>>()
            if (uris.isNotEmpty()) {
                val dir = java.io.File(
                    app.cacheDir,
                    "shared/${System.currentTimeMillis()}",
                )
                dir.mkdirs()
                val usedNames = HashSet<String>()
                for (uri in uris.distinct()) {
                    val staged = stageSharedFile(app, uri, dir, usedNames)
                    if (staged != null) files.add(staged)
                }
            }
            if (files.isEmpty() && text.isNullOrEmpty()) return@Thread
            val share = HashMap<String, Any?>()
            if (!text.isNullOrEmpty()) share["text"] = text
            if (files.isNotEmpty()) share["files"] = files
            emit("shareIntent", share)
        }.start()
    }

    private fun stageSharedFile(
        context: Context,
        uri: Uri,
        dir: java.io.File,
        usedNames: MutableSet<String>,
    ): Map<String, Any>? {
        return try {
            var name = "shared-file"
            context.contentResolver.query(uri, null, null, null, null)
                ?.use { cursor ->
                    val index = cursor.getColumnIndex(
                        android.provider.OpenableColumns.DISPLAY_NAME,
                    )
                    if (index >= 0 && cursor.moveToFirst()) {
                        cursor.getString(index)?.let { name = it }
                    }
                }
            name = name.substringAfterLast('/').substringAfterLast('\\')
                .trim().ifEmpty { "shared-file" }
            var candidate = name
            var counter = 1
            while (!usedNames.add(candidate)) {
                val dot = name.lastIndexOf('.')
                candidate = if (dot > 0) {
                    "${name.substring(0, dot)} ($counter)${name.substring(dot)}"
                } else {
                    "$name ($counter)"
                }
                counter++
            }
            val file = java.io.File(dir, candidate)
            val input = context.contentResolver.openInputStream(uri)
                ?: return null
            input.use { stream ->
                file.outputStream().use { out -> stream.copyTo(out) }
            }
            mapOf(
                "path" to file.absolutePath,
                "name" to candidate,
                "size" to file.length(),
            )
        } catch (_: Exception) {
            null
        }
    }
}

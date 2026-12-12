package io.github.shrljamil.hyprconnect_mobile

import android.app.Notification
import android.app.RemoteInput
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.UUID

/// Reads this phone's notifications and media sessions and hands
/// them to the Dart side, which forwards them to paired desktops
/// as kdeconnect.notification and kdeconnect.mpris packets. This
/// is the phone-to-desktop half of both plugins; the desktop half
/// (mirroring notifications, the multimedia panel) already speaks
/// the same protocol the stock KDE Connect app uses.
///
/// The system binds this service only after the user grants
/// notification access in system settings, and it binds it again
/// on its own after a reboot, which also makes it a second path
/// that revives the Flutter engine without the UI ever opening.
///
/// Notification icons ride along as packet payloads with a
/// payloadHash (MD5 of the PNG), exactly like the stock app;
/// the Dart side strips the internal icon bytes and package
/// name before the packet goes on the wire. Album art is
/// published as an albumArtUrl the desktop pulls back with a
/// kdeconnect.mpris.request, answered from the cache here.
class NotificationSyncService : NotificationListenerService() {

    private val handler = Handler(Looper.getMainLooper())

    /// Live notifications by their wire id, kept so a desktop
    /// action click or inline reply can find the PendingIntent
    /// it belongs to.
    private val active = LinkedHashMap<String, StatusBarNotification>()

    /// requestReplyId -> wire id of the notification that can be
    /// replied to. The id is minted here, exactly like the stock
    /// app: the desktop only echoes it back with the reply text.
    private val replyIds = HashMap<String, String>()

    /// Media controllers by player name (the owning app's label,
    /// which is what the desktop panel shows in its picker).
    private val controllers = LinkedHashMap<String, MediaController>()
    private val callbacks = HashMap<String, MediaController.Callback>()

    /// Album art by the albumArtUrl published for it, plus the
    /// last cache key per player so unchanged art is not
    /// re-encoded on every playback-state update.
    private val artByUrl = LinkedHashMap<String, ByteArray>()
    private val artKeyByPlayer = HashMap<String, Pair<String, String>>()

    private var sessionManager: MediaSessionManager? = null
    private val sessionsListener =
        MediaSessionManager.OnActiveSessionsChangedListener { sessions ->
            refreshSessions(sessions ?: emptyList())
        }

    override fun onListenerConnected() {
        super.onListenerConnected()
        instance = this
        // The listener is bound by the system, possibly into a
        // fresh process after a reboot: make sure the engine (and
        // with it discovery and the connection) comes up too.
        EngineHost.ensureStarted(applicationContext)
        try {
            val manager =
                getSystemService(Context.MEDIA_SESSION_SERVICE) as MediaSessionManager
            sessionManager = manager
            val component = ComponentName(this, NotificationSyncService::class.java)
            manager.addOnActiveSessionsChangedListener(sessionsListener, component)
            refreshSessions(manager.getActiveSessions(component))
        } catch (_: Exception) {
            // Without media-session access the notification half
            // still works; the panel simply stays empty.
        }
        // Rebuild the action/reply tables from what is already in
        // the shade. The Dart side asks for the snapshot itself
        // when a desktop connects or requests it, so nothing is
        // emitted here.
        try {
            for (sbn in activeNotifications ?: emptyArray()) {
                remember(sbn)
            }
        } catch (_: Exception) {
        }
    }

    override fun onListenerDisconnected() {
        try {
            sessionManager?.removeOnActiveSessionsChangedListener(sessionsListener)
        } catch (_: Exception) {
        }
        for ((name, callback) in callbacks) {
            try {
                controllers[name]?.unregisterCallback(callback)
            } catch (_: Exception) {
            }
        }
        callbacks.clear()
        controllers.clear()
        if (instance === this) instance = null
        super.onListenerDisconnected()
    }

    // ---- Notifications ------------------------------------------------

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        if (!forwardable(sbn)) return
        remember(sbn)
        NativeBridge.emit("phoneNotification", notificationBody(sbn, silent = false))
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification) {
        val id = wireId(sbn)
        val known = active.remove(id) != null
        replyIds.entries.removeAll { it.value == id }
        if (!known && !forwardable(sbn)) return
        NativeBridge.emit(
            "phoneNotification",
            mapOf("id" to id, "isCancel" to true),
        )
    }

    /// Dismiss one of this phone's notifications by its wire
    /// id (the status-bar key), because the user dismissed
    /// the mirrored copy on the desktop.
    fun dismiss(id: String): Boolean {
        return try {
            cancelNotification(id)
            true
        } catch (_: Exception) {
            false
        }
    }

    /// Our own notifications (keep-alive, pairing) never leave the
    /// phone, and a group summary would duplicate the children
    /// that are forwarded individually.
    private fun forwardable(sbn: StatusBarNotification): Boolean {
        if (sbn.packageName == packageName) return false
        val flags = sbn.notification.flags
        if (flags and Notification.FLAG_GROUP_SUMMARY != 0) return false
        return true
    }

    private fun remember(sbn: StatusBarNotification) {
        if (!forwardable(sbn)) return
        active[wireId(sbn)] = sbn
    }

    /// The KDE Connect notification id: the status-bar key, which
    /// is unique per notification and stable across updates.
    private fun wireId(sbn: StatusBarNotification): String = sbn.key

    /// One notification in the wire shape the daemon reads. A
    /// resent snapshot entry is marked silent so the desktop
    /// shows it quietly instead of popping it up again.
    private fun notificationBody(
        sbn: StatusBarNotification,
        silent: Boolean,
    ): Map<String, Any?> {
        val notification = sbn.notification
        val extras = notification.extras
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""
        val text = (
            extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
                ?: extras.getCharSequence(Notification.EXTRA_TEXT)
            )?.toString() ?: ""
        val appName = try {
            val info = packageManager.getApplicationInfo(sbn.packageName, 0)
            packageManager.getApplicationLabel(info).toString()
        } catch (_: Exception) {
            sbn.packageName
        }
        val actions = ArrayList<String>()
        var replyId: String? = null
        for (action in notification.actions ?: emptyArray()) {
            val label = action.title?.toString() ?: continue
            actions.add(label)
            val hasRemoteInput = action.remoteInputs?.any {
                it.resultKey != null
            } == true
            if (hasRemoteInput && replyId == null) {
                replyId = replyIds.entries.firstOrNull { it.value == wireId(sbn) }?.key
                    ?: UUID.randomUUID().toString().also {
                        replyIds[it] = wireId(sbn)
                    }
            }
        }
        val lowImportance = try {
            val ranking = Ranking()
            currentRanking?.getRanking(sbn.key, ranking) == true &&
                ranking.importance < android.app.NotificationManager.IMPORTANCE_DEFAULT
        } catch (_: Exception) {
            false
        }
        val body = LinkedHashMap<String, Any?>()
        body["id"] = wireId(sbn)
        body["appName"] = appName
        body["title"] = title
        body["text"] = text
        body["ticker"] = notification.tickerText?.toString()
            ?: if (title.isNotEmpty()) "$title: $text" else text
        body["time"] = sbn.postTime.toString()
        body["isClearable"] = sbn.isClearable
        body["silent"] = silent || lowImportance
        if (actions.isNotEmpty()) body["actions"] = actions
        if (replyId != null) body["requestReplyId"] = replyId
        // Internal fields for the Dart side, stripped before the
        // wire: the package drives the per-app filter, the icon
        // bytes become the packet payload. payloadHash (MD5 of
        // the PNG) is a wire field, always sent like the stock
        // app sends it, so a desktop that caches icons by hash
        // can tell whether it already has this one.
        body["_package"] = sbn.packageName
        val iconPng = iconPng(sbn)
        if (iconPng != null) {
            body["payloadHash"] = md5Hex(iconPng)
            body["_iconPng"] = iconPng
        }
        return body
    }

    /// The app icon for one notification as PNG bytes, capped
    /// at 128 pixels: the notification's large icon when it has
    /// one, else its small icon, else the app's launcher icon.
    private fun iconPng(sbn: StatusBarNotification): ByteArray? {
        @Suppress("DEPRECATION")
        val largeBitmap = sbn.notification.largeIcon
        val bitmap: Bitmap? = if (largeBitmap != null) {
            scaleBitmap(largeBitmap, 128)
        } else {
            val drawable: Drawable? = try {
                sbn.notification.smallIcon?.loadDrawable(this)
                    ?: packageManager.getApplicationIcon(sbn.packageName)
            } catch (_: Exception) {
                null
            }
            drawable?.let { drawableToBitmap(it, 128) }
        }
        if (bitmap == null) return null
        val out = ByteArrayOutputStream()
        return if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) {
            out.toByteArray()
        } else {
            null
        }
    }

    private fun drawableToBitmap(drawable: Drawable, maxSize: Int): Bitmap? {
        if (drawable is BitmapDrawable && drawable.bitmap != null) {
            return scaleBitmap(drawable.bitmap, maxSize)
        }
        val width = drawable.intrinsicWidth.takeIf { it > 0 } ?: maxSize
        val height = drawable.intrinsicHeight.takeIf { it > 0 } ?: maxSize
        val scale = minOf(1f, maxSize.toFloat() / maxOf(width, height))
        val bitmap = Bitmap.createBitmap(
            maxOf(1, (width * scale).toInt()),
            maxOf(1, (height * scale).toInt()),
            Bitmap.Config.ARGB_8888,
        )
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, canvas.width, canvas.height)
        drawable.draw(canvas)
        return bitmap
    }

    private fun scaleBitmap(bitmap: Bitmap, maxSize: Int): Bitmap {
        val largest = maxOf(bitmap.width, bitmap.height)
        if (largest <= maxSize) return bitmap
        val scale = maxSize.toFloat() / largest
        return Bitmap.createScaledBitmap(
            bitmap,
            maxOf(1, (bitmap.width * scale).toInt()),
            maxOf(1, (bitmap.height * scale).toInt()),
            true,
        )
    }

    private fun md5Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("MD5").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    /// Every notification currently in the shade, as a silent
    /// resend: the answer to kdeconnect.notification.request.
    fun activeNotificationBodies(): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        try {
            for (sbn in activeNotifications ?: emptyArray()) {
                if (!forwardable(sbn)) continue
                remember(sbn)
                out.add(notificationBody(sbn, silent = true))
            }
        } catch (_: Exception) {
        }
        return out
    }

    /// A desktop action click: fire the matching action's
    /// PendingIntent on the phone notification.
    fun performAction(id: String, label: String): Boolean {
        val sbn = active[id] ?: return false
        val action = sbn.notification.actions?.firstOrNull {
            it.title?.toString() == label
        } ?: return false
        return try {
            action.actionIntent?.send()
            true
        } catch (_: Exception) {
            false
        }
    }

    /// A desktop inline reply: fill the action's RemoteInput with
    /// the text and fire its PendingIntent, the same path the
    /// shade's own reply box takes.
    fun performReply(requestReplyId: String, message: String): Boolean {
        val id = replyIds[requestReplyId] ?: return false
        val sbn = active[id] ?: return false
        val action = sbn.notification.actions?.firstOrNull {
            it.remoteInputs?.isNotEmpty() == true
        } ?: return false
        val remoteInputs = action.remoteInputs ?: return false
        return try {
            val intent = Intent()
            val bundle = Bundle()
            for (input in remoteInputs) {
                bundle.putCharSequence(input.resultKey, message)
            }
            RemoteInput.addResultsToIntent(remoteInputs, intent, bundle)
            action.actionIntent?.send(this, 0, intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    // ---- Media sessions -------------------------------------------------

    private fun playerName(controller: MediaController): String {
        val pkg = controller.packageName
        val label = try {
            val info = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(info).toString()
        } catch (_: Exception) {
            pkg
        }
        // Two sessions from apps with the same label would collide
        // in the desktop picker; keep the first one's plain label
        // and qualify the rest with their package.
        val existing = controllers[label]
        return if (existing == null || existing.sessionToken == controller.sessionToken) {
            label
        } else {
            "$label ($pkg)"
        }
    }

    private fun refreshSessions(sessions: List<MediaController>) {
        val next = LinkedHashMap<String, MediaController>()
        for (controller in sessions) {
            if (controller.packageName == packageName) continue
            next[playerName(controller)] = controller
        }
        // Drop controllers whose session ended.
        for (name in controllers.keys.toList()) {
            if (!next.containsKey(name)) {
                callbacks.remove(name)?.let { callback ->
                    try {
                        controllers[name]?.unregisterCallback(callback)
                    } catch (_: Exception) {
                    }
                }
            }
        }
        controllers.clear()
        controllers.putAll(next)
        for ((name, controller) in controllers) {
            if (!callbacks.containsKey(name)) {
                val callback = object : MediaController.Callback() {
                    override fun onMetadataChanged(metadata: MediaMetadata?) {
                        publishState(name)
                    }

                    override fun onPlaybackStateChanged(state: PlaybackState?) {
                        publishState(name)
                    }

                    override fun onSessionDestroyed() {
                        handler.post {
                            try {
                                val component = ComponentName(
                                    this@NotificationSyncService,
                                    NotificationSyncService::class.java,
                                )
                                refreshSessions(
                                    sessionManager?.getActiveSessions(component)
                                        ?: emptyList(),
                                )
                            } catch (_: Exception) {
                            }
                        }
                    }
                }
                callbacks[name] = callback
                try {
                    controller.registerCallback(callback, handler)
                } catch (_: Exception) {
                }
            }
        }
        publishPlayerList()
        for (name in controllers.keys) publishState(name)
    }

    private fun publishPlayerList() {
        NativeBridge.emit(
            "phonePlayerList",
            mapOf("playerList" to controllers.keys.toList()),
        )
    }

    private fun publishState(name: String) {
        val body = stateBody(name) ?: return
        NativeBridge.emit("phoneMediaState", body)
    }

    /// One player's state in the wire shape the desktop panel
    /// reads: position and length in milliseconds, volume as a
    /// percentage of the music stream.
    fun stateBody(name: String): Map<String, Any?>? {
        val controller = controllers[name] ?: return null
        val metadata = controller.metadata
        val state = controller.playbackState
        val title = metadata?.getString(MediaMetadata.METADATA_KEY_TITLE)
            ?: metadata?.getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE)
            ?: ""
        val artist = metadata?.getString(MediaMetadata.METADATA_KEY_ARTIST)
            ?: metadata?.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST)
            ?: ""
        val album = metadata?.getString(MediaMetadata.METADATA_KEY_ALBUM) ?: ""
        val length = metadata?.getLong(MediaMetadata.METADATA_KEY_DURATION) ?: 0L
        val playing = state?.state == PlaybackState.STATE_PLAYING ||
            state?.state == PlaybackState.STATE_BUFFERING
        var pos = state?.position ?: 0L
        if (playing && state != null && state.playbackSpeed > 0f) {
            val elapsed = android.os.SystemClock.elapsedRealtime() -
                state.lastPositionUpdateTime
            if (elapsed > 0) pos += (elapsed * state.playbackSpeed).toLong()
        }
        if (pos < 0) pos = 0
        val actions = state?.actions ?: 0L
        val audio = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val maxVolume = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        val volume = if (maxVolume > 0) {
            audio.getStreamVolume(AudioManager.STREAM_MUSIC) * 100 / maxVolume
        } else {
            0
        }
        return mapOf(
            "player" to name,
            "title" to title,
            "artist" to artist,
            "album" to album,
            "isPlaying" to playing,
            "pos" to pos,
            "length" to if (length > 0) length else 0L,
            "volume" to volume,
            "canPlay" to (actions and PlaybackState.ACTION_PLAY != 0L),
            "canPause" to (actions and PlaybackState.ACTION_PAUSE != 0L),
            "canGoNext" to (actions and PlaybackState.ACTION_SKIP_TO_NEXT != 0L),
            "canGoPrevious" to
                (actions and PlaybackState.ACTION_SKIP_TO_PREVIOUS != 0L),
            "canSeek" to (actions and PlaybackState.ACTION_SEEK_TO != 0L),
            "albumArtUrl" to albumArtUrl(name, metadata, title, album),
        )
    }

    /// The albumArtUrl published for one player: a stable
    /// file:// style name derived from the art hash, answered
    /// from the cache when the desktop pulls it. Empty when the
    /// session carries no art. The bytes are encoded once per
    /// track, not on every state update.
    private fun albumArtUrl(
        player: String,
        metadata: MediaMetadata?,
        title: String,
        album: String,
    ): String {
        if (metadata == null) return ""
        val uri = metadata.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI)
            ?: metadata.getString(MediaMetadata.METADATA_KEY_ART_URI)
            ?: metadata.getString(MediaMetadata.METADATA_KEY_DISPLAY_ICON_URI)
        val key = "$title|$album|${uri ?: ""}"
        artKeyByPlayer[player]?.let { (oldKey, oldUrl) ->
            if (oldKey == key) return oldUrl
        }
        val bitmap0 = metadata.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            ?: metadata.getBitmap(MediaMetadata.METADATA_KEY_ART)
            ?: metadata.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON)
        if (bitmap0 == null && uri != null &&
            (uri.startsWith("http://") || uri.startsWith("https://"))
        ) {
            artKeyByPlayer[player] = key to uri
            return uri
        }
        val bitmap = metadata.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            ?: metadata.getBitmap(MediaMetadata.METADATA_KEY_ART)
            ?: metadata.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON)
        val bytes: ByteArray? = when {
            bitmap != null -> {
                val out = ByteArrayOutputStream()
                if (scaleBitmap(bitmap, 512)
                        .compress(Bitmap.CompressFormat.JPEG, 85, out)
                ) {
                    out.toByteArray()
                } else {
                    null
                }
            }
            !uri.isNullOrEmpty() -> readArtUri(uri)
            else -> null
        }
        if (bytes == null || bytes.isEmpty() || bytes.size > 8_000_000) {
            artKeyByPlayer.remove(player)
            return ""
        }
        val url = "file:///hyprconnect/album-art/${md5Hex(bytes)}.jpg"
        artByUrl[url] = bytes
        while (artByUrl.size > 8) {
            artByUrl.remove(artByUrl.keys.first())
        }
        artKeyByPlayer[player] = key to url
        return url
    }

    /// Art that only exists as a URI (content:// from the
    /// player, or a remote http(s) cover). Read with a size cap;
    /// any failure simply means no art is published.
    fun readArtUri(uri: String): ByteArray? {
        return try {
            val stream = if (uri.startsWith("http://") ||
                uri.startsWith("https://")
            ) {
                java.net.URL(uri).openStream()
            } else {
                contentResolver.openInputStream(Uri.parse(uri))
            } ?: return null
            stream.use { input ->
                val out = ByteArrayOutputStream()
                val buffer = ByteArray(16 * 1024)
                var total = 0
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > 8_000_000) return null
                    out.write(buffer, 0, read)
                }
                out.toByteArray()
            }
        } catch (_: Exception) {
            null
        }
    }

    /// Art bytes for a desktop pull of [albumArtUrl], or null
    /// when that art is no longer cached.
    fun albumArtBytes(albumArtUrl: String): ByteArray? =
        artByUrl[albumArtUrl] ?: readArtUri(albumArtUrl)?.also {
            artByUrl[albumArtUrl] = it
        }

    /// Player list plus every player's state: the snapshot the
    /// Dart side sends when a desktop connects or asks.
    fun mediaSnapshot(): Map<String, Any?> {
        return mapOf(
            "playerList" to controllers.keys.toList(),
            "states" to controllers.keys.mapNotNull { stateBody(it) },
        )
    }

    /// A desktop transport command for one player. Seek arrives
    /// as SetPosition in microseconds (the daemon's phone_seek
    /// conversion), volume as a percentage.
    fun control(player: String, action: String, value: Long): Boolean {
        val controller = controllers[player] ?: return false
        val transport = controller.transportControls
        return try {
            when (action) {
                "Play" -> transport.play()
                "Pause" -> transport.pause()
                "PlayPause" -> {
                    if (controller.playbackState?.state ==
                        PlaybackState.STATE_PLAYING
                    ) {
                        transport.pause()
                    } else {
                        transport.play()
                    }
                }
                "Next" -> transport.skipToNext()
                "Previous" -> transport.skipToPrevious()
                "Stop" -> transport.stop()
                "Seek" -> {
                    val pos = controller.playbackState?.position ?: 0L
                    transport.seekTo(pos + value / 1000)
                }
                "SetPosition" -> transport.seekTo(value / 1000)
                "SetVolume" -> {
                    val audio =
                        getSystemService(Context.AUDIO_SERVICE) as AudioManager
                    val maxVolume =
                        audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                    val level = (value.coerceIn(0, 100) * maxVolume / 100).toInt()
                    audio.setStreamVolume(AudioManager.STREAM_MUSIC, level, 0)
                }
                else -> return false
            }
            // Playback callbacks usually report the change, but a
            // volume change has no session callback: republish so
            // the desktop slider settles on the real level.
            handler.postDelayed({ publishState(player) }, 300)
            true
        } catch (_: Exception) {
            false
        }
    }

    companion object {
        /// The bound instance, when notification access is granted
        /// and the system has connected the listener.
        @Volatile
        var instance: NotificationSyncService? = null
            private set

        /// Whether the user has granted notification access. Read
        /// from the system's enabled-listeners setting, the same
        /// place the settings page writes.
        fun hasAccess(context: Context): Boolean {
            val enabled = android.provider.Settings.Secure.getString(
                context.contentResolver,
                "enabled_notification_listeners",
            ) ?: return false
            val component = ComponentName(
                context,
                NotificationSyncService::class.java,
            ).flattenToString()
            return enabled.split(':').any { it == component }
        }
    }
}

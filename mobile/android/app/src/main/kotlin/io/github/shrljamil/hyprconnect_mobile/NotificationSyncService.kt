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
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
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
/// Notification icons and album art are not published yet: the
/// daemon accepts both as packet payloads, but wiring the payload
/// channel for them is a separate step. Everything else the
/// daemon reads (title, text, actions, reply id, player state)
/// is sent.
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
        return body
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
            "albumArtUrl" to "",
        )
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

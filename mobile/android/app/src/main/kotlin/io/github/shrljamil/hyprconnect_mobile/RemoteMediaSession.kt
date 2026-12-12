package io.github.shrljamil.hyprconnect_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.MediaMetadata
import android.media.VolumeProvider
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.view.KeyEvent
import java.io.File

/// Mirrors a paired desktop's media player into a local Android
/// media session, so the system media controls (the Control
/// Center / quick-settings tile, lock screen, media button
/// routing) show and drive the desktop player exactly like a
/// local one. This is the desktop-to-phone half of the
/// multimedia plugin; NotificationSyncService is the reverse.
///
/// The Dart side owns the truth: it picks which desktop player
/// is primary and pushes its state here on every kdeconnect.mpris
/// update, and transport callbacks from the system UI are
/// emitted back to Dart, which forwards them to the desktop as
/// kdeconnect.mpris.request packets. Nothing is played locally,
/// so no audio focus is ever requested.
///
/// The mirrored session belongs to this app's own package, and
/// NotificationSyncService already skips own-package sessions
/// and notifications, so the mirror is never published back to
/// the desktop as a phone player.
///
/// The keep-alive foreground service keeps its connectedDevice
/// type only: adding mediaPlayback would put its boot and
/// background starts under the stricter Android 14 rules for
/// that type, while the process is already kept alive anyway.
/// The media notification below is a plain ongoing notification,
/// which is what the system media controls key on.
object RemoteMediaSession {
    private const val CHANNEL_ID = "remote_media"
    private const val NOTIFICATION_ID = 3
    const val ACTION_CONTROL =
        "io.github.shrljamil.hyprconnect_mobile.REMOTE_MEDIA_CONTROL"
    const val EXTRA_ACTION = "action"

    private var session: MediaSession? = null
    private var volumeProvider: VolumeProvider? = null
    private var artPath: String? = null
    private var artBitmap: android.graphics.Bitmap? = null

    /// Publish [state] (the Dart side's mirror map) as the local
    /// session, creating the session on first use. A null state
    /// clears the session and its notification: no desktop
    /// player, a disconnect, or the plugin switched off.
    @Synchronized
    fun update(context: Context, state: Map<String, Any?>?) {
        val app = context.applicationContext
        if (state == null) {
            clear(app)
            return
        }
        val mediaSession = session ?: createSession(app).also { session = it }

        val title = state["title"] as? String ?: ""
        val artist = state["artist"] as? String ?: ""
        val album = state["album"] as? String ?: ""
        val player = state["player"] as? String ?: ""
        val deviceName = state["deviceName"] as? String ?: ""
        val isPlaying = state["isPlaying"] as? Boolean ?: false
        val posMs = (state["posMs"] as? Number)?.toLong() ?: 0L
        val lengthMs = (state["lengthMs"] as? Number)?.toLong() ?: 0L
        val volume = ((state["volume"] as? Number)?.toInt() ?: 0)
            .coerceIn(0, 100)
        val canPlay = state["canPlay"] as? Boolean ?: false
        val canPause = state["canPause"] as? Boolean ?: false
        val canNext = state["canGoNext"] as? Boolean ?: false
        val canPrevious = state["canGoPrevious"] as? Boolean ?: false
        val canSeek = state["canSeek"] as? Boolean ?: false
        val newArtPath = state["artPath"] as? String
        if (newArtPath != artPath) {
            artPath = newArtPath
            artBitmap = decodeArt(newArtPath)
        }

        val metadata = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
            .putString(MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE, artist)
            .putString(MediaMetadata.METADATA_KEY_ALBUM, album)
            .putString(
                MediaMetadata.METADATA_KEY_DISPLAY_DESCRIPTION,
                listOf(player, deviceName)
                    .filter { it.isNotEmpty() }
                    .joinToString(" · "),
            )
            .putLong(MediaMetadata.METADATA_KEY_DURATION, lengthMs)
        artBitmap?.let {
            metadata.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, it)
            metadata.putBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON, it)
        }
        mediaSession.setMetadata(metadata.build())

        var actions = PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_STOP
        if (canPlay || !isPlaying) actions = actions or PlaybackState.ACTION_PLAY
        if (canPause || isPlaying) actions = actions or PlaybackState.ACTION_PAUSE
        if (canNext) actions = actions or PlaybackState.ACTION_SKIP_TO_NEXT
        if (canPrevious) {
            actions = actions or PlaybackState.ACTION_SKIP_TO_PREVIOUS
        }
        if (canSeek) actions = actions or PlaybackState.ACTION_SEEK_TO
        mediaSession.setPlaybackState(
            PlaybackState.Builder()
                .setState(
                    if (isPlaying) {
                        PlaybackState.STATE_PLAYING
                    } else {
                        PlaybackState.STATE_PAUSED
                    },
                    posMs.coerceAtLeast(0L),
                    if (isPlaying) 1.0f else 0.0f,
                )
                .setActions(actions)
                .build(),
        )
        volumeProvider?.currentVolume = volume
        mediaSession.isActive = true
        postNotification(
            app,
            mediaSession,
            title = title,
            artist = artist,
            player = player,
            deviceName = deviceName,
            isPlaying = isPlaying,
            canNext = canNext,
            canPrevious = canPrevious,
        )
    }

    @Synchronized
    private fun clear(context: Context) {
        session?.let {
            it.isActive = false
            it.release()
        }
        session = null
        volumeProvider = null
        artPath = null
        artBitmap = null
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.cancel(NOTIFICATION_ID)
    }

    private fun createSession(context: Context): MediaSession {
        val mediaSession = MediaSession(context, "HyprConnectRemote")
        @Suppress("DEPRECATION")
        mediaSession.setFlags(
            MediaSession.FLAG_HANDLES_MEDIA_BUTTONS or
                MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS,
        )
        val launch = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        mediaSession.setSessionActivity(
            PendingIntent.getActivity(
                context,
                0,
                launch,
                PendingIntent.FLAG_UPDATE_CURRENT or
                    PendingIntent.FLAG_IMMUTABLE,
            ),
        )
        // Remote volume: the tile's slider and the volume keys
        // while this session is the media-button target drive
        // the desktop player's volume, not the phone's stream.
        val provider = object : VolumeProvider(
            VOLUME_CONTROL_ABSOLUTE,
            100,
            0,
        ) {
            override fun onSetVolumeTo(volume: Int) {
                emitControl("SetVolume", volume.coerceIn(0, 100).toLong())
            }

            override fun onAdjustVolume(direction: Int) {
                val next = (currentVolume + direction * 5).coerceIn(0, 100)
                emitControl("SetVolume", next.toLong())
            }
        }
        volumeProvider = provider
        mediaSession.setPlaybackToRemote(provider)
        mediaSession.setCallback(object : MediaSession.Callback() {
            override fun onPlay() = emitControl("Play")
            override fun onPause() = emitControl("Pause")
            override fun onSkipToNext() = emitControl("Next")
            override fun onSkipToPrevious() = emitControl("Previous")
            override fun onStop() = emitControl("Stop")
            override fun onSeekTo(pos: Long) = emitControl("SeekTo", pos)

            override fun onMediaButtonEvent(
                mediaButtonIntent: Intent,
            ): Boolean {
                val event = mediaButtonIntent.getParcelableExtra<KeyEvent>(
                    Intent.EXTRA_KEY_EVENT,
                ) ?: return super.onMediaButtonEvent(mediaButtonIntent)
                if (event.action != KeyEvent.ACTION_DOWN) return true
                return when (event.keyCode) {
                    KeyEvent.KEYCODE_MEDIA_PLAY -> {
                        emitControl("Play")
                        true
                    }
                    KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                        emitControl("Pause")
                        true
                    }
                    KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                    KeyEvent.KEYCODE_HEADSETHOOK,
                    -> {
                        emitControl("PlayPause")
                        true
                    }
                    KeyEvent.KEYCODE_MEDIA_NEXT -> {
                        emitControl("Next")
                        true
                    }
                    KeyEvent.KEYCODE_MEDIA_PREVIOUS -> {
                        emitControl("Previous")
                        true
                    }
                    KeyEvent.KEYCODE_MEDIA_STOP -> {
                        emitControl("Stop")
                        true
                    }
                    else -> super.onMediaButtonEvent(mediaButtonIntent)
                }
            }
        })
        return mediaSession
    }

    /// One transport command from the system UI, handed to Dart
    /// for routing to the mirrored desktop player.
    fun emitControl(action: String, value: Long = 0L) {
        NativeBridge.emit(
            "remoteMediaControl",
            mapOf("action" to action, "value" to value),
        )
    }

    private fun decodeArt(path: String?): android.graphics.Bitmap? {
        if (path.isNullOrEmpty()) return null
        return try {
            val file = File(path)
            if (!file.isFile) return null
            // Bound the decode: tile art never needs more than a
            // few hundred pixels, and desktop art can be large.
            val bounds = BitmapFactory.Options().apply {
                inJustDecodeBounds = true
            }
            BitmapFactory.decodeFile(path, bounds)
            var sample = 1
            while (
                bounds.outWidth / (sample * 2) >= 512 &&
                bounds.outHeight / (sample * 2) >= 512
            ) {
                sample *= 2
            }
            BitmapFactory.decodeFile(
                path,
                BitmapFactory.Options().apply { inSampleSize = sample },
            )
        } catch (_: Exception) {
            null
        }
    }

    /// The media-style notification the system media controls
    /// attach to. Actions broadcast back into this process,
    /// where RemoteMediaReceiver forwards them like session
    /// callbacks.
    private fun postNotification(
        context: Context,
        mediaSession: MediaSession,
        title: String,
        artist: String,
        player: String,
        deviceName: String,
        isPlaying: Boolean,
        canNext: Boolean,
        canPrevious: Boolean,
    ) {
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.notif_channel_remote_media),
                NotificationManager.IMPORTANCE_LOW,
            ),
        )
        fun actionIntent(action: String, requestCode: Int): PendingIntent {
            val intent = Intent(context, RemoteMediaReceiver::class.java)
                .setAction(ACTION_CONTROL)
                .putExtra(EXTRA_ACTION, action)
            return PendingIntent.getBroadcast(
                context,
                requestCode,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or
                    PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val launch = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val builder = Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title.ifEmpty { player })
            .setContentText(
                listOf(artist, deviceName)
                    .filter { it.isNotEmpty() }
                    .joinToString(" · "),
            )
            .setContentIntent(
                PendingIntent.getActivity(
                    context,
                    0,
                    launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or
                        PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOngoing(isPlaying)
            .setOnlyAlertOnce(true)
        artBitmap?.let { builder.setLargeIcon(it) }
        val compact = ArrayList<Int>()
        if (canPrevious) {
            compact.add(0)
            builder.addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_previous,
                    "Previous",
                    actionIntent("Previous", 1),
                ).build(),
            )
        }
        compact.add(compact.size)
        builder.addAction(
            Notification.Action.Builder(
                if (isPlaying) {
                    android.R.drawable.ic_media_pause
                } else {
                    android.R.drawable.ic_media_play
                },
                if (isPlaying) "Pause" else "Play",
                actionIntent(if (isPlaying) "Pause" else "Play", 2),
            ).build(),
        )
        if (canNext) {
            compact.add(compact.size)
            builder.addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_next,
                    "Next",
                    actionIntent("Next", 3),
                ).build(),
            )
        }
        builder.setStyle(
            Notification.MediaStyle()
                .setMediaSession(mediaSession.sessionToken)
                .setShowActionsInCompactView(*compact.toIntArray()),
        )
        try {
            manager.notify(NOTIFICATION_ID, builder.build())
        } catch (_: Exception) {
            // Notifications switched off for the app: the session
            // still exists, the tile may not. Nothing to fix here.
        }
    }
}

/// Receives the media notification's action broadcasts and
/// forwards them through the same path as session callbacks.
class RemoteMediaReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != RemoteMediaSession.ACTION_CONTROL) return
        val action = intent.getStringExtra(RemoteMediaSession.EXTRA_ACTION)
            ?: return
        EngineHost.ensureStarted(context.applicationContext)
        RemoteMediaSession.emitControl(action)
    }
}

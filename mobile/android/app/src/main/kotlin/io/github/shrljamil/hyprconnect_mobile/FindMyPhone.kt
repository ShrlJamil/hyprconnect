package io.github.shrljamil.hyprconnect_mobile

import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.Gravity
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.app.NotificationCompat

/// Find-my-phone alarm, the receiving half of
/// kdeconnect.findmyphone.request. Like the stock KDE Connect
/// app it rings on the alarm stream (so a silenced phone still
/// makes noise), vibrates, and blinks the flashlight until the
/// user taps stop or about thirty seconds pass. The alarm
/// volume is raised to maximum for the ring and restored after.
object FindMyPhone {
    private const val CHANNEL_ID = "findmyphone"
    private const val NOTIFICATION_ID = 4711
    private const val TIMEOUT_MS = 30_000L
    const val ACTION_STOP = "io.github.shrljamil.hyprconnect.FINDMYPHONE_STOP"

    private val handler = Handler(Looper.getMainLooper())
    private var ringtone: Ringtone? = null
    private var savedAlarmVolume: Int? = null
    private var torchCameraId: String? = null
    private var torchOn = false
    private var blinking = false

    @Volatile
    var ringing = false
        private set

    private val timeout = Runnable { stop(appContext) }
    private val blink = object : Runnable {
        override fun run() {
            if (!blinking) return
            setTorch(appContext, !torchOn)
            handler.postDelayed(this, 400)
        }
    }
    private var appContext: Context? = null

    fun start(context: Context, deviceName: String) {
        val app = context.applicationContext
        appContext = app
        stop(app, restoreOnly = true)
        ringing = true

        // Alarm stream at full volume: this is the whole point of
        // the feature, a phone on silent must still be findable.
        val audio = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            savedAlarmVolume = audio.getStreamVolume(AudioManager.STREAM_ALARM)
            audio.setStreamVolume(
                AudioManager.STREAM_ALARM,
                audio.getStreamMaxVolume(AudioManager.STREAM_ALARM),
                0,
            )
        } catch (_: Exception) {
        }
        val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        try {
            ringtone = RingtoneManager.getRingtone(app, uri)?.apply {
                audioAttributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    isLooping = true
                }
                play()
            }
        } catch (_: Exception) {
        }

        try {
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                (app.getSystemService(Context.VIBRATOR_MANAGER_SERVICE)
                    as VibratorManager).defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                app.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            }
            val pattern = longArrayOf(0, 500, 300, 500, 300)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vibrator.vibrate(
                    VibrationEffect.createWaveform(pattern, 0),
                )
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(pattern, 0)
            }
        } catch (_: Exception) {
        }

        blinking = true
        handler.post(blink)
        showNotification(app, deviceName)
        handler.removeCallbacks(timeout)
        handler.postDelayed(timeout, TIMEOUT_MS)
    }

    fun stop(context: Context?) {
        stop(context, restoreOnly = false)
    }

    private fun stop(context: Context?, restoreOnly: Boolean) {
        handler.removeCallbacks(timeout)
        handler.removeCallbacks(blink)
        blinking = false
        try {
            ringtone?.stop()
        } catch (_: Exception) {
        }
        ringtone = null
        val app = context?.applicationContext ?: appContext
        if (app != null) {
            try {
                val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    (app.getSystemService(Context.VIBRATOR_MANAGER_SERVICE)
                        as VibratorManager).defaultVibrator
                } else {
                    @Suppress("DEPRECATION")
                    app.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                }
                vibrator.cancel()
            } catch (_: Exception) {
            }
            setTorch(app, false)
            val saved = savedAlarmVolume
            if (saved != null) {
                try {
                    val audio =
                        app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                    audio.setStreamVolume(AudioManager.STREAM_ALARM, saved, 0)
                } catch (_: Exception) {
                }
                savedAlarmVolume = null
            }
            if (!restoreOnly) {
                val manager =
                    app.getSystemService(NotificationManager::class.java)
                manager.cancel(NOTIFICATION_ID)
            }
        }
        ringing = false
    }

    private fun setTorch(context: Context?, on: Boolean) {
        val app = context ?: return
        try {
            val manager =
                app.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val id = torchCameraId ?: manager.cameraIdList.firstOrNull { cam ->
                manager.getCameraCharacteristics(cam)
                    .get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            }?.also { torchCameraId = it } ?: return
            manager.setTorchMode(id, on)
            torchOn = on
        } catch (_: Exception) {
            // No flash, or another app holds the camera: the ring
            // and vibration still carry the feature.
            blinking = false
        }
    }

    private fun showNotification(app: Context, deviceName: String) {
        val manager = app.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                app.getString(R.string.notif_channel_findmyphone),
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                setSound(null, null)
                enableVibration(false)
            },
        )
        val fullScreen = PendingIntent.getActivity(
            app,
            NOTIFICATION_ID,
            Intent(app, FindMyPhoneActivity::class.java).apply {
                putExtra("deviceName", deviceName)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = PendingIntent.getBroadcast(
            app,
            NOTIFICATION_ID + 1,
            Intent(app, FindMyPhoneStopReceiver::class.java).apply {
                action = ACTION_STOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val text = if (deviceName.isEmpty()) {
            app.getString(R.string.findmyphone_text)
        } else {
            app.getString(R.string.findmyphone_text_from, deviceName)
        }
        val notification = NotificationCompat.Builder(app, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(app.getString(R.string.findmyphone_title))
            .setContentText(text)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setOngoing(true)
            .setAutoCancel(false)
            .setContentIntent(fullScreen)
            .setFullScreenIntent(fullScreen, true)
            .addAction(
                0,
                app.getString(R.string.findmyphone_stop),
                stopIntent,
            )
            .build()
        try {
            manager.notify(NOTIFICATION_ID, notification)
        } catch (_: Exception) {
        }
    }
}

/// The notification's stop button.
class FindMyPhoneStopReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        FindMyPhone.stop(context)
    }
}

/// Full-screen stop surface shown over the lock screen when the
/// phone rings; any tap silences it.
class FindMyPhoneActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
            )
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val deviceName = intent.getStringExtra("deviceName") ?: ""
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.rgb(16, 20, 26))
            setPadding(64, 64, 64, 64)
            setOnClickListener { stopAndFinish() }
        }
        layout.addView(TextView(this).apply {
            text = getString(R.string.findmyphone_title)
            textSize = 32f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        })
        layout.addView(TextView(this).apply {
            text = if (deviceName.isEmpty()) {
                getString(R.string.findmyphone_text)
            } else {
                getString(R.string.findmyphone_text_from, deviceName)
            }
            textSize = 18f
            setTextColor(Color.LTGRAY)
            gravity = Gravity.CENTER
            setPadding(0, 24, 0, 48)
        })
        layout.addView(Button(this).apply {
            text = getString(R.string.findmyphone_stop)
            textSize = 20f
            setOnClickListener { stopAndFinish() }
        })
        setContentView(layout)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }

    private fun stopAndFinish() {
        FindMyPhone.stop(this)
        finish()
    }
}

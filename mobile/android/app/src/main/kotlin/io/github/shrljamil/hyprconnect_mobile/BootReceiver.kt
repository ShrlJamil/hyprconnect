package io.github.shrljamil.hyprconnect_mobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/// Starts the keep-alive service when the phone finishes booting,
/// so the connection is up before the user ever opens the app.
/// Before this receiver existed, the only autostart path was the
/// vendor switch opening the app itself, and a rebooted phone
/// stayed unreachable until the UI was opened by hand.
///
/// BOOT_COMPLETED (and MY_PACKAGE_REPLACED, after an update) are
/// on Android's exemption list for starting a foreground service
/// from the background, so the connectedDevice service may start
/// here on Android 12 and later. The vendor Autostart switch on
/// MIUI / HyperOS still gates whether this receiver runs at all,
/// which is why the setup gate keeps asking for it.
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON",
            -> {
                KeepAliveService.record(
                    context,
                    "boot receiver: ${intent.action}",
                )
                KeepAliveService.start(context)
            }
        }
    }
}

package io.github.shrljamil.hyprconnect_mobile

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.wifi.WifiManager
import android.os.Build
import org.json.JSONObject
import java.io.File
import java.util.UUID

/// Batch 3 native pieces: trusted networks' SSID detection
/// and the Bluetooth RFCOMM backend.
/// Everything is lazy and off by default: nothing here runs until
/// the Dart side asks, and Bluetooth only after its switch.

/// Trusted networks: which Wi-Fi SSID this phone is on. Android
/// only reveals the SSID with location permission (fine location
/// on modern versions; background location for background reads,
/// which this app does not ask for, so checks run while the app
/// process is alive and re-run on network changes). Without the
/// permission the SSID reads as unknown and an enabled trusted
/// list therefore blocks connecting, which the settings page
/// explains next to the permission button.
object TrustedNetwork {
    fun hasLocationPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    fun currentSsid(context: Context): String? {
        return try {
            val wifi = context.applicationContext
                .getSystemService(Context.WIFI_SERVICE) as? WifiManager
                ?: return null
            @Suppress("DEPRECATION")
            val raw = wifi.connectionInfo?.ssid ?: return null
            val ssid = raw.trim().removeSurrounding("\"")
            if (ssid.isEmpty() || ssid == "<unknown ssid>") null else ssid
        } catch (_: Exception) {
            null
        }
    }
}

/// Bluetooth transport, KDE Connect style: RFCOMM to the service
/// UUID, multiplexed channels (19-byte header: type, big-endian
/// length, channel UUID), identity packet on the default channel
/// first. Off by default; start() is only called from the
/// settings switch.
///
/// Honest scope, mirroring the daemon: identity exchange works,
/// plugin traffic is not routed yet. That needs the pairing/TLS
/// layer carried over multiplex channels, and until it exists
/// nothing unauthenticated reaches a plugin. The Wi-Fi transport
/// is completely unaffected.
object BluetoothBackend {
    val SERVICE_UUID: UUID = UUID.fromString("185f3df4-3268-4e3f-9fca-d4d5059915bd")
    val DEFAULT_CHANNEL: UUID = UUID.fromString("a0d0aaf4-1072-4d81-aa35-902a954b1266")

    @Volatile
    var state: String = "off"
        private set

    private var serverSocket: BluetoothServerSocket? = null
    private val sockets = mutableListOf<BluetoothSocket>()

    private fun adapter(context: Context): BluetoothAdapter? {
        val manager = context.getSystemService(Context.BLUETOOTH_SERVICE)
            as? BluetoothManager
        return manager?.adapter
    }

    fun hasPermission(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    fun status(context: Context): Map<String, Any?> {
        val adapter = adapter(context)
        val bonded = if (adapter != null && hasPermission(context)) {
            try {
                adapter.bondedDevices?.map { it.name ?: it.address } ?: emptyList()
            } catch (_: SecurityException) {
                emptyList()
            }
        } else {
            emptyList()
        }
        return mapOf(
            "state" to state,
            "supported" to (adapter != null),
            "adapterEnabled" to (adapter?.isEnabled == true),
            "hasPermission" to hasPermission(context),
            "bonded" to bonded,
        )
    }

    /// Listen for RFCOMM connections and exchange identities.
    /// Returns a short state string for the settings page.
    fun start(context: Context, identityLine: String): String {
        if (state == "listening") return state
        val adapter = adapter(context) ?: run {
            state = "unsupported"
            return state
        }
        if (!adapter.isEnabled) {
            state = "adapter off"
            return state
        }
        if (!hasPermission(context)) {
            state = "permission needed"
            return state
        }
        state = "starting"
        Thread {
            try {
                val server = adapter.listenUsingRfcommWithServiceRecord(
                    "HyprConnect",
                    SERVICE_UUID,
                )
                serverSocket = server
                state = "listening"
                while (true) {
                    val socket = server.accept()
                    synchronized(sockets) { sockets.add(socket) }
                    Thread { handleSocket(socket, identityLine) }.start()
                }
            } catch (e: Exception) {
                if (state == "listening" || state == "starting") {
                    state = "stopped: ${e.message}"
                }
            }
        }.start()
        return state
    }

    /// Dial every bonded device that offers the KDE Connect
    /// service; the first identity exchange wins and the rest
    /// are left alone. Bonded headsets and the like simply fail
    /// their SDP lookup and are skipped.
    fun connectBonded(context: Context, identityLine: String): String {
        val adapter = adapter(context) ?: return "unsupported"
        if (!hasPermission(context)) return "permission needed"
        val bonded = try {
            adapter.bondedDevices?.toList() ?: emptyList()
        } catch (_: SecurityException) {
            emptyList()
        }
        if (bonded.isEmpty()) return "no bonded devices"
        Thread {
            for (device in bonded) {
                try {
                    val socket = device.createRfcommSocketToServiceRecord(SERVICE_UUID)
                    socket.connect()
                    synchronized(sockets) { sockets.add(socket) }
                    handleSocket(socket, identityLine)
                    break
                } catch (_: Exception) {
                    // Not a KDE Connect peer, or not reachable.
                }
            }
        }.start()
        return "connecting"
    }

    fun stop() {
        state = "off"
        try {
            serverSocket?.close()
        } catch (_: Exception) {
        }
        serverSocket = null
        synchronized(sockets) {
            sockets.forEach {
                try {
                    it.close()
                } catch (_: Exception) {
                }
            }
            sockets.clear()
        }
    }

    private fun frame(type: Int, channel: UUID, payload: ByteArray): ByteArray {
        val out = ByteArray(19 + payload.size)
        out[0] = type.toByte()
        out[1] = (payload.size shr 8).toByte()
        out[2] = payload.size.toByte()
        var msb = channel.mostSignificantBits
        var lsb = channel.leastSignificantBits
        for (i in 7 downTo 0) {
            out[3 + i] = msb.toByte()
            msb = msb shr 8
        }
        for (i in 7 downTo 0) {
            out[11 + i] = lsb.toByte()
            lsb = lsb shr 8
        }
        payload.copyInto(out, 19)
        return out
    }

    private fun handleSocket(socket: BluetoothSocket, identityLine: String) {
        try {
            val output = socket.outputStream
            // Protocol version (lowest = highest = 1), then our
            // identity on the default channel, like the LAN side.
            output.write(frame(0, UUID(0, 0), byteArrayOf(0, 1, 0, 1)))
            output.write(
                frame(4, DEFAULT_CHANNEL, identityLine.toByteArray(Charsets.UTF_8)),
            )
            output.flush()
            val input = socket.inputStream
            var buffer = ByteArray(0)
            val chunk = ByteArray(4096)
            while (true) {
                val n = input.read(chunk)
                if (n <= 0) break
                buffer += chunk.copyOf(n)
                while (buffer.size >= 19) {
                    val len = ((buffer[1].toInt() and 0xff) shl 8) or
                        (buffer[2].toInt() and 0xff)
                    if (buffer.size < 19 + len) break
                    val type = buffer[0].toInt()
                    val payload = buffer.copyOfRange(19, 19 + len)
                    buffer = buffer.copyOfRange(19 + len, buffer.size)
                    if (type == 4) {
                        val name = try {
                            JSONObject(String(payload, Charsets.UTF_8).trim())
                                .optJSONObject("body")
                                ?.optString("deviceName")
                        } catch (_: Exception) {
                            null
                        }
                        NativeBridge.emit(
                            "bluetoothIdentity",
                            mapOf("deviceName" to (name ?: "unknown")),
                        )
                    }
                }
            }
        } catch (_: Exception) {
            // Peer went away; the Wi-Fi transport never noticed.
        } finally {
            try {
                socket.close()
            } catch (_: Exception) {
            }
        }
    }
}

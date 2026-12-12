package io.github.shrljamil.hyprconnect_mobile

import android.Manifest
import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Path
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import androidx.core.content.FileProvider
import org.json.JSONObject
import java.io.File
import java.util.UUID

/// Batch 3 native pieces: the photo plugin's camera capture, the
/// shared-input receiver (an accessibility service applying the
/// desktop's mousepad packets as gestures and text), trusted
/// networks' SSID detection, and the Bluetooth RFCOMM backend.
/// Everything is lazy and off by default: nothing here runs until
/// the Dart side asks, and Bluetooth only after its switch.

/// Photo capture through the system camera app. Using the
/// IMAGE_CAPTURE intent means no CAMERA permission is needed,
/// exactly like the stock KDE Connect photo plugin: the camera
/// app writes into a FileProvider URI in our cache, and the file
/// is handed back to Dart, which streams it to the desktop.
object PhotoCapture {
    @Volatile
    var pending: ((String?) -> Unit)? = null

    fun start(context: Context, callback: (String?) -> Unit) {
        if (pending != null) {
            callback(null)
            return
        }
        pending = callback
        try {
            context.startActivity(
                Intent(context, PhotoCaptureActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (e: Exception) {
            pending = null
            callback(null)
        }
    }

    fun finish(path: String?) {
        val callback = pending
        pending = null
        callback?.invoke(path)
    }
}

class PhotoCaptureActivity : Activity() {
    private var outputFile: File? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val dir = File(cacheDir, "photo").apply { mkdirs() }
        val file = File(dir, "photo-${System.currentTimeMillis()}.jpg")
        outputFile = file
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            file,
        )
        val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
            putExtra(MediaStore.EXTRA_OUTPUT, uri)
            addFlags(
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_CAPTURE)
        } catch (e: Exception) {
            PhotoCapture.finish(null)
            finish()
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        val file = outputFile
        val path = if (
            resultCode == RESULT_OK && file != null && file.exists() && file.length() > 0
        ) {
            file.absolutePath
        } else {
            null
        }
        PhotoCapture.finish(path)
        finish()
    }

    companion object {
        const val REQUEST_CAPTURE = 3001
    }
}

/// The shared-input receiver: the desktop's keyboard and mouse,
/// applied to this phone. Android only lets an accessibility
/// service inject gestures into other apps, so this service is
/// the receiver, like the stock app's mouse receiver. A virtual
/// cursor is tracked here (Android has no visible pointer to
/// move): relative mousepad deltas move it, clicks tap at it,
/// scroll swipes from it, and keys edit the focused text field.
///
/// Limits, honestly: gestures cannot reach secure windows (lock
/// screen, some banking and DRM surfaces), text only lands in a
/// focused editable field, and there is no hover. The service
/// does nothing until the user enables it in system settings
/// and a paired desktop sends input.
class InputReceiverService : AccessibilityService() {
    private var cursorX = 0f
    private var cursorY = 0f
    private var holdStart: Pair<Float, Float>? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        val metrics = resources.displayMetrics
        cursorX = metrics.widthPixels / 2f
        cursorY = metrics.heightPixels / 2f
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Input only; events are not observed or recorded.
    }

    override fun onInterrupt() {}

    private fun clampCursor() {
        val metrics = resources.displayMetrics
        cursorX = cursorX.coerceIn(0f, metrics.widthPixels - 1f)
        cursorY = cursorY.coerceIn(0f, metrics.heightPixels - 1f)
    }

    private fun gesture(
        fromX: Float,
        fromY: Float,
        toX: Float,
        toY: Float,
        durationMs: Long,
    ): Boolean {
        val path = Path().apply {
            moveTo(fromX, fromY)
            lineTo(toX, toY)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, durationMs)
        return dispatchGesture(
            GestureDescription.Builder().addStroke(stroke).build(),
            null,
            null,
        )
    }

    private fun tap(longPress: Boolean = false): Boolean =
        gesture(cursorX, cursorY, cursorX, cursorY, if (longPress) 600 else 60)

    /// Apply one kdeconnect.mousepad.request body. Returns false
    /// when the body asked for something this receiver cannot do.
    fun apply(body: Map<String, Any?>): Boolean {
        fun num(key: String): Double? = (body[key] as? Number)?.toDouble()
        fun flag(key: String): Boolean = body[key] == true

        val dx = num("dx")
        val dy = num("dy")
        if (dx != null || dy != null) {
            if (flag("scroll")) {
                // Wheel down (positive dy) scrolls content up:
                // swipe against the wheel direction.
                val sx = cursorX
                val sy = cursorY
                return gesture(
                    sx,
                    sy,
                    sx - (dx ?: 0.0).toFloat() * 4f,
                    sy - (dy ?: 0.0).toFloat() * 4f,
                    140,
                )
            }
            cursorX += (dx ?: 0.0).toFloat()
            cursorY += (dy ?: 0.0).toFloat()
            clampCursor()
            return true
        }
        val absX = num("x")
        val absY = num("y")
        if (absX != null && absY != null) {
            cursorX = absX.toFloat()
            cursorY = absY.toFloat()
            clampCursor()
            return true
        }
        return when {
            flag("singleclick") -> tap()
            flag("doubleclick") -> tap() && tap()
            flag("rightclick") -> tap(longPress = true)
            flag("middleclick") -> tap()
            flag("singlehold") -> {
                holdStart = cursorX to cursorY
                true
            }
            flag("singlerelease") -> {
                val start = holdStart
                holdStart = null
                if (start == null) {
                    tap()
                } else {
                    gesture(start.first, start.second, cursorX, cursorY, 300)
                }
            }
            body["key"] is String -> applyKey(
                body["key"] as String,
                ctrl = flag("ctrl"),
            )
            body["specialKey"] is Number ->
                applySpecialKey((body["specialKey"] as Number).toInt())
            else -> false
        }
    }

    private fun focusedEditable(): AccessibilityNodeInfo? {
        val root = rootInActiveWindow ?: return null
        root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.let {
            if (it.isEditable) return it
        }
        // Breadth-first search for the first editable field.
        val queue = ArrayDeque<AccessibilityNodeInfo>()
        queue.add(root)
        var seen = 0
        while (queue.isNotEmpty() && seen < 400) {
            val node = queue.removeFirst()
            seen++
            if (node.isEditable && node.isFocused) return node
            for (i in 0 until node.childCount) {
                node.getChild(i)?.let { queue.add(it) }
            }
        }
        return null
    }

    private fun setNodeText(node: AccessibilityNodeInfo, text: String, cursor: Int) {
        val args = Bundle().apply {
            putCharSequence(
                AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                text,
            )
        }
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        val sel = Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, cursor)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, cursor)
        }
        node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel)
    }

    private fun insertText(text: String): Boolean {
        val node = focusedEditable() ?: return false
        val current = if (node.isShowingHintText) {
            ""
        } else {
            node.text?.toString() ?: ""
        }
        val start = node.textSelectionStart.coerceIn(0, current.length)
        val end = node.textSelectionEnd.coerceIn(start, current.length)
        val next = current.substring(0, start) + text + current.substring(end)
        setNodeText(node, next, start + text.length)
        return true
    }

    private fun applyKey(key: String, ctrl: Boolean): Boolean {
        if (ctrl && key.length == 1) {
            val node = focusedEditable() ?: return false
            return when (key.lowercase()) {
                "a" -> {
                    val len = node.text?.length ?: 0
                    val sel = Bundle().apply {
                        putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, 0)
                        putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, len)
                    }
                    node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel)
                }
                "c" -> node.performAction(AccessibilityNodeInfo.ACTION_COPY)
                "x" -> node.performAction(AccessibilityNodeInfo.ACTION_CUT)
                "v" -> node.performAction(AccessibilityNodeInfo.ACTION_PASTE)
                else -> false
            }
        }
        return insertText(key)
    }

    private fun applySpecialKey(code: Int): Boolean {
        // Codes are the KDE mousepad table (see mousepad.dart).
        return when (code) {
            1 -> { // Backspace
                val node = focusedEditable() ?: return false
                val current = if (node.isShowingHintText) "" else node.text?.toString() ?: ""
                val start = node.textSelectionStart.coerceIn(0, current.length)
                val end = node.textSelectionEnd.coerceIn(start, current.length)
                when {
                    end > start -> {
                        setNodeText(
                            node,
                            current.substring(0, start) + current.substring(end),
                            start,
                        )
                        true
                    }
                    start > 0 -> {
                        setNodeText(
                            node,
                            current.substring(0, start - 1) + current.substring(start),
                            start - 1,
                        )
                        true
                    }
                    else -> false
                }
            }
            2 -> insertText("\t") // Tab
            3, 12 -> insertText("\n") // LineFeed, Enter
            4, 5, 6, 7 -> { // Left, Up, Right, Down: move the text cursor
                val node = focusedEditable() ?: return false
                val current = node.text?.toString() ?: ""
                val at = node.textSelectionStart.coerceIn(0, current.length)
                val next = when (code) {
                    4 -> (at - 1).coerceAtLeast(0)
                    6 -> (at + 1).coerceAtMost(current.length)
                    5 -> 0
                    else -> current.length
                }
                val sel = Bundle().apply {
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, next)
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, next)
                }
                node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel)
            }
            8 -> gesture(cursorX, cursorY, cursorX, cursorY + 600f, 200) // PageUp
            9 -> gesture(cursorX, cursorY, cursorX, cursorY - 600f, 200) // PageDown
            10 -> { // Home
                val node = focusedEditable() ?: return performGlobalAction(GLOBAL_ACTION_HOME)
                val sel = Bundle().apply {
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, 0)
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, 0)
                }
                node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel)
            }
            11 -> { // End
                val node = focusedEditable() ?: return false
                val len = node.text?.length ?: 0
                val sel = Bundle().apply {
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, len)
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, len)
                }
                node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel)
            }
            13 -> { // Delete (forward)
                val node = focusedEditable() ?: return false
                val current = if (node.isShowingHintText) "" else node.text?.toString() ?: ""
                val at = node.textSelectionStart.coerceIn(0, current.length)
                if (at >= current.length) {
                    false
                } else {
                    setNodeText(node, current.substring(0, at) + current.substring(at + 1), at)
                    true
                }
            }
            14 -> performGlobalAction(GLOBAL_ACTION_BACK) // Esc
            else -> false
        }
    }

    companion object {
        @Volatile
        var instance: InputReceiverService? = null

        fun isEnabled(context: Context): Boolean {
            if (instance != null) return true
            val enabled = Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            ) ?: return false
            val component = ComponentName(context, InputReceiverService::class.java)
            return enabled.split(':').any {
                ComponentName.unflattenFromString(it) == component
            }
        }

        fun openSettings(context: Context) {
            try {
                context.startActivity(
                    Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
            } catch (_: Exception) {
            }
        }
    }
}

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

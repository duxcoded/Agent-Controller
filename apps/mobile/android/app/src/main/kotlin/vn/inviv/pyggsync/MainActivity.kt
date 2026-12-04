package vn.inviv.pyggsync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.graphics.BitmapFactory
import android.os.Build
import android.net.Uri
import android.os.Bundle
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import androidx.activity.result.contract.ActivityResultContracts
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities

// FlutterFragmentActivity: local_auth shows the biometric / device-credential prompt.
class MainActivity : FlutterFragmentActivity() {
    // SFTP: the system's own pickers (Storage Access Framework), so the app
    // needs no storage permission and only sees the one file the user picks.
    // Files are copied as streams, never read into memory whole.
    private var pendingPick: MethodChannel.Result? = null
    private var pendingSave: MethodChannel.Result? = null
    private var pendingSaveSource: File? = null
    private val io = Executors.newSingleThreadExecutor()

    private val openDocument = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> onPicked(uri) }
    private val createDocument = registerForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri -> onSaveTarget(uri) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        createAttentionChannel()
    }

    private fun onPicked(uri: Uri?) {
        val result = pendingPick ?: return
        pendingPick = null
        if (uri == null) return result.success(null)
        io.execute {
            try {
                var name = "file"
                var size = -1L
                contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        name = c.getString(0) ?: name
                        if (!c.isNull(1)) size = c.getLong(1)
                    }
                }
                val dir = File(cacheDir, "sftp-up").apply { mkdirs() }
                val out = File(dir, UUID.randomUUID().toString())
                val copied = contentResolver.openInputStream(uri)?.use { input -> out.outputStream().use { input.copyTo(it, 64 * 1024) } }
                    ?: throw IllegalStateException("cannot open")
                runOnUiThread { result.success(mapOf("path" to out.absolutePath, "name" to name, "size" to (if (size >= 0) size else copied))) }
            } catch (e: Exception) {
                runOnUiThread { result.error("pick_failed", e.javaClass.simpleName, null) }
            }
        }
    }

    private fun onSaveTarget(uri: Uri?) {
        val result = pendingSave ?: return
        val source = pendingSaveSource
        pendingSave = null
        pendingSaveSource = null
        if (uri == null || source == null) {
            source?.delete()
            return result.success(false)
        }
        io.execute {
            try {
                contentResolver.openOutputStream(uri, "w")?.use { out -> source.inputStream().use { it.copyTo(out, 64 * 1024) } }
                    ?: throw IllegalStateException("cannot open")
                source.delete()
                runOnUiThread { result.success(true) }
            } catch (e: Exception) {
                // Leave no half-written document behind.
                try { DocumentsContract.deleteDocument(contentResolver, uri) } catch (_: Exception) {}
                source.delete()
                runOnUiThread { result.error("save_failed", e.javaClass.simpleName, null) }
            }
        }
    }

    // Notifications the app shows itself (a push that arrives while it is open,
    // where Android does not show it): same channel, small icon and colour as
    // the pushes the system shows, plus the Pygg mascot as the large icon.
    // SSH: tells Dart when a usable network appears (Wi-Fi back, a switch to
    // mobile data) so open terminals check their link and retry at once.
    // Only the fact, no network names or addresses.
    private var netCallback: ConnectivityManager.NetworkCallback? = null

    private fun watchNetwork(sink: EventChannel.EventSink) {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            private var first = cm.activeNetwork != null
            override fun onAvailable(network: Network) {
                // The callback fires once at registration for the current
                // network: that is not a change.
                if (first) { first = false; return }
                runOnUiThread { sink.success("available") }
            }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                first = false
            }
        }
        try {
            cm.registerDefaultNetworkCallback(cb)
            netCallback = cb
        } catch (_: Exception) {
        }
    }

    private fun unwatchNetwork() {
        val cb = netCallback ?: return
        netCallback = null
        try { getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb) } catch (_: Exception) {}
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Remote desktop viewer (docs/remote-desktop/12); inert unless the build includes libdesk_rx.so.
        vn.inviv.pyggsync.desk.DeskPlugin.register(flutterEngine)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "vn.inviv.pyggsync/network").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) = watchNetwork(events)
            override fun onCancel(arguments: Any?) = unwatchNetwork()
        })
        // The phone's own name for pairing ("Samsung Galaxy S23"), so two phones
        // added to one PC do not both show up as "Android phone".
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "vn.inviv.pyggsync/device").setMethodCallHandler { call, result ->
            if (call.method != "name") return@setMethodCallHandler result.notImplemented()
            // Emulators and some builds report the maker as "unknown": leave it out.
            val maker = Build.MANUFACTURER.orEmpty().takeUnless { it.equals("unknown", ignoreCase = true) }.orEmpty().replaceFirstChar { it.uppercase() }
            val model = Build.MODEL.orEmpty()
            result.success(if (model.startsWith(maker, ignoreCase = true)) model else "$maker $model".trim())
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "vn.inviv.pyggsync/files").setMethodCallHandler { call, result ->
            when (call.method) {
                // Where downloads are staged before the user saves them.
                "downloadDir" -> result.success(File(cacheDir, "sftp-down").apply { mkdirs() }.absolutePath)
                // Remove a staged upload copy once it is on the server.
                "discard" -> {
                    val f = call.argument<String>("path")?.let { File(it) }
                    val ok = f != null && f.canonicalPath.startsWith(File(cacheDir, "sftp-up").canonicalPath + File.separator) && f.delete()
                    result.success(ok)
                }
                // Pick a file to upload: copied into the app's cache, path returned.
                "pick" -> {
                    if (pendingPick != null) return@setMethodCallHandler result.error("busy", null, null)
                    pendingPick = result
                    openDocument.launch(arrayOf("*/*"))
                }
                // Save a downloaded file (in the app's cache) where the user chooses.
                "save" -> {
                    val path = call.argument<String>("path")
                    val name = call.argument<String>("name") ?: "download"
                    val source = path?.let { File(it) }
                    // Only files this app wrote to its own cache can be handed out.
                    if (source == null || !source.canonicalPath.startsWith(File(cacheDir, "sftp-down").canonicalPath + File.separator)) {
                        return@setMethodCallHandler result.error("bad_path", null, null)
                    }
                    if (pendingSave != null) return@setMethodCallHandler result.error("busy", null, null)
                    pendingSave = result
                    pendingSaveSource = source
                    createDocument.launch(name)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "vn.inviv.pyggsync/notify").setMethodCallHandler { call, result ->
            if (call.method != "show") return@setMethodCallHandler result.notImplemented()
            val title = (call.argument<String>("title") ?: "Pygg Sync").take(120)
            val body = (call.argument<String>("body") ?: "").take(400)
            val pose = if (call.argument<String>("pose") == "offline") R.drawable.pygg_mascot_offline else R.drawable.pygg_mascot_waiting
            try {
                show(title, body, pose)
                result.success(null)
            } catch (e: Exception) {
                result.error("notify_failed", e.javaClass.simpleName, null)
            }
        }
    }

    private fun show(title: String, body: String, pose: Int) {
        val manager = getSystemService(NotificationManager::class.java) ?: return
        createAttentionChannel()
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, getString(R.string.attention_channel_id))
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this).setPriority(Notification.PRIORITY_HIGH)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_pygg)
            .setColor(getColor(R.color.notification_accent))
            .setLargeIcon(BitmapFactory.decodeResource(resources, pose))
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        // One notification per kind, like the system-shown pushes (same tag).
        manager.notify(if (pose == R.drawable.pygg_mascot_offline) "pygg-signed-out" else "pygg-attention", 1, notification)
    }

    // High-importance channel for "an agent needs you" alerts, so they show as a
    // heads-up and make sound instead of landing silently in FCM's fallback
    // channel. The manifest names it as Firebase Messaging's default channel.
    // Creating an existing channel is a no-op, and users can still change its
    // sound or silence it in Android settings.
    private fun createAttentionChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            getString(R.string.attention_channel_id),
            getString(R.string.attention_channel_name),
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = getString(R.string.attention_channel_description)
            enableVibration(true)
        }
        getSystemService(NotificationManager::class.java)?.createNotificationChannel(channel)
    }
}

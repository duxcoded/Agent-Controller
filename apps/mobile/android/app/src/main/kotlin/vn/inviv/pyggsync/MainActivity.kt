package vn.inviv.pyggsync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// FlutterFragmentActivity: local_auth shows the biometric / device-credential prompt.
class MainActivity : FlutterFragmentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        createAttentionChannel()
    }

    // Notifications the app shows itself (a push that arrives while it is open,
    // where Android does not show it): same channel, small icon and colour as
    // the pushes the system shows, plus the Pygg mascot as the large icon.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // The phone's own name for pairing ("Samsung Galaxy S23"), so two phones
        // added to one PC do not both show up as "Android phone".
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "vn.inviv.pyggsync/device").setMethodCallHandler { call, result ->
            if (call.method != "name") return@setMethodCallHandler result.notImplemented()
            // Emulators and some builds report the maker as "unknown": leave it out.
            val maker = Build.MANUFACTURER.orEmpty().takeUnless { it.equals("unknown", ignoreCase = true) }.orEmpty().replaceFirstChar { it.uppercase() }
            val model = Build.MODEL.orEmpty()
            result.success(if (model.startsWith(maker, ignoreCase = true)) model else "$maker $model".trim())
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

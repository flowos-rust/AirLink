package app.airlink.airlink

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.core.app.NotificationManagerCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.analytics.FirebaseAnalytics
import com.google.firebase.crashlytics.FirebaseCrashlytics
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Android SDK integration keeps desktop local-transfer builds independent of Firebase. */
class FirebaseBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private var notificationReply: MethodChannel.Result? = null
    private val ready get() = FirebaseApp.getApps(activity).isNotEmpty()

    init {
        AirLinkMessagingService.createChannel(activity)
        if (ready) applyDiagnostics(prefs.getBoolean("diagnostics", false))
        MethodChannel(messenger, "app.airlink.airlink/services").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "getState" -> result.success(state())
                    "setDiagnostics" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        if (!ready) { result.error("FIREBASE", "Firebase configuration unavailable", null) }
                        else {
                            applyDiagnostics(enabled)
                            prefs.edit().putBoolean("diagnostics", enabled).apply()
                            result.success(state())
                        }
                    }
                    "setUpdates" -> changeUpdates(call.argument<Boolean>("enabled") ?: false, result)
                    "logEvent" -> {
                        val name = call.argument<String>("name") ?: ""
                        if (ready && prefs.getBoolean("diagnostics", false) && name in EVENTS) {
                            val values = call.argument<Map<String, Any>>("parameters") ?: emptyMap()
                            val bundle = Bundle()
                            for ((key, value) in values) {
                                // Mirror of the Dart gate: values are allowlisted
                                // per key, and file_count is the only, bounded,
                                // numeric field.
                                if (key == "file_count") {
                                    val count = (value as? Number)?.toLong()
                                    if (count != null && count in 0L..100000L) bundle.putLong(key, count)
                                } else if (value is String && value in (VALUES[key] ?: emptySet())) {
                                    bundle.putString(key, value)
                                }
                            }
                            FirebaseAnalytics.getInstance(activity).logEvent(name, bundle)
                        }
                        result.success(null)
                    }
                    "recordError" -> {
                        if (ready && prefs.getBoolean("diagnostics", false)) {
                            val rawKind = (call.argument<String>("kind") ?: "").take(100)
                            val kind = if (KIND.matches(rawKind)) rawKind else "FlutterError"
                            // Only rebuilt frames (see AppServices.recordError) are
                            // accepted; any line carrying a path or message is dropped.
                            val stack = (call.argument<String>("stack") ?: "").take(8192)
                                .lineSequence().filter { FRAME.matches(it) }.take(35).joinToString("\n")
                            val crash = FirebaseCrashlytics.getInstance()
                            crash.log("Flutter stack:\n$stack")
                            crash.recordException(IllegalStateException("Flutter: $kind"))
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) { result.error("FIREBASE", "Service temporarily unavailable", null) }
        }
    }

    private fun applyDiagnostics(enabled: Boolean) {
        val analytics = FirebaseAnalytics.getInstance(activity)
        if (!enabled) {
            // Off also means nothing queued locally is sent later, and the
            // previous app instance identifier is discarded. Consent and
            // collection are (re)applied below, after the reset.
            analytics.resetAnalyticsData()
            FirebaseCrashlytics.getInstance().deleteUnsentReports()
        }
        analytics.setConsent(mapOf(
            FirebaseAnalytics.ConsentType.ANALYTICS_STORAGE to if (enabled) FirebaseAnalytics.ConsentStatus.GRANTED else FirebaseAnalytics.ConsentStatus.DENIED,
            FirebaseAnalytics.ConsentType.AD_STORAGE to FirebaseAnalytics.ConsentStatus.DENIED,
            FirebaseAnalytics.ConsentType.AD_USER_DATA to FirebaseAnalytics.ConsentStatus.DENIED,
            FirebaseAnalytics.ConsentType.AD_PERSONALIZATION to FirebaseAnalytics.ConsentStatus.DENIED
        ))
        analytics.setAnalyticsCollectionEnabled(enabled)
        FirebaseCrashlytics.getInstance().setCrashlyticsCollectionEnabled(enabled)
    }

    private fun state(): Map<String, Any> = mapOf(
        "ready" to ready,
        "project" to if (ready) FirebaseApp.getInstance().options.projectId.orEmpty() else "",
        "diagnostics" to prefs.getBoolean("diagnostics", false),
        "updates" to prefs.getBoolean("updates", false),
        "notificationsAllowed" to NotificationManagerCompat.from(activity).areNotificationsEnabled()
    )

    private fun changeUpdates(enabled: Boolean, result: MethodChannel.Result) {
        if (!ready) { result.error("FIREBASE", "Firebase configuration unavailable", null); return }
        if (notificationReply != null) { result.error("BUSY", "Notification permission already open", null); return }
        if (enabled && Build.VERSION.SDK_INT >= 33 && activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            notificationReply = result
            activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION_CODE)
        } else finishUpdates(enabled, result)
    }

    private fun finishUpdates(enabled: Boolean, result: MethodChannel.Result) {
        val messaging = FirebaseMessaging.getInstance()
        prefs.edit().putBoolean("updates", enabled).apply()
        if (enabled) {
            messaging.isAutoInitEnabled = true
            // FCM persists/retries this operation when the device is offline.
            messaging.subscribeToTopic(TOPIC)
        } else {
            messaging.unsubscribeFromTopic(TOPIC)
            messaging.isAutoInitEnabled = false
            messaging.deleteToken()
        }
        result.success(state())
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_CODE) return false
        val reply = notificationReply ?: return true
        notificationReply = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) finishUpdates(true, reply)
        else reply.error("PERMISSION", "Notification permission was not granted", null)
        return true
    }

    fun dispose() {
        notificationReply?.error("CANCELLED", "Activity closed", null)
        notificationReply = null
    }

    companion object {
        const val PREFS = "airlink_services"
        const val TOPIC = "airlink_updates"
        const val PERMISSION_CODE = 992
        private val EVENTS = setOf("screen_view", "transfer_started", "transfer_completed", "transfer_paused", "pairing_completed", "media_selected")
        private val VALUES = mapOf(
            "screen_name" to setOf("home", "send", "receive", "activity", "settings"),
            "direction" to setOf("upload", "download"),
            "byte_bucket" to setOf("small", "medium", "large"),
            "language" to setOf("en", "ar"),
            "source" to setOf("photos", "videos", "music", "files")
        )
        private val KIND = Regex("[A-Za-z0-9_.\\\$<>,? ]+")
        private val FRAME = Regex("""#\d+ [^\s/\\]+( \((package|dart):[^)\s]+\))?""")
    }
}

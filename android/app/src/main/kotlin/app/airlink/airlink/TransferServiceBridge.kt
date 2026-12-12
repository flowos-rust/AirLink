package app.airlink.airlink

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Method channel between `lib/transfer_foreground.dart` and
 * [TransferForegroundService]. The exact contract is documented in
 * ANDROID-TRANSFER.md; in short Dart sends start/update/stop with one
 * notification state, and native sends back `action` (notification button)
 * and `stopped` (the system ended the service). Every reply is a plain
 * Boolean and no failure here is allowed to fail a transfer.
 */
class TransferServiceBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "app.airlink.airlink/transfer")
    private var permissionReply: MethodChannel.Result? = null

    init {
        TransferForegroundService.actionHandler = { id ->
            activity.runOnUiThread { channel.invokeMethod("action", mapOf("id" to id)) }
        }
        TransferForegroundService.stoppedHandler = {
            activity.runOnUiThread { channel.invokeMethod("stopped", null) }
        }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestNotificationPermission" -> requestNotificationPermission(result)
                "start" -> result.success(start(TransferNoticeState.fromMap(call.arguments as? Map<*, *>)))
                "update" -> {
                    val state = TransferNoticeState.fromMap(call.arguments as? Map<*, *>)
                    if (state == null) {
                        result.success(false)
                    } else {
                        // Recorded even while the service is still starting,
                        // so its first notification is the newest state.
                        TransferForegroundService.current = state
                        val service = TransferForegroundService.instance
                        service?.show(state)
                        result.success(service != null)
                    }
                }
                "stop" -> {
                    TransferForegroundService.current = null
                    // Cleared now so an immediate new transfer starts the
                    // service again instead of rendering into a dying one.
                    TransferForegroundService.instance = null
                    activity.stopService(Intent(activity, TransferForegroundService::class.java))
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun start(state: TransferNoticeState?): Boolean {
        if (state == null) return false
        TransferForegroundService.current = state
        // Already running (a second session, or a start Dart thought had
        // failed): just render the state instead of starting anything.
        TransferForegroundService.instance?.let {
            it.show(state)
            return TransferForegroundService.current != null
        }
        return try {
            val intent = Intent(activity, TransferForegroundService::class.java)
            if (Build.VERSION.SDK_INT >= 26) activity.startForegroundService(intent)
            else activity.startService(intent)
            true
        } catch (_: Exception) {
            // Android 12+ background start, the Android 15+ dataSync budget
            // already spent, OEM restrictions. The transfer continues
            // without keep-alive; Dart retries only for a new session.
            TransferForegroundService.current = null
            false
        }
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        // POST_NOTIFICATIONS exists from Android 13. Refusing it hides the
        // notification but does not stop a foreground service, so the reply
        // is information for Dart, never a gate on the transfer.
        if (Build.VERSION.SDK_INT < 33 ||
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        if (permissionReply != null) {
            result.success(false)
            return
        }
        permissionReply = result
        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION_CODE)
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_CODE) return false
        val reply = permissionReply ?: return true
        permissionReply = null
        reply.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        return true
    }

    fun dispose() {
        // The activity and its Flutter engine own every transfer, so a
        // service outliving them could only show progress nobody is making.
        channel.setMethodCallHandler(null)
        TransferForegroundService.actionHandler = null
        TransferForegroundService.stoppedHandler = null
        TransferForegroundService.current = null
        TransferForegroundService.instance = null
        activity.stopService(Intent(activity, TransferForegroundService::class.java))
        permissionReply?.success(false)
        permissionReply = null
    }

    companion object {
        // 991 is the picker, 992 is Firebase update notifications.
        const val PERMISSION_CODE = 993
    }
}

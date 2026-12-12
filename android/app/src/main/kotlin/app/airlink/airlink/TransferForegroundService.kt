package app.airlink.airlink

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat

/**
 * Keep-alive and progress notification for a transfer the Flutter engine owns.
 *
 * This service opens no sockets and no files. The Dart transfer engine keeps
 * its sockets, chunks, resume state, and SHA-256 verification; the service
 * only stops Android from treating the process as idle background work,
 * holds a partial wake lock so a transfer survives the screen turning off,
 * renders the state Dart sends, and forwards the notification button back to
 * Dart. If the engine dies there is no transfer left to protect, so the
 * service is not sticky, stops when the task is removed, and is stopped by
 * the bridge when the activity is destroyed. Saved chunks resume next time.
 *
 * Type: `dataSync`, the Android 14+ type for user-started uploads/downloads
 * and data transfer, declared with FOREGROUND_SERVICE and
 * FOREGROUND_SERVICE_DATA_SYNC. It needs no runtime prerequisite permission.
 * Targeting Android 15+ also means a total of 6 hours of background dataSync
 * time per 24 hours; [onTimeout] stops promptly instead of letting the
 * system kill the process, and Dart is told so progress events do not try to
 * restart it. Starting is only ever attempted for a new transfer session, and
 * a refusal (for example an incoming transfer that begins while the app is
 * in the background on Android 12+) degrades to no keep-alive, never a crash
 * and never a failed transfer.
 */
class TransferForegroundService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wakeLockAt = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Also here, not only in onCreate: a stop clears the instance, and
        // Android may deliver the next start to this same service object.
        instance = this
        if (intent?.action == ACTION_TRANSFER_BUTTON) {
            // Delivered by the notification PendingIntent, not by
            // startForegroundService, so there is no startForeground debt.
            val handler = actionHandler
            val id = intent.getStringExtra(EXTRA_ID)
            if (handler == null) {
                // The engine is gone; do not leave a zombie notification.
                current = null
                stopSelf()
            } else if (id != null) {
                // Dart pauses or cancels, then ends the session, which stops
                // this service once the transfer has actually unwound.
                handler(id)
            }
            return START_NOT_STICKY
        }
        val state = current
        // startForegroundService() obliges a prompt startForeground() even
        // when a stop raced the start, so promote first, then stop if the
        // session is already gone.
        if (!promote(state ?: FALLBACK)) {
            current = null
            stoppedHandler?.invoke()
            stopSelf()
            return START_NOT_STICKY
        }
        if (state == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        refreshWakeLock()
        return START_NOT_STICKY
    }

    /** Renders newer state from Dart, in-process; no intent round trip. */
    fun show(state: TransferNoticeState) {
        if (current == null) return
        // startForeground again rather than NotificationManager.notify, so
        // the foreground notification also updates when the person refused
        // POST_NOTIFICATIONS and only the task manager shows it.
        if (!promote(state)) {
            current = null
            stoppedHandler?.invoke()
            stopSelf()
            return
        }
        refreshWakeLock()
    }

    override fun onTimeout(startId: Int) = timeLimitReached()

    override fun onTimeout(startId: Int, fgsType: Int) = timeLimitReached()

    private fun timeLimitReached() {
        // Android 15+ dataSync budget: the service is no longer foreground
        // and must stop within seconds. The Dart transfer is not cancelled;
        // it continues without keep-alive for as long as the process lives,
        // and its saved chunks resume if the process is then killed.
        current = null
        instance = null
        stoppedHandler?.invoke()
        stopSelf()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Swiping AirLink away destroys the Flutter engine that owns the
        // transfer, so keeping the notification would only lie about it.
        current = null
        instance = null
        stoppedHandler?.invoke()
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }

    private fun promote(state: TransferNoticeState): Boolean = try {
        createChannel(state.channelName)
        val notification = notification(state)
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(
                NOTIFICATION_ID, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        true
    } catch (_: Exception) {
        // SecurityException (type/permission) and IllegalStateException,
        // including Android 12+ ForegroundServiceStartNotAllowedException.
        // Keep-alive is best effort; the transfer itself must not fail.
        false
    }

    private fun createChannel(name: String?) {
        if (Build.VERSION.SDK_INT < 26) return
        // Recreating an existing channel only updates its name, which is how
        // the app's chosen language reaches system settings; the importance
        // the person may have changed there is left alone by Android.
        val channel = NotificationChannel(
            CHANNEL, name ?: "AirLink transfers", NotificationManager.IMPORTANCE_LOW
        )
        channel.setShowBadge(false)
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    private fun notification(state: TransferNoticeState): Notification {
        val open = PendingIntent.getActivity(
            this, 7101,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(state.title)
            .setContentText(state.text)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            // File names are for the person transferring, not the lock screen.
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setProgress(1000, state.permille(), state.indeterminate)
        state.actionLabel?.let { label ->
            // Explicit intent to a non-exported service; the PendingIntent
            // carries our identity. Extras are not part of PendingIntent
            // identity, so UPDATE_CURRENT is what moves the button to the
            // session now displayed.
            val button = PendingIntent.getService(
                this, 7102,
                Intent(this, TransferForegroundService::class.java)
                    .setAction(ACTION_TRANSFER_BUTTON)
                    .putExtra(EXTRA_ID, state.id),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.addAction(0, label, button)
        }
        return builder.build()
    }

    private fun refreshWakeLock() {
        // A foreground service alone does not keep the CPU running with the
        // screen off. The lock always has a timeout so a bug cannot drain
        // the battery forever, and progress refreshes it well before then.
        val now = SystemClock.elapsedRealtime()
        val lock = wakeLock ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AirLink:transfer")
            .apply { setReferenceCounted(false) }
            .also { wakeLock = it }
        if (!lock.isHeld || now - wakeLockAt > WAKE_LOCK_REFRESH_MS) {
            if (lock.isHeld) lock.release()
            lock.acquire(WAKE_LOCK_TIMEOUT_MS)
            wakeLockAt = now
        }
    }

    companion object {
        const val CHANNEL = "airlink_transfers"
        const val NOTIFICATION_ID = 41217
        private const val ACTION_TRANSFER_BUTTON = "app.airlink.airlink.TRANSFER_BUTTON"
        private const val EXTRA_ID = "session"
        private const val WAKE_LOCK_TIMEOUT_MS = 2L * 60 * 60 * 1000
        private const val WAKE_LOCK_REFRESH_MS = 30L * 60 * 1000
        private val FALLBACK = TransferNoticeState("transfer", "AirLink", "", 0L, 0L)

        /** Latest state from Dart; read by the service whenever it starts. */
        @Volatile var current: TransferNoticeState? = null
        @Volatile var instance: TransferForegroundService? = null

        /** Set by the bridge while a Flutter engine exists. */
        @Volatile var actionHandler: ((String) -> Unit)? = null
        @Volatile var stoppedHandler: (() -> Unit)? = null
    }
}

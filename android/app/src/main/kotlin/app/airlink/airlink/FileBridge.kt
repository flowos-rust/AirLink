package app.airlink.airlink

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import kotlin.concurrent.thread
import java.util.Locale

/**
 * Opens or shares a received file. The file stays in the app sandbox and the
 * other app gets a temporary read grant for that one file through
 * [FileProvider] (see res/xml/file_paths.xml); nothing is copied to shared
 * storage. Replies false when no app handles the type, so the UI can say so.
 */
class FileBridge(private val activity: Activity, messenger: BinaryMessenger) {
    init {
        MethodChannel(messenger, "app.airlink.airlink/files").setMethodCallHandler { call, result ->
            val path = call.argument<String>("path")
            when (call.method) {
                "open" -> result.success(path?.let { open(it) } ?: false)
                "sha256" -> {
                    if (path == null) result.success(null) else sha256(path, result)
                }
                "share" -> result.success(path?.let { share(it) } ?: false)
                "openHotspotSettings" -> result.success(openHotspotSettings())
                else -> result.notImplemented()
            }
        }
    }

    /**
     * Hardware-accelerated SHA-256 on a background thread. Hashing runs
     * before the first byte and after the last one; the pure-Dart
     * implementation made a 500 MiB file feel stuck for tens of seconds.
     */
    private fun sha256(path: String, result: MethodChannel.Result) {
        thread(name = "airlink-sha256", priority = Thread.MIN_PRIORITY) {
            val digest = try {
                val file = File(path)
                if (!file.isFile) null else {
                    val md = MessageDigest.getInstance("SHA-256")
                    FileInputStream(file).use { input ->
                        val buffer = ByteArray(1024 * 1024)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            md.update(buffer, 0, read)
                        }
                    }
                    md.digest().joinToString("") {
                        String.format(Locale.US, "%02x", it)
                    }
                }
            } catch (_: Exception) {
                null
            }
            activity.runOnUiThread { result.success(digest) }
        }
    }

    private fun mimeType(file: File): String {
        val extension = file.extension.lowercase(Locale.US)
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "*/*"
    }

    /** Null when the file is gone or outside the provider's own folders. */
    private fun uri(path: String) = try {
        val file = File(path)
        if (!file.isFile) null
        else file to FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", file)
    } catch (_: IllegalArgumentException) {
        null
    }

    private fun open(path: String): Boolean {
        val (file, uri) = uri(path) ?: return false
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mimeType(file))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return try {
            activity.startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    private fun share(path: String): Boolean {
        val (file, uri) = uri(path) ?: return false
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mimeType(file)
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_TITLE, file.name)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return try {
            activity.startActivity(Intent.createChooser(intent, file.name))
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    /**
     * AirLink cannot create a hotspot itself without location/nearby
     * permissions and OEM-specific behaviour, so it opens the system
     * tethering screen and lets the user switch the hotspot on there.
     * Falls back to Wi-Fi settings where the tether screen is absent.
     */
    private fun openHotspotSettings(): Boolean {
        for (action in listOf("android.settings.TETHER_SETTINGS", Settings.ACTION_WIFI_SETTINGS)) {
            try {
                activity.startActivity(Intent(action))
                return true
            } catch (_: ActivityNotFoundException) {
                // Try the next screen.
            } catch (_: SecurityException) {
                // Try the next screen.
            }
        }
        return false
    }

}

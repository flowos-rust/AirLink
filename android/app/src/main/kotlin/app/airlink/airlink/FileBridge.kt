package app.airlink.airlink

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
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
                "share" -> result.success(path?.let { share(it) } ?: false)
                else -> result.notImplemented()
            }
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
}

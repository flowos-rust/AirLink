package app.airlink.airlink

import android.Manifest
import android.content.ContentUris
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    /** One installed APK of an app: the base, or one installed split. */
    private data class ApkPart(val file: File, val size: Long, val base: Boolean)
    private data class Entry(
        val id: String, val name: String, val size: Long, val category: String?,
        val uri: Uri? = null, val apkParts: List<ApkPart> = emptyList(),
        val label: String? = null, val packageName: String? = null
    )
    private val entries = LinkedHashMap<String, Entry>()
    private val io = Executors.newSingleThreadExecutor()
    private var permissionReply: MethodChannel.Result? = null
    private var firebaseBridge: FirebaseBridge? = null
    private var transferBridge: TransferServiceBridge? = null
    private var hotspotBridge: HotspotBridge? = null
    private var nativeBridge: NativeTransferBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        firebaseBridge = FirebaseBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        transferBridge = TransferServiceBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        FileBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        hotspotBridge = HotspotBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        nativeBridge = NativeTransferBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.airlink.airlink/picker")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestAccess" -> requestAccess(result)
                    "list" -> background(result) { listEntries() }
                    "icon" -> background(result) { appIcon(call.arguments as? String) }
                    "prepare" -> {
                        val ids = call.arguments as? List<*>
                        if (ids == null || ids.any { it !is String } || ids.size > 10000) {
                            result.error("PICKER", "Invalid selection", null)
                        } else {
                            background(result) { prepare(ids.filterIsInstance<String>()) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun requestAccess(result: MethodChannel.Result) {
        if (permissionReply != null) {
            result.error("PICKER", "Permission request already open", null)
            return
        }
        val permissions = when {
            Build.VERSION.SDK_INT >= 34 -> arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO,
                Manifest.permission.READ_MEDIA_AUDIO, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED
            )
            Build.VERSION.SDK_INT >= 33 -> arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO,
                Manifest.permission.READ_MEDIA_AUDIO
            )
            else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (permissions.isEmpty()) { result.success(null); return }
        permissionReply = result
        requestPermissions(permissions.toTypedArray(), 991)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        firebaseBridge?.onPermissionResult(requestCode, grantResults)
        transferBridge?.onPermissionResult(requestCode, grantResults)
        hotspotBridge?.onPermissionResult(requestCode, grantResults)
        if (requestCode == 991) {
            permissionReply?.success(null)
            permissionReply = null
        }
    }

    private fun background(result: MethodChannel.Result, task: () -> Any) {
        io.execute {
            try {
                val value = task()
                runOnUiThread { result.success(value) }
            } catch (e: Exception) {
                runOnUiThread { result.error("PICKER", e.message ?: "Files unavailable", null) }
            }
        }
    }

    private fun listEntries(): List<Map<String, Any?>> {
        entries.clear()
        val all = MediaStore.Files.getContentUri("external")
        val cols = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.MIME_TYPE, MediaStore.MediaColumns.SIZE)
        try {
            contentResolver.query(all, cols, null, null, "${MediaStore.MediaColumns.DATE_MODIFIED} DESC")?.use { cursor ->
                while (cursor.moveToNext() && entries.size < 10000) {
                    val name = cursor.getString(1) ?: continue
                    val mime = cursor.getString(2) ?: ""
                    val size = cursor.getLong(3)
                    if (name.isEmpty() || size <= 0L) continue
                    val collection = when {
                        mime.startsWith("image/") -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                        mime.startsWith("video/") -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                        mime.startsWith("audio/") -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
                        else -> all
                    }
                    val kind = when {
                        mime.startsWith("image/") -> "photos"
                        mime.startsWith("video/") -> "videos"
                        mime.startsWith("audio/") -> "music"
                        else -> null
                    }
                    val uri = ContentUris.withAppendedId(collection, cursor.getLong(0))
                    val id = uri.toString()
                    entries[id] = Entry(id, name, size, kind, uri = uri)
                }
            }
        } catch (_: SecurityException) {
            // User declined media access; app APKs and explicit file import remain available.
        }
        val launch = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        for (info in packageManager.queryIntentActivities(launch, 0)) {
            val app = info.activityInfo.applicationInfo
            val id = "app:${app.packageName}"
            if (entries.containsKey(id)) continue
            // The base APK plus every split Android installed on this device
            // (ABI, density, language, installed features). Splits that were
            // never installed here do not exist to send. If any part cannot
            // be read the whole app is omitted: offering a partial set would
            // only deliver something that cannot install.
            val base = app.sourceDir ?: continue
            val dirs = listOf(base) +
                (app.splitSourceDirs?.toList() ?: emptyList()).filter { !it.isNullOrEmpty() }
            if (dirs.size > MAX_APK_PARTS || dirs.distinct().size != dirs.size) continue
            val parts = dirs.mapIndexed { index, dir ->
                val file = File(dir)
                ApkPart(file, file.length(), index == 0)
            }
            if (parts.any { !it.file.canRead() || it.size <= 0L }) continue
            val label = app.loadLabel(packageManager).toString()
            // A split app is never named like one APK; Dart names the folder
            // and parts (lib/app_bundle.dart) from label/package/parts.
            entries[id] = Entry(id, if (parts.size == 1) "$label.apk" else label,
                parts.sumOf { it.size }, "apps", apkParts = parts, label = label,
                packageName = app.packageName)
        }
        return entries.values.map { mapOf("id" to it.id, "name" to it.name, "size" to it.size,
            "category" to it.category, "label" to it.label, "packageName" to it.packageName,
            "parts" to maxOf(1, it.apkParts.size)) }
    }

    private fun appIcon(id: String?): ByteArray {
        val appPackage = id?.let { entries[it]?.packageName } ?: return byteArrayOf()
        val drawable = packageManager.getApplicationIcon(appPackage)
        val bitmap = Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888)
        return try {
            drawable.setBounds(0, 0, 96, 96)
            drawable.draw(Canvas(bitmap))
            ByteArrayOutputStream().use { output ->
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)
                output.toByteArray()
            }
        } finally {
            bitmap.recycle()
        }
    }

    /**
     * One row per real file to transfer. Media produce one staged row; an app
     * produces one row per installed APK part, base first, each with its
     * original file name so Dart can keep split names meaningful.
     */
    private fun prepare(ids: List<String>): List<Map<String, Any>> {
        val selected = ids.distinct().map { entries[it] ?: throw IOException("Selection changed; refresh files") }
        if (selected.isEmpty()) return emptyList()
        val dir = File(cacheDir, "airlink_picker/${UUID.randomUUID()}")
        if (!dir.mkdirs()) throw IOException("Storage unavailable")
        try {
            var available = dir.usableSpace
            val result = mutableListOf<Map<String, Any>>()
            for ((i, entry) in selected.withIndex()) {
                if (entry.apkParts.isNotEmpty()) {
                    // No staging copy and no merged archive: the installed
                    // APKs are hashed and streamed where they already are,
                    // keeping their signatures. An app updated since listing
                    // changes size or path, and mixing versions cannot
                    // install, so ask for a refresh instead.
                    if (entry.apkParts.any { !it.file.canRead() || it.file.length() != it.size }) {
                        throw IOException("App changed; refresh files")
                    }
                    for (part in entry.apkParts) {
                        result.add(mapOf("id" to entry.id, "path" to part.file.absolutePath,
                            "size" to part.size, "part" to if (part.base) "base" else "split",
                            "fileName" to part.file.name))
                    }
                    continue
                }
                if (entry.size > available) throw IOException("Insufficient storage")
                val extension = entry.name.substringAfterLast('.', "").take(12).filter { it.isLetterOrDigit() }
                val output = File(dir, if (extension.isEmpty()) "$i" else "$i.$extension")
                val input = entry.uri?.let { contentResolver.openInputStream(it) }
                    ?: throw IOException("Cannot read selected file")
                input.use { source ->
                    output.outputStream().buffered().use { destination -> source.copyTo(destination, 256 * 1024) }
                }
                if (output.length() != entry.size) throw IOException("File size changed during preparation")
                available -= output.length()
                result.add(mapOf("id" to entry.id, "path" to output.absolutePath, "size" to entry.size))
            }
            return result
        } catch (e: Exception) {
            dir.deleteRecursively()
            throw e
        }
    }

    override fun onDestroy() {
        hotspotBridge?.dispose()
        nativeBridge?.dispose()
        transferBridge?.dispose()
        firebaseBridge?.dispose()
        permissionReply?.error("PICKER", "Activity closed", null)
        permissionReply = null
        io.shutdown()
        super.onDestroy()
    }
    private companion object {
        /** Real split sets are far smaller; a bound keeps a broken package
         *  record from turning one tap into an unbounded queue. */
        const val MAX_APK_PARTS = 128
    }
}

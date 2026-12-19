package app.airlink.airlink

import android.app.Activity
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.RandomAccessFile
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Native data plane. Dart keeps pairing/control (TLS-pinned HTTP);
 * file bytes move over plain TCP sockets here, encrypted frame by
 * frame with AES-256-GCM (hardware accelerated) under a key derived
 * from the pairing session token, which never travels on this
 * socket. Dart TLS + HttpServer + file writes on one isolate capped
 * real phones at hundreds of KB/s on a 5 GHz hotspot; native
 * threads with 1 MiB socket buffers and 256 KiB frames remove that
 * ceiling. The Dart stream path remains as fallback.
 *
 * Wire per connection: one header line
 *   AIRLINK1 <offerId> <offset> <length> <noncePrefixHex> <hmacHex>\n
 * then frames of [4-byte length][AES-GCM ciphertext+tag], nonce =
 * prefix(4) || counter(8), counter from 0. Receiver writes plaintext
 * at offset sequentially and records landed ranges for resume sync.
 */
class NativeTransferBridge(activity: Activity, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newCachedThreadPool { r ->
        Thread(r, "airlink-native").apply { isDaemon = true }
    }
    private val sendBudget = Semaphore(6)

    private class Offer(
        val path: String, val size: Long, val token: String,
        val alreadyDone: Long
    ) {
        val written = AtomicLong(0)
        val ranges = mutableListOf<LongArray>() // [start,end) landed
        @Volatile var active = 0
    }

    private val offers = ConcurrentHashMap<String, Offer>()
    @Volatile private var server: ServerSocket? = null
    @Volatile private var cancelled = false
    private val sendProgress = ConcurrentHashMap<String, AtomicLong>()

    init {
        MethodChannel(messenger, "app.airlink.airlink/native-transfer")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "registerOffer" -> {
                        val id = call.argument<String>("offerId")
                        val path = call.argument<String>("path")
                        val size = (call.argument<Number>("size"))?.toLong()
                        val token = call.argument<String>("token")
                        val done = (call.argument<Number>("alreadyDone"))?.toLong() ?: 0
                        if (id == null || path == null || size == null || token == null) {
                            result.success(null)
                        } else {
                            offers[id] = Offer(path, size, token, done)
                            result.success(ensureServer())
                        }
                    }
                    "landedRanges" -> {
                        val offer = offers[call.argument<String>("offerId")]
                        val ranges = offer?.let {
                            synchronized(it.ranges) {
                                it.ranges.map { r -> listOf(r[0], r[1]) }
                            }
                        } ?: emptyList()
                        result.success(ranges)
                    }
                    "receivedBytes" -> {
                        val offer = offers[call.argument<String>("offerId")]
                        result.success(
                            if (offer == null) 0L
                            else offer.alreadyDone + offer.written.get()
                        )
                    }
                    "send" -> send(call.arguments as Map<*, *>, result)
                    "sendProgress" -> result.success(
                        sendProgress[call.argument<String>("offerId")]?.get() ?: 0L
                    )
                    "cancelSend" -> {
                        cancelled = true
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun key(token: String): SecretKeySpec {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest("airlink-native-v1:$token".toByteArray(Charsets.UTF_8))
        return SecretKeySpec(digest, "AES")
    }

    private fun hmac(token: String, data: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(
            MessageDigest.getInstance("SHA-256")
                .digest("airlink-native-auth:$token".toByteArray(Charsets.UTF_8)),
            "HmacSHA256"
        ))
        return mac.doFinal(data.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }

    @Synchronized
    private fun ensureServer(): Int? {
        server?.let { if (!it.isClosed) return it.localPort }
        return try {
            val socket = ServerSocket(0)
            socket.reuseAddress = true
            server = socket
            io.execute {
                while (!socket.isClosed) {
                    try {
                        val client = socket.accept()
                        io.execute { receive(client) }
                    } catch (_: Exception) {
                        break
                    }
                }
            }
            socket.localPort
        } catch (_: Exception) {
            null
        }
    }

    private fun receive(socket: Socket) {
        try {
            socket.tcpNoDelay = true
            socket.receiveBufferSize = 1024 * 1024
            socket.soTimeout = 60_000
            val input = DataInputStream(BufferedInputStream(socket.getInputStream(), 256 * 1024))
            val header = readLine(input) ?: return
            val parts = header.split(' ')
            if (parts.size != 7 || parts[0] != "AIRLINK1") return
            val offer = offers[parts[1]] ?: return
            val offset = parts[2].toLong()
            val length = parts[3].toLong()
            if (offset < 0 || length < 0 || offset + length > offer.size) return
            val signed = parts.subList(0, 6).joinToString(" ")
            if (hmac(offer.token, signed) != parts[6]) return
            val prefix = parts[4].chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            if (prefix.size != 4) return
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            val key = key(offer.token)
            val raf = RandomAccessFile(File(offer.path), "rw")
            var landed = 0L
            try {
                raf.seek(offset)
                var counter = 0L
                while (landed < length) {
                    val frameLen = input.readInt()
                    if (frameLen <= 16 || frameLen > 512 * 1024) return
                    val frame = ByteArray(frameLen)
                    input.readFully(frame)
                    val nonce = ByteArray(12)
                    System.arraycopy(prefix, 0, nonce, 0, 4)
                    for (i in 0 until 8) nonce[4 + i] = (counter shr (56 - 8 * i)).toByte()
                    counter++
                    cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, nonce))
                    val plain = cipher.doFinal(frame)
                    raf.write(plain)
                    landed += plain.size
                    offer.written.addAndGet(plain.size.toLong())
                }
            } finally {
                raf.close()
                if (landed > 0) {
                    synchronized(offer.ranges) {
                        offer.ranges.add(longArrayOf(offset, offset + landed))
                    }
                }
            }
        } catch (_: Exception) {
            // Dropped segment: landed range recorded above; Dart
            // resume recomputes missing ranges from it.
        } finally {
            try { socket.close() } catch (_: Exception) {}
        }
    }

    private fun readLine(input: DataInputStream): String? {
        val bytes = mutableListOf<Byte>()
        while (bytes.size < 1024) {
            val b = input.read()
            if (b < 0) return null
            if (b == '\n'.code) return String(bytes.toByteArray(), Charsets.UTF_8)
            bytes.add(b.toByte())
        }
        return null
    }

    private fun send(args: Map<*, *>, result: MethodChannel.Result) {
        val host = args["host"] as? String
        val port = (args["port"] as? Number)?.toInt()
        val token = args["token"] as? String
        val offerId = args["offerId"] as? String
        val path = args["filePath"] as? String
        val segments = (args["segments"] as? List<*>)?.mapNotNull { row ->
            val pair = row as? List<*> ?: return@mapNotNull null
            val start = (pair.getOrNull(0) as? Number)?.toLong() ?: return@mapNotNull null
            val end = (pair.getOrNull(1) as? Number)?.toLong() ?: return@mapNotNull null
            start to end
        }
        if (host == null || port == null || token == null ||
            offerId == null || path == null || segments.isNullOrEmpty()
        ) {
            result.error("NATIVE", "native unsupported: bad arguments", null)
            return
        }
        cancelled = false
        val progress = AtomicLong(0)
        sendProgress[offerId] = progress
        io.execute {
            var failure: Exception? = null
            val threads = segments.map { (start, end) ->
                Thread {
                    try {
                        sendBudget.acquire()
                        try {
                            sendSegment(host, port, token, offerId, path, start, end, progress)
                        } finally {
                            sendBudget.release()
                        }
                    } catch (e: Exception) {
                        synchronized(this) { if (failure == null) failure = e }
                    }
                }.apply { isDaemon = true; start() }
            }
            threads.forEach { it.join() }
            main.post {
                val error = failure
                if (error == null) result.success(null)
                else result.error("NATIVE", "native send failed: ${error.javaClass.simpleName}", null)
            }
        }
    }

    private fun sendSegment(
        host: String, port: Int, token: String, offerId: String,
        path: String, start: Long, end: Long, progress: AtomicLong
    ) {
        Socket().use { socket ->
            socket.tcpNoDelay = true
            socket.sendBufferSize = 1024 * 1024
            socket.connect(java.net.InetSocketAddress(host, port), 10_000)
            socket.soTimeout = 60_000
            val out = DataOutputStream(BufferedOutputStream(socket.getOutputStream(), 256 * 1024))
            val prefix = ByteArray(4).also { SecureRandom().nextBytes(it) }
            val prefixHex = prefix.joinToString("") { "%02x".format(it) }
            val header = "AIRLINK1 $offerId $start ${end - start} $prefixHex"
            out.write("$header ${hmac(token, header)}\n".toByteArray(Charsets.UTF_8))
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            val key = key(token)
            val raf = RandomAccessFile(File(path), "r")
            try {
                raf.seek(start)
                var remaining = end - start
                var counter = 0L
                val buffer = ByteArray(256 * 1024)
                while (remaining > 0) {
                    if (cancelled) throw InterruptedException("cancelled")
                    val want = minOf(buffer.size.toLong(), remaining).toInt()
                    raf.readFully(buffer, 0, want)
                    val nonce = ByteArray(12)
                    System.arraycopy(prefix, 0, nonce, 0, 4)
                    for (i in 0 until 8) nonce[4 + i] = (counter shr (56 - 8 * i)).toByte()
                    counter++
                    cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
                    val frame = cipher.doFinal(buffer, 0, want)
                    out.writeInt(frame.size)
                    out.write(frame)
                    remaining -= want
                    progress.addAndGet(want.toLong())
                }
                out.flush()
            } finally {
                raf.close()
            }
        }
    }

    fun dispose() {
        cancelled = true
        try { server?.close() } catch (_: Exception) {}
        server = null
    }
}

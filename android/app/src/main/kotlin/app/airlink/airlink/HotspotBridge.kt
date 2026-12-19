package app.airlink.airlink

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.util.SparseIntArray
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.location.LocationManager
import java.net.NetworkInterface
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Local-only hotspot for pairing, so the two phones need no shared
 * Wi-Fi and the user never opens system settings.
 *
 * Receiver: [startHotspot] asks for the runtime permission Android
 * requires (NEARBY_WIFI_DEVICES on Android 13+, fine location before
 * that), then `WifiManager.startLocalOnlyHotspot`. The SSID and
 * passphrase go back to Dart, which embeds them in the pairing QR.
 *
 * Sender: [connectHotspot] joins that network through
 * `WifiNetworkSpecifier` and binds the process to it, so transfer
 * sockets use the hotspot despite it having no internet. Android
 * shows its own one-time connect dialog; no app can bypass it.
 *
 * Every failure answers a structured status map (denied, permanently
 * denied, OEM failure reason, exception) so Dart can say exactly what
 * happened in Arabic instead of failing silently. On Android 13+ the
 * hotspot is requested on the 5 GHz band first (SHAREit-class speeds
 * need it; 2.4 GHz caps far lower), falling back to the default band
 * when the OEM refuses.
 */
class HotspotBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val wifi: WifiManager =
        activity.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val connectivity: ConnectivityManager =
        activity.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var hotspotInfo: Map<String, Any?>? = null
    private var triedFiveGhz = false
    private var startReply: MethodChannel.Result? = null
    private val handler = Handler(Looper.getMainLooper())
    private var startTimeout: Runnable? = null
    private var addressesBefore: Set<String> = emptySet()
    private var permissionReply: MethodChannel.Result? = null

    private var boundNetwork: Network? = null
    private var wifiLock: WifiManager.WifiLock? = null

    /**
     * Wi-Fi power save is a silent throughput killer on phone
     * hotspots: the radio dozes between beacons and a single TCP
     * flow crawls at hundreds of KB/s while the link looks fine.
     * A low-latency lock (high-performance before Android 10)
     * keeps the radio awake for the transfer only.
     */
    private fun acquireWifiLock() {
        if (wifiLock?.isHeld == true) return
        try {
            val mode = if (Build.VERSION.SDK_INT >= 29)
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            else
                @Suppress("DEPRECATION") WifiManager.WIFI_MODE_FULL_HIGH_PERF
            wifiLock = wifi.createWifiLock(mode, "airlink-transfer").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: Exception) {
            // Lock refused: transfer still runs, possibly slower.
        }
    }

    private fun releaseWifiLock() {
        try {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {
        }
        wifiLock = null
    }

    /** Negotiated link facts for the status line, so slowness can
     *  be told apart from a weak 2.4 GHz / low-rate association. */
    private fun linkInfo(): Map<String, Any?> {
        return try {
            @Suppress("DEPRECATION")
            val info = wifi.connectionInfo
            mapOf(
                "frequencyMhz" to info?.frequency,
                "linkSpeedMbps" to info?.linkSpeed,
                "rssi" to info?.rssi
            )
        } catch (_: Exception) {
            emptyMap()
        }
    }
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var connectReply: MethodChannel.Result? = null

    init {
        MethodChannel(messenger, "app.airlink.airlink/hotspot")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startHotspot" -> startHotspot(result)
                    "permissionState" -> result.success(
                        mapOf(
                            "granted" to (
                                activity.checkSelfPermission(requiredPermission()) ==
                                    PackageManager.PERMISSION_GRANTED
                                ),
                            "permission" to requiredPermission()
                        )
                    )
                    "stopHotspot" -> {
                        stopHotspot()
                        result.success(null)
                    }
                    "connectHotspot" -> {
                        val ssid = call.argument<String>("ssid")
                        val passphrase = call.argument<String>("passphrase")
                        if (ssid.isNullOrEmpty()) result.success(false)
                        else connectHotspot(ssid, passphrase, result)
                    }
                    "linkInfo" -> result.success(linkInfo())
                    "detectHotspot" -> result.success(detectHotspot())
                    "disconnectHotspot" -> {
                        disconnectHotspot()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun requiredPermission(): String =
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.NEARBY_WIFI_DEVICES
        else Manifest.permission.ACCESS_FINE_LOCATION

    private fun startHotspot(result: MethodChannel.Result) {
        hotspotInfo?.let {
            result.success(it)
            return
        }
        if (startReply != null || permissionReply != null) {
            result.success(mapOf("status" to "busy"))
            return
        }
        val permission = requiredPermission()
        if (activity.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) {
            // Dart shows the Arabic explanation before calling, so the
            // system dialog is not a surprise.
            permissionReply = result
            activity.requestPermissions(arrayOf(permission), REQUEST_CODE)
            return
        }
        launchHotspot(result)
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQUEST_CODE) return
        val reply = permissionReply ?: return
        permissionReply = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            launchHotspot(reply)
        } else {
            val permanent = !activity.shouldShowRequestPermissionRationale(
                requiredPermission()
            )
            reply.success(
                mapOf(
                    "status" to if (permanent) "denied_permanent" else "denied"
                )
            )
        }
    }

    private fun launchHotspot(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 26) {
            result.success(mapOf("status" to "unsupported"))
            return
        }
        if (!wifi.isWifiEnabled) {
            result.success(mapOf("status" to "wifi_off"))
            return
        }
        if (Build.VERSION.SDK_INT < 33) {
            val location = activity.getSystemService(Context.LOCATION_SERVICE)
                as? LocationManager
            val on = try {
                location?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true ||
                    location?.isProviderEnabled(LocationManager.NETWORK_PROVIDER) == true
            } catch (_: Exception) { true }
            if (!on) {
                result.success(mapOf("status" to "location_off"))
                return
            }
        }
        addressesBefore = localAddresses()
        startReply = result
        triedFiveGhz = false
        launchHotspotAttempt()
    }

    private fun localAddresses(): Set<String> = try {
        NetworkInterface.getNetworkInterfaces().toList()
            .filter { it.isUp && !it.isLoopback }
            .flatMap { iface ->
                iface.inetAddresses.toList()
                    .filter { it is java.net.Inet4Address }
                    .map { iface.name + "=" + it.hostAddress }
            }.toSet()
    } catch (_: Exception) { emptySet() }

    /** AP interface address that appeared with the hotspot, or an
     *  ap/swlan interface. onStarted alone is not proof: some OEMs
     *  report started while no AP interface ever comes up, which
     *  showed "ready" for a hotspot that was not on. */
    private fun apAddress(): String? {
        val now = localAddresses()
        val fresh = now - addressesBefore
        val pool = if (fresh.isNotEmpty()) fresh else now
        return pool.firstOrNull {
            val name = it.substringBefore('=').lowercase()
            name.contains("ap") || name.contains("swlan")
        }?.substringAfter('=')
            ?: fresh.firstOrNull()?.substringAfter('=')
    }

    private fun launchHotspotAttempt() {
        startTimeout?.let { handler.removeCallbacks(it) }
        val timeout = Runnable {
            if (startReply == null) return@Runnable
            if (triedFiveGhz) {
                triedFiveGhz = false
                launchHotspotAttempt()
            } else {
                answerStart(mapOf("status" to "timeout"))
            }
        }
        startTimeout = timeout
        handler.postDelayed(timeout, 15_000)
        val callback = object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(
                started: WifiManager.LocalOnlyHotspotReservation
            ) {
                reservation = started
                acquireWifiLock()
                val info = describe(started)
                if (info == null) {
                    answerStart(mapOf("status" to "no_credentials"))
                    return
                }
                // Verify the AP interface actually exists before
                // calling it ready; poll briefly, then fail honestly
                // to the manual route instead of a false ready.
                var waited = 0
                fun check() {
                    if (startReply == null) return
                    val address = apAddress()
                    if (address != null) {
                        val verified = info + ("address" to address)
                        hotspotInfo = verified
                        answerStart(verified)
                    } else if (waited >= 6000) {
                        try { started.close() } catch (_: Exception) {}
                        reservation = null
                        hotspotInfo = null
                        answerStart(mapOf("status" to "unverified"))
                    } else {
                        waited += 500
                        handler.postDelayed({ check() }, 500)
                    }
                }
                check()
            }

            override fun onStopped() {
                reservation = null
                hotspotInfo = null
                answerStart(mapOf("status" to "stopped"))
            }

            override fun onFailed(reason: Int) {
                reservation = null
                hotspotInfo = null
                if (triedFiveGhz) {
                    triedFiveGhz = false
                    launchHotspotAttempt()
                    return
                }
                answerStart(mapOf("status" to "failed", "reason" to reason))
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= 33 && !triedFiveGhz) {
                triedFiveGhz = true
                val channels = SparseIntArray()
                channels.put(SoftApConfiguration.BAND_5GHZ, 0)
                val config = SoftApConfiguration.Builder()
                    .setChannels(channels)
                    .build()
                wifi.startLocalOnlyHotspotWithConfiguration(
                    config,
                    { command -> Handler(Looper.getMainLooper()).post(command) },
                    callback
                )
            } else {
                wifi.startLocalOnlyHotspot(
                    callback,
                    Handler(Looper.getMainLooper())
                )
            }
        } catch (e: Exception) {
            if (triedFiveGhz) {
                triedFiveGhz = false
                launchHotspotAttempt()
                return
            }
            answerStart(
                mapOf(
                    "status" to "exception",
                    "reason" to e.javaClass.simpleName
                )
            )
        }
    }

    private fun answerStart(info: Map<String, Any?>) {
        val reply = startReply ?: return
        startReply = null
        startTimeout?.let { handler.removeCallbacks(it) }
        startTimeout = null
        try {
            reply.success(info)
        } catch (_: Exception) {
            // Engine detached while the hotspot was starting.
        }
    }

    private fun describe(
        started: WifiManager.LocalOnlyHotspotReservation
    ): Map<String, Any?>? {
        var ssid: String? = null
        var passphrase: String? = null
        var band: String? = null
        if (Build.VERSION.SDK_INT >= 30) {
            val config = started.softApConfiguration
            passphrase = config.passphrase
            val channels = config.channels
            band = when {
                channels.get(SoftApConfiguration.BAND_5GHZ, -1) >= 0 -> "5GHz"
                channels.get(SoftApConfiguration.BAND_6GHZ, -1) >= 0 -> "6GHz"
                channels.get(SoftApConfiguration.BAND_2GHZ, -1) >= 0 -> "2.4GHz"
                else -> null
            }
            ssid = if (Build.VERSION.SDK_INT >= 33) {
                config.wifiSsid?.toString()
            } else {
                @Suppress("DEPRECATION")
                config.ssid
            }
        } else {
            @Suppress("DEPRECATION")
            val config = started.wifiConfiguration
            ssid = config?.SSID
            passphrase = config?.preSharedKey
        }
        val cleanSsid = ssid?.trim('"')?.takeIf { it.isNotEmpty() } ?: return null
        return mapOf(
            "status" to "ok",
            "ssid" to cleanSsid,
            "passphrase" to passphrase,
            "band" to band
        )
    }

    /** Actual AP state right now, for return-from-settings checks:
     *  an up ap/swlan interface with an IPv4 address. The system
     *  hotspot SSID is not reliably readable, so address is truth. */
    private fun detectHotspot(): Map<String, Any?> {
        val address = try {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .firstNotNullOfOrNull { iface ->
                    val name = iface.name.lowercase()
                    if (!name.contains("ap") && !name.contains("swlan")) null
                    else iface.inetAddresses.toList()
                        .firstOrNull { it is java.net.Inet4Address }
                        ?.hostAddress
                }
        } catch (_: Exception) { null }
        return mapOf("active" to (address != null), "address" to address)
    }

    private fun stopHotspot() {
        try {
            reservation?.close()
        } catch (_: Exception) {
            // Already stopped by the system.
        }
        reservation = null
        hotspotInfo = null
        if (boundNetwork == null) releaseWifiLock()
    }

    private fun connectHotspot(
        ssid: String,
        passphrase: String?,
        result: MethodChannel.Result
    ) {
        if (Build.VERSION.SDK_INT < 29) {
            // WifiNetworkSpecifier arrived in Android 10; older phones
            // join the hotspot manually from Wi-Fi settings.
            result.success(false)
            return
        }
        disconnectHotspot()
        connectReply = result
        val specifier = WifiNetworkSpecifier.Builder()
            .setSsid(ssid)
            .apply {
                if (!passphrase.isNullOrEmpty()) setWpa2Passphrase(passphrase)
            }
            .build()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(specifier)
            .build()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                boundNetwork = network
                acquireWifiLock()
                // Route this process over the hotspot: it has no
                // internet, so Android would otherwise keep sockets
                // on mobile data and the receiver stays unreachable.
                connectivity.bindProcessToNetwork(network)
                answerConnect(true)
            }

            override fun onUnavailable() {
                answerConnect(false)
            }

            override fun onLost(network: Network) {
                if (boundNetwork == network) {
                    boundNetwork = null
                    connectivity.bindProcessToNetwork(null)
                }
            }
        }
        networkCallback = callback
        try {
            // 45 s covers the system connect dialog plus association.
            connectivity.requestNetwork(request, callback, 45_000)
        } catch (_: Exception) {
            answerConnect(false)
        }
    }

    private fun answerConnect(ok: Boolean) {
        val reply = connectReply ?: return
        connectReply = null
        try {
            reply.success(ok)
        } catch (_: Exception) {
            // Engine detached while connecting.
        }
    }

    private fun disconnectHotspot() {
        networkCallback?.let {
            try {
                connectivity.unregisterNetworkCallback(it)
            } catch (_: Exception) {
                // Already unregistered after a timeout.
            }
        }
        networkCallback = null
        if (boundNetwork != null) {
            boundNetwork = null
            connectivity.bindProcessToNetwork(null)
        }
        if (reservation == null) releaseWifiLock()
    }

    fun dispose() {
        stopHotspot()
        disconnectHotspot()
        answerStart(mapOf("status" to "stopped"))
        answerConnect(false)
        permissionReply?.success(mapOf("status" to "denied"))
        permissionReply = null
    }

    private companion object {
        const val REQUEST_CODE = 992
    }
}

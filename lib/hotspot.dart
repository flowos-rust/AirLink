import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// A local-only hotspot the receiver created for this pairing. Its
/// credentials travel inside the pairing QR, so the sender joins the
/// network by itself after scanning.
class HotspotInfo {
  const HotspotInfo(this.ssid, this.passphrase, {this.band, this.address});
  final String ssid;
  final String? passphrase;

  /// Negotiated band as reported by Android ("5GHz", "2.4GHz"), when
  /// known. 2.4 GHz caps transfer speed far below 5 GHz, so the UI
  /// shows it instead of letting slowness look unexplained.
  final String? band;
  final String? address;
}

/// Outcome of a hotspot start attempt. [failure] is a stable code the
/// UI turns into an exact Arabic reason; a silent null hid every one
/// of these from the user before.
class HotspotResult {
  const HotspotResult({this.info, this.failure, this.reason});
  final HotspotInfo? info;
  final String? failure;
  final Object? reason;
  bool get ok => info != null;
}

/// Arabic explanation for a hotspot failure code, naming the exact
/// cause and the way out. Pure so it is unit-testable.
String hotspotFailureArabic(
  String? failure,
  Object? reason,
) => switch (failure) {
  'denied' =>
    'رفضت صلاحية الأجهزة القريبة، فما قدرت أنشئ نقطة اتصال. اضغط «إنشاء نقطة الاتصال» ووافق على الصلاحية.',
  'denied_permanent' =>
    'صلاحية الأجهزة القريبة مرفوضة نهائياً، وأندرويد ما عاد يظهر طلبها. فعّلها من إعدادات التطبيق ← الأذونات، أو شغّل نقطة الاتصال يدوياً.',
  'failed' => switch (reason) {
    1 =>
      'الجهاز رفض إنشاء النقطة: ما في قناة Wi-Fi متاحة (يمكن الواي فاي مشغول أو مطفي). جرّب تشغيل الواي فاي ثم إعادة المحاولة.',
    3 =>
      'الجهاز رفض إنشاء النقطة لأن وضع Wi-Fi الحالي غير متوافق. أطفئ نقطة اتصال النظام إذا شغالة وجرّب تاني.',
    4 =>
      'إنشاء نقطة الاتصال ممنوع على هاد الجهاز أو الشريحة. شغّلها يدوياً من الإعدادات أو وصّل الجهازين على نفس Wi-Fi.',
    _ =>
      'الجهاز رفض إنشاء نقطة الاتصال (سبب $reason). شغّلها يدوياً من الإعدادات أو وصّل الجهازين على نفس Wi-Fi.',
  },
  'exception' =>
    'الجهاز منع إنشاء نقطة الاتصال ($reason). شغّلها يدوياً من الإعدادات أو وصّل الجهازين على نفس Wi-Fi.',
  'unsupported' =>
    'هاد الجهاز أو النظام ما بيدعم إنشاء نقطة اتصال من التطبيق. شغّلها يدوياً أو وصّل الجهازين على نفس Wi-Fi.',
  'no_credentials' =>
    'النقطة اشتغلت بس الجهاز ما أعطى اسمها وكلمة سرها. جرّب تاني أو شغّلها يدوياً.',
  'busy' => 'إنشاء نقطة الاتصال جارٍ أصلاً، استنى شوي.',
  'timeout' =>
    'الجهاز ما رد على طلب إنشاء النقطة. جرّب تاني، أو شغّل نقطة الاتصال يدوياً من الإعدادات وارجع أكّد.',
  'unverified' =>
    'الجهاز قال إن النقطة اشتغلت بس ما ظهرت فعلياً، فما رح أقول جاهزة وهي مش شغالة. شغّلها يدوياً من الإعدادات وارجع أكّد.',
  'wifi_off' =>
    'الواي فاي مطفي، ونقطة الاتصال ما بتشتغل بدونه. شغّل الواي فاي وجرّب تاني.',
  'location_off' =>
    'الموقع مطفي، وأندرويد بيطلب تشغيله لإنشاء نقطة اتصال على هاد الجهاز. شغّله وجرّب تاني، أو شغّل النقطة يدوياً.',
  'stopped' =>
    'نقطة الاتصال وقفت قبل ما تجهز. جرّب تاني أو شغّلها يدوياً من الإعدادات.',
  _ =>
    'ما قدرت أنشئ نقطة اتصال. شغّلها يدوياً من الإعدادات أو وصّل الجهازين على نفس Wi-Fi، وبعدين امسح QR.',
};

/// Visible permission state for the Receive card, so an
/// already-granted permission is shown as granted instead of looking
/// like the app never asked. Pure so it is unit-testable.
String hotspotPermissionLabel(bool? granted, {required bool arabic}) =>
    switch ((granted, arabic)) {
      (true, true) => 'صلاحية نقطة الاتصال: ممنوحة ✓',
      (true, false) => 'Hotspot permission: granted ✓',
      (false, true) =>
        'صلاحية نقطة الاتصال: غير ممنوحة — أندرويد رح يطلبها عند الإنشاء',
      (false, false) =>
        'Hotspot permission: not granted — Android will ask when creating',
      (null, true) => 'صلاحية نقطة الاتصال: جارٍ التحقق…',
      (null, false) => 'Hotspot permission: checking…',
    };

/// The pairing QR exists only once a hotspot is actually on: either
/// the app-created local-only hotspot is ready (credentials ride in
/// the QR) or the user turned the system hotspot on manually and
/// confirmed it. No QR, and no silent same-Wi-Fi bypass, before that.
bool hotspotQrVisible({
  required bool appHotspotReady,
  required bool manualConfirmed,
}) => appHotspotReady || manualConfirmed;

/// Android local-only hotspot bridge (`HotspotBridge.kt`).
///
/// Receiver side: requests the runtime permission Android requires
/// (NEARBY_WIFI_DEVICES on Android 13+, fine location before that) and
/// starts `WifiManager.startLocalOnlyHotspot`, asking for the 5 GHz
/// band first. Sender side: joins the QR's network through
/// `WifiNetworkSpecifier`; Android shows its own one-time connect
/// dialog there and no app can bypass it.
abstract final class Hotspot {
  static const _channel = MethodChannel('app.airlink.airlink/hotspot');

  static bool get supported => Platform.isAndroid;

  /// Starts (or returns the already running) receiver hotspot, with
  /// the exact failure code when Android refuses.
  static Future<HotspotResult> start() async {
    if (!supported) return const HotspotResult(failure: 'unsupported');
    try {
      final result = await _channel
          .invokeMapMethod<String, Object?>('startHotspot')
          .timeout(const Duration(seconds: 45));
      final ssid = result?['ssid'] as String?;
      if (result?['status'] == 'ok' && ssid != null && ssid.isNotEmpty) {
        return HotspotResult(
          info: HotspotInfo(
            ssid,
            result?['passphrase'] as String?,
            band: result?['band'] as String?,
            address: result?['address'] as String?,
          ),
        );
      }
      return HotspotResult(
        failure: result?['status'] as String? ?? 'failed',
        reason: result?['reason'],
      );
    } on TimeoutException {
      return const HotspotResult(failure: 'timeout');
    } on PlatformException catch (e) {
      return HotspotResult(failure: 'exception', reason: e.code);
    } on MissingPluginException {
      return const HotspotResult(failure: 'unsupported');
    }
  }

  /// Whether Android already granted the hotspot runtime permission.
  /// Null when unknown (non-Android or bridge missing). The Receive
  /// card shows this explicitly: granted means no dialog will appear,
  /// not granted means pressing create must trigger Android's dialog.
  static Future<bool?> permissionGranted() async {
    if (!supported) return null;
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'permissionState',
      );
      return result?['granted'] as bool?;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Actual system-hotspot state (AP interface + address), used
  /// when returning from hotspot settings and before any manual
  /// confirmation. Null address means not actually on.
  static Future<String?> detectAddress() async {
    if (!supported) return null;
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'detectHotspot',
      );
      if (result?['active'] != true) return null;
      return result?['address'] as String?;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> stop() async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>('stopHotspot');
    } on PlatformException {
      // Already stopped by the system; nothing to recover.
    } on MissingPluginException {
      // Non-Android runner without the bridge.
    }
  }

  /// Joins the receiver hotspot and binds this process to it, so the
  /// transfer sockets route over the hotspot even though it has no
  /// internet. Android may show a system connect dialog; the user
  /// approving it is the only tap in the whole flow. False on
  /// refusal, timeout, or Android older than 10.
  static Future<bool> connect(HotspotInfo info) async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('connectHotspot', {
            'ssid': info.ssid,
            'passphrase': info.passphrase,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Negotiated Wi-Fi link facts (band frequency, link rate,
  /// signal) for the status line, so a weak association is visible
  /// instead of looking like an app bug. Null when unknown.
  static Future<String?> linkSummary() async {
    if (!supported) return null;
    try {
      final info = await _channel.invokeMapMethod<String, Object?>('linkInfo');
      final freq = (info?['frequencyMhz'] as num?)?.toInt() ?? 0;
      final speed = (info?['linkSpeedMbps'] as num?)?.toInt() ?? 0;
      final rssi = (info?['rssi'] as num?)?.toInt() ?? 0;
      if (freq <= 0 && speed <= 0) return null;
      final band = freq >= 5000 ? '5GHz' : (freq > 0 ? '2.4GHz' : '');
      return [
        if (band.isNotEmpty) band,
        if (speed > 0) '$speed Mbps',
        if (rssi < 0) '$rssi dBm',
      ].join(' · ');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Leaves the receiver hotspot and unbinds the process, returning
  /// the phone to its normal network.
  static Future<void> disconnect() async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>('disconnectHotspot');
    } on PlatformException {
      // Already unbound.
    } on MissingPluginException {
      // Non-Android runner without the bridge.
    }
  }
}

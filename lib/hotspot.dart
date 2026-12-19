import 'dart:io';

import 'package:flutter/services.dart';

/// A local-only hotspot the receiver created for this pairing. Its
/// credentials travel inside the pairing QR, so the sender joins the
/// network by itself after scanning.
class HotspotInfo {
  const HotspotInfo(this.ssid, this.passphrase, {this.band});
  final String ssid;
  final String? passphrase;

  /// Negotiated band as reported by Android ("5GHz", "2.4GHz"), when
  /// known. 2.4 GHz caps transfer speed far below 5 GHz, so the UI
  /// shows it instead of letting slowness look unexplained.
  final String? band;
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
  _ =>
    'ما قدرت أنشئ نقطة اتصال. شغّلها يدوياً من الإعدادات أو وصّل الجهازين على نفس Wi-Fi، وبعدين امسح QR.',
};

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
      final result = await _channel.invokeMapMethod<String, Object?>(
        'startHotspot',
      );
      final ssid = result?['ssid'] as String?;
      if (result?['status'] == 'ok' && ssid != null && ssid.isNotEmpty) {
        return HotspotResult(
          info: HotspotInfo(
            ssid,
            result?['passphrase'] as String?,
            band: result?['band'] as String?,
          ),
        );
      }
      return HotspotResult(
        failure: result?['status'] as String? ?? 'failed',
        reason: result?['reason'],
      );
    } on PlatformException catch (e) {
      return HotspotResult(failure: 'exception', reason: e.code);
    } on MissingPluginException {
      return const HotspotResult(failure: 'unsupported');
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

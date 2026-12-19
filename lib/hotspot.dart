import 'dart:io';

import 'package:flutter/services.dart';

/// A local-only hotspot the receiver created for this pairing. Its
/// credentials travel inside the pairing QR, so the sender joins the
/// network by itself after scanning.
class HotspotInfo {
  const HotspotInfo(this.ssid, this.passphrase);
  final String ssid;
  final String? passphrase;
}

/// Android local-only hotspot bridge (`HotspotBridge.kt`).
///
/// Receiver side: requests the runtime permission Android requires
/// (NEARBY_WIFI_DEVICES on Android 13+, fine location before that) and
/// starts `WifiManager.startLocalOnlyHotspot`. Sender side: joins the
/// QR's network through `WifiNetworkSpecifier`; Android shows its own
/// one-time connect dialog there and no app can bypass it. Every
/// failure returns null/false so the UI can fall back to a shared
/// Wi-Fi or a manually enabled hotspot with clear Arabic guidance.
abstract final class Hotspot {
  static const _channel = MethodChannel('app.airlink.airlink/hotspot');

  static bool get supported => Platform.isAndroid;

  /// Starts (or returns the already running) receiver hotspot.
  /// Null when the permission was denied, the OEM refused, or the
  /// platform has no local-only hotspot.
  static Future<HotspotInfo?> start() async {
    if (!supported) return null;
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'startHotspot',
      );
      final ssid = result?['ssid'] as String?;
      if (ssid == null || ssid.isEmpty) return null;
      return HotspotInfo(ssid, result?['passphrase'] as String?);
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

import 'dart:io';

import 'package:airlink_core/airlink_core.dart';
import 'package:flutter/services.dart';

/// Opening and sharing a received file with the operating system.
///
/// Android and iOS need native code (a `FileProvider` grant, a document
/// preview / share sheet), so they go through the
/// `app.airlink.airlink/files` method channel implemented in
/// `MainActivity.kt` and `AppDelegate.swift`. Desktop systems already ship
/// an opener, so no native runner code is needed there; they have no common
/// share sheet, hence [canShare].
///
/// Every method returns false instead of throwing: a file deleted outside
/// AirLink, no app for its type, or a missing handler are all ordinary
/// outcomes the UI reports in one line.
abstract final class FileActions {
  static const channel = MethodChannel('app.airlink.airlink/files');

  static bool get canShare => Platform.isAndroid || Platform.isIOS;

  /// Routes file hashing to Android's hardware-accelerated MessageDigest.
  /// Pure-Dart SHA-256 was the pre-transfer stall on large files; other
  /// platforms keep the portable implementation.
  static void installNativeHash() {
    if (!Platform.isAndroid) return;
    nativeHashFile = (path) async {
      try {
        return await channel.invokeMethod<String>('sha256', {'path': path});
      } on PlatformException {
        return null;
      } on MissingPluginException {
        return null;
      }
    };
  }

  static Future<bool> open(String path) async {
    if (!File(path).existsSync()) return false;
    if (canShare) return _invoke('open', path);
    if (Platform.isMacOS) return _run('open', [path]);
    if (Platform.isLinux) return _run('xdg-open', [path]);
    if (Platform.isWindows) {
      // No shell, so a file name containing quotes or '&' cannot become a
      // command. FileProtocolHandler opens the default association.
      return _run('rundll32', ['url.dll,FileProtocolHandler', path]);
    }
    return false;
  }

  /// Opens the system hotspot/tethering settings on Android. AirLink
  /// transfers over an existing local network; it does not create one,
  /// so when no Wi-Fi is shared the receiver enables its hotspot there
  /// and the sender joins it like any Wi-Fi network.
  static Future<bool> openHotspotSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await channel.invokeMethod<bool>('openHotspotSettings') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static bool get canOpenHotspotSettings => Platform.isAndroid;

  static Future<bool> share(String path) async =>
      canShare && File(path).existsSync() && await _invoke('share', path);

  /// Reveal a folder in the system file manager. Desktop only: Android and
  /// iOS keep the received folder inside the app sandbox, where no other
  /// file manager can browse it.
  static Future<bool> openFolder(String path) async {
    if (!Directory(path).existsSync()) return false;
    if (Platform.isMacOS) return _run('open', [path]);
    if (Platform.isLinux) return _run('xdg-open', [path]);
    if (Platform.isWindows) return _run('explorer.exe', [path]);
    return false;
  }

  static bool get canOpenFolder =>
      Platform.isMacOS || Platform.isLinux || Platform.isWindows;

  static Future<bool> _invoke(String method, String path) async {
    try {
      return await channel.invokeMethod<bool>(method, {'path': path}) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> _run(String executable, List<String> arguments) async {
    try {
      // Detached: the opener may stay alive as long as the opened app, and
      // explorer.exe exits non-zero even when it worked.
      await Process.start(
        executable,
        arguments,
        mode: ProcessStartMode.detached,
      );
      return true;
    } on ProcessException {
      return false;
    }
  }
}

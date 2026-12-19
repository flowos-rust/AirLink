import 'dart:async';
import 'dart:io';

import 'package:airlink_core/airlink_core.dart';
import 'package:flutter/services.dart';

/// Dart side of the Kotlin native data plane. Every failure is a
/// SocketException so the client's retry/resume logic treats it as
/// transient; 'native unsupported' makes it fall back to Dart
/// streams instead of retrying a missing engine.
abstract final class NativeTransfer {
  static const _channel = MethodChannel('app.airlink.airlink/native-transfer');

  static bool get supported => Platform.isAndroid;

  static Future<int?> registerOffer(
    String offerId,
    String dataPath,
    int size,
    int chunkSize,
    String token,
    int alreadyDone,
  ) async {
    if (!supported) return null;
    try {
      return await _channel.invokeMethod<int>('registerOffer', {
        'offerId': offerId,
        'path': dataPath,
        'size': size,
        'chunkSize': chunkSize,
        'token': token,
        'alreadyDone': alreadyDone,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<List<(int, int)>> landedRanges(String offerId) async {
    if (!supported) return const [];
    try {
      final rows =
          await _channel.invokeListMethod<dynamic>('landedRanges', {
            'offerId': offerId,
          }) ??
          const [];
      return [
        for (final row in rows)
          if (row is List && row.length == 2)
            ((row[0] as num).toInt(), (row[1] as num).toInt()),
      ];
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static Future<int> receivedBytes(String offerId) async {
    if (!supported) return 0;
    try {
      return await _channel.invokeMethod<int>('receivedBytes', {
            'offerId': offerId,
          }) ??
          0;
    } on PlatformException {
      return 0;
    } on MissingPluginException {
      return 0;
    }
  }

  static Future<void> send({
    required String host,
    required int port,
    required String token,
    required String offerId,
    required String filePath,
    required List<(int, int)> segments,
    required void Function(int sentBytes) onBytes,
  }) async {
    if (!supported) {
      throw const SocketException('native unsupported on this platform');
    }
    final poll = Timer.periodic(const Duration(milliseconds: 400), (_) async {
      try {
        final sent = await _channel.invokeMethod<int>('sendProgress', {
          'offerId': offerId,
        });
        if (sent != null) onBytes(sent);
      } on PlatformException {
        // Progress is advisory; the send result decides.
      }
    });
    try {
      await _channel.invokeMethod<void>('send', {
        'host': host,
        'port': port,
        'token': token,
        'offerId': offerId,
        'filePath': filePath,
        'segments': [
          for (final s in segments) [s.$1, s.$2],
        ],
      });
      onBytes(segments.fold<int>(0, (sum, s) => sum + (s.$2 - s.$1)));
    } on MissingPluginException {
      throw const SocketException('native unsupported: bridge missing');
    } on PlatformException catch (e) {
      throw SocketException(e.message ?? 'native send failed');
    } finally {
      poll.cancel();
    }
  }
}

/// Client constructor argument: null off Android keeps Dart streams.
NativeSend? get nativeSendHook => NativeTransfer.supported
    ? ({
        required host,
        required port,
        required token,
        required offerId,
        required filePath,
        required segments,
        required onBytes,
      }) => NativeTransfer.send(
        host: host,
        port: port,
        token: token,
        offerId: offerId,
        filePath: filePath,
        segments: segments,
        onBytes: onBytes,
      )
    : null;

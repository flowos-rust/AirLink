import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Firebase uses the Android SDK through this narrow bridge. File content,
/// names, peer addresses, pairing credentials and raw error messages are never
/// analytics parameters. Other platforms keep their offline implementation.
class AppServices extends ChangeNotifier {
  AppServices({bool? android}) : supported = android ?? Platform.isAndroid;
  static final instance = AppServices();
  static const channel = MethodChannel('app.airlink.airlink/services');
  final bool supported;
  bool ready = false, diagnostics = false, updates = false;
  bool notificationsAllowed = false, changing = false;
  String project = '';

  Future<void> initialize() async {
    if (!supported) return;
    try {
      _apply(
        await channel
            .invokeMapMethod<String, dynamic>('getState')
            .timeout(const Duration(seconds: 3)),
      );
    } catch (_) {
      /* An optional cloud service must not prevent offline transfers. */
    }
  }

  void _apply(Map<String, dynamic>? value) {
    if (value == null) return;
    ready = value['ready'] == true;
    diagnostics = value['diagnostics'] == true;
    updates = value['updates'] == true;
    notificationsAllowed = value['notificationsAllowed'] == true;
    project = value['project'] as String? ?? '';
    notifyListeners();
  }

  Future<void> setDiagnostics(bool value) => _change('setDiagnostics', value);
  Future<void> setUpdates(bool value) => _change('setUpdates', value);
  Future<void> _change(String method, bool value) async {
    if (!supported || changing) return;
    changing = true;
    notifyListeners();
    try {
      _apply(
        await channel.invokeMapMethod<String, dynamic>(method, {
          'enabled': value,
        }),
      );
    } finally {
      changing = false;
      notifyListeners();
    }
  }

  static String sizeBucket(int bytes) => bytes < 10 * 1024 * 1024
      ? 'small'
      : bytes < 1024 * 1024 * 1024
      ? 'medium'
      : 'large';
  Future<void> event(
    String name, [
    Map<String, Object> parameters = const {},
  ]) async {
    if (!supported || !ready || !diagnostics) return;
    // Deliberate allowlist on both sides of the channel. No free-form values.
    const events = {
      'screen_view',
      'transfer_started',
      'transfer_completed',
      'transfer_paused',
      'pairing_completed',
      'media_selected',
    };
    // Values are allowlisted per key, not merely per event: a valid value
    // for one field (or an integer smuggled into a string field) is dropped
    // from every other field. file_count is the only numeric field and is
    // bounded, so it cannot carry an address or other encoded identifier.
    const stringValues = <String, Set<String>>{
      'screen_name': {'home', 'send', 'receive', 'activity', 'settings'},
      'direction': {'upload', 'download'},
      'byte_bucket': {'small', 'medium', 'large'},
      'language': {'en', 'ar'},
      'source': {'photos', 'videos', 'music', 'files'},
    };
    if (!events.contains(name)) return;
    final safe = <String, Object>{};
    for (final entry in parameters.entries) {
      final value = entry.value;
      if (entry.key == 'file_count') {
        if (value is int && value >= 0 && value <= 100000) {
          safe[entry.key] = value;
        }
      } else if (value is String &&
          (stringValues[entry.key]?.contains(value) ?? false)) {
        safe[entry.key] = value;
      }
    }
    try {
      await channel.invokeMethod<void>('logEvent', {
        'name': name,
        'parameters': safe,
      });
    } catch (_) {
      /* Telemetry never changes a transfer's result. */
    }
  }

  Future<void> recordError(Object error, StackTrace stack) async {
    if (!supported || !ready || !diagnostics) return;
    // Error.toString() may contain a user's file path. Send the type only,
    // plus stack frames rebuilt from a frame number, a symbol and, at most,
    // a package:/dart: source location. Message lines, file: URIs, absolute
    // paths and anything else on a frame line never cross the channel.
    final frame = RegExp(
      r'^\s*(#\d+)\s+(\S+)(?:\s+\(((?:package|dart):[^)\s]+)\))?',
    );
    final frames = <String>[];
    for (final line in stack.toString().split('\n')) {
      final match = frame.firstMatch(line);
      if (match == null) continue;
      var symbol = match.group(2)!;
      if (symbol.contains('/') || symbol.contains('\\')) {
        symbol = '<redacted>';
      }
      final location = match.group(3);
      frames.add(
        location == null
            ? '${match.group(1)} $symbol'
            : '${match.group(1)} $symbol ($location)',
      );
      if (frames.length == 35) break;
    }
    try {
      await channel.invokeMethod<void>('recordError', {
        'kind': error.runtimeType.toString(),
        'stack': frames.join('\n'),
      });
    } catch (_) {}
  }
}

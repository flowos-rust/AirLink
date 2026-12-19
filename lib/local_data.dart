/// Persistent local settings and transfer history.
///
/// Both are plain JSON in the application-support directory. Parsing is
/// deliberately tolerant: older builds wrote only `language` in
/// settings.json and only name/direction/path/time in history.json, and a
/// damaged entry must never stop the app from starting or hide the rest.
library;

import 'package:airlink_core/airlink_core.dart';

const gib = 1024 * 1024 * 1024;

class AirLinkSettings {
  const AirLinkSettings({
    this.arabic = false,
    this.receiveQuotaBytes = defaultReceiveQuotaBytes,
  });

  final bool arabic;

  /// The one receive allowance: the core `TransferStore` quota, whose
  /// default, bounds and `receiveQuotaChoicesBytes` live in airlink_core.
  /// The store reserves twice an unfinished file's size (chunks plus the
  /// verification copy) against it, and the controller applies a change to
  /// the running store immediately.
  final int receiveQuotaBytes;

  AirLinkSettings copyWith({bool? arabic, int? receiveQuotaBytes}) =>
      AirLinkSettings(
        arabic: arabic ?? this.arabic,
        receiveQuotaBytes: receiveQuotaBytes ?? this.receiveQuotaBytes,
      );

  Map<String, dynamic> toJson() => {
    'language': arabic ? 'ar' : 'en',
    'receiveQuotaBytes': receiveQuotaBytes,
  };

  static AirLinkSettings fromJson(Object? json) {
    if (json is! Map) return const AirLinkSettings();
    // `receiveLimitBytes` was a short-lived duplicate name for this same
    // quota; read it once, then the single writer stores the core name.
    final quota = json['receiveQuotaBytes'] ?? json['receiveLimitBytes'];
    return AirLinkSettings(
      arabic: json['language'] == 'ar',
      receiveQuotaBytes: quota is int && quota > 0
          ? clampReceiveQuotaBytes(quota)
          : defaultReceiveQuotaBytes,
    );
  }
}

class TransferHistoryEntry {
  const TransferHistoryEntry({
    required this.name,
    required this.direction,
    required this.path,
    required this.time,
    this.size,
    this.peer,
  });

  static const maxEntries = 200;

  final String name;

  /// 'received' or 'sent'.
  final String direction;
  final String path;
  final DateTime time;

  /// Absent in entries written by older builds.
  final int? size;

  /// Display name of the other device, when it was known.
  final String? peer;

  bool get received => direction == 'received';

  Map<String, dynamic> toJson() => {
    'name': name,
    'direction': direction,
    'path': path,
    'time': time.toIso8601String(),
    if (size != null) 'size': size,
    if (peer != null && peer!.isNotEmpty) 'peer': peer,
  };

  static TransferHistoryEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    final direction = json['direction'];
    final path = json['path'];
    final time = json['time'];
    if (name is! String ||
        name.isEmpty ||
        path is! String ||
        path.isEmpty ||
        (direction != 'received' && direction != 'sent') ||
        time is! String) {
      return null;
    }
    final parsed = DateTime.tryParse(time);
    if (parsed == null) return null;
    final size = json['size'];
    final peer = json['peer'];
    return TransferHistoryEntry(
      name: name,
      direction: direction as String,
      path: path,
      time: parsed,
      size: size is int && size >= 0 ? size : null,
      peer: peer is String && peer.isNotEmpty ? peer : null,
    );
  }

  /// Newest first, invalid entries dropped, capped at [maxEntries].
  static List<TransferHistoryEntry> parseList(Object? json) {
    if (json is! List) return [];
    final entries =
        json.map(fromJson).whereType<TransferHistoryEntry>().toList()
          ..sort((a, b) => b.time.compareTo(a.time));
    return entries.take(maxEntries).toList();
  }
}

/// A file currently present in the received-files folder.
class ReceivedFile {
  const ReceivedFile({
    required this.path,
    required this.relativePath,
    required this.size,
    required this.modified,
  });

  final String path;

  /// Path below the received folder, '/'-separated, so files that arrived
  /// inside a folder keep showing where they landed.
  final String relativePath;
  final int size;
  final DateTime modified;
}

/// `2026-12-12 17:46` in local time. No date-formatting dependency, and the
/// same digits in both languages so a path/time line stays scannable.
String formatHistoryTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

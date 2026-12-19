import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';

/// Chunk size for new offers. 8 MiB quarters the per-chunk HTTP/TLS
/// request count of the old 2 MiB chunks; each offer carries its own
/// size on the wire so partials started by older builds (2 MiB) resume
/// with their original chunking instead of corrupting offsets.
const chunkSize = 8 * 1024 * 1024;
const legacyChunkSize = 2 * 1024 * 1024;
const maxFileSize = 1024 * 1024 * 1024 * 1024; // 1 TiB; disk quota applies too.
String randomToken([int bytes = 32]) => base64Url
    .encode(List<int>.generate(bytes, (_) => Random.secure().nextInt(256)))
    .replaceAll('=', '');

/// Explicit offer id for a file whose digest is still being computed,
/// so its chunks are addressable before hashing finishes.
String randomOfferId() => sha256.convert(utf8.encode(randomToken())).toString();

String safeRelativePath(String input) {
  final parts = input.replaceAll('\\', '/').split('/');
  if (input.isEmpty ||
      input.length > 1024 ||
      parts.first.toLowerCase() == '.airlink-partials' ||
      parts.length > 24 ||
      parts.any(
        (p) =>
            p.isEmpty ||
            p == '.' ||
            p == '..' ||
            p.endsWith('.') ||
            p.endsWith(' ') ||
            RegExp(r'[<>:"|?*\x00-\x1f]').hasMatch(p) ||
            RegExp(
              r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
              caseSensitive: false,
            ).hasMatch(p),
      )) {
    throw const FormatException('Unsafe file or folder name');
  }
  return parts.join('/');
}

class FileOffer {
  /// [digest] may be empty while the sender is still hashing: transfer
  /// starts on scan instead of waiting for a full-file hash, the digest
  /// is computed in parallel and delivered before finish, and the
  /// receiver verifies it exactly as before. A pending-digest offer
  /// carries an explicit random [id] so its chunks stay addressable;
  /// once the digest is known before sending, [withDigest] can switch
  /// back to the content-addressed id that resume reuses.
  FileOffer({
    required this.name,
    required this.size,
    required this.digest,
    String? id,
    this.chunkSizeBytes = chunkSize,
  }) : _id = id {
    _validate(name, size, digest, id, explicitId: false);
  }

  /// Internal: an offer whose random id was already on the wire when
  /// its digest landed. External data (wire, stored queues) goes
  /// through the strict constructor, where a known digest must carry
  /// its content-addressed id, so tampered metadata is rejected.
  FileOffer._trusted({
    required this.name,
    required this.size,
    required this.digest,
    required String? id,
    this.chunkSizeBytes = chunkSize,
  }) : _id = id {
    _validate(name, size, digest, id, explicitId: true);
  }

  static void _validate(
    String name,
    int size,
    String digest,
    String? id, {
    required bool explicitId,
  }) {
    safeRelativePath(name);
    final derived = sha256
        .convert(utf8.encode('$name\n$size\n$digest'))
        .toString();
    if (size < 0 ||
        size > maxFileSize ||
        (digest.isNotEmpty && !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) ||
        (id != null && !RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) ||
        (digest.isEmpty && id == null) ||
        (!explicitId && digest.isNotEmpty && id != null && id != derived)) {
      throw const FormatException('Invalid file metadata');
    }
  }

  final String name;
  final int size;
  final String digest;
  final String? _id;

  /// Bytes per chunk for this offer; carried on the wire and in the
  /// stored manifest so resume always uses the original chunking.
  final int chunkSizeBytes;
  bool get digestKnown => digest.isNotEmpty;
  String get id =>
      _id ?? sha256.convert(utf8.encode('$name\n$size\n$digest')).toString();

  /// Same offer with the digest filled in. Keeps the explicit id (the
  /// transfer may already be running under it) unless
  /// [contentAddressed] is set, which is only safe before any chunk
  /// moved under the random id.
  FileOffer withDigest(String value, {bool contentAddressed = false}) =>
      contentAddressed
      ? FileOffer(
          name: name,
          size: size,
          digest: value,
          chunkSizeBytes: chunkSizeBytes,
        )
      : FileOffer._trusted(
          name: name,
          size: size,
          digest: value,
          id: _id,
          chunkSizeBytes: chunkSizeBytes,
        );
  int get chunks => (size / chunkSizeBytes).ceil();
  int lengthOf(int index) {
    if (index < 0 || index >= chunks) {
      throw RangeError('Invalid chunk index');
    }
    return min(chunkSizeBytes, size - index * chunkSizeBytes);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'size': size,
    'sha256': digest,
    'chunkSize': chunkSizeBytes,
  };
  factory FileOffer.fromJson(Map<String, dynamic> j) => FileOffer(
    name: j['name'] as String,
    size: j['size'] as int,
    digest: j['sha256'] as String? ?? '',
    // Preserve an explicit (pending-digest) id across the wire and in
    // stored resume queues; content-addressed ids recompute identically.
    id: j['id'] as String?,
    // Offers from older builds carry their 2 MiB chunking; anything
    // implausible falls back to it rather than trusting the wire.
    chunkSizeBytes: switch (j['chunkSize']) {
      final int v when v >= 256 * 1024 && v <= 64 * 1024 * 1024 => v,
      _ => legacyChunkSize,
    },
  );

  /// Receiver-side partial metadata: the digest may have landed
  /// under the random id after chunks moved, which the strict
  /// constructor rejects for external data. Only the local store
  /// reads its own manifests this way.
  factory FileOffer.fromStoredJson(Map<String, dynamic> j) {
    try {
      return FileOffer.fromJson(j);
    } on FormatException {
      final digest = j['sha256'] as String? ?? '';
      final pending = FileOffer(
        name: j['name'] as String,
        size: j['size'] as int,
        digest: '',
        id: j['id'] as String?,
        chunkSizeBytes: switch (j['chunkSize']) {
          final int v when v >= 256 * 1024 && v <= 64 * 1024 * 1024 => v,
          _ => legacyChunkSize,
        },
      );
      return digest.isEmpty ? pending : pending.withDigest(digest);
    }
  }
}

class TransferProgress {
  const TransferProgress(
    this.name,
    this.done,
    this.total,
    this.bytesPerSecond,
    this.workers,
  );
  final String name;
  final int done, total, workers;
  final double bytesPerSecond;
  double get fraction => total == 0 ? 1 : (done / total).clamp(0, 1);
  Duration? get remaining => bytesPerSecond <= 0
      ? null
      : Duration(seconds: ((total - done) / bytesPerSecond).ceil());
}

/// Additive increase / multiplicative decrease, capped to bound RAM and sockets.
class AdaptiveWindow {
  // Start at the global chunk budget: with 8 MiB chunks the ramp-up
  // sampling only wasted the first seconds at half speed. Failures
  // still halve the window at once.
  int workers = 4;
  double _previous = 0;
  void sample(double bytesPerSecond, {bool failed = false}) {
    if (failed) {
      workers = max(1, workers ~/ 2);
    } else if (_previous == 0 || bytesPerSecond > _previous * 1.08) {
      workers = min(4, workers + 1);
    } else if (bytesPerSecond < _previous * .65) {
      workers = max(1, workers - 1);
    }
    _previous = bytesPerSecond;
  }
}

class TransferCancelled implements Exception {
  @override
  String toString() =>
      'Transfer paused. Partial chunks are saved; retry to resume.';
}

enum IncomingFileStatus { waiting, receiving, verifying, complete, failed }

enum IncomingBatchStatus { receiving, paused, cancelled, complete }

class IncomingFileProgress {
  const IncomingFileProgress(this.offer, this.done, this.status);
  final FileOffer offer;
  final int done;
  final IncomingFileStatus status;
  double get fraction => offer.size == 0
      ? (status == IncomingFileStatus.complete ? 1 : 0)
      : (done / offer.size).clamp(0.0, 1.0).toDouble();
}

class IncomingTransfer {
  IncomingTransfer({
    required this.sender,
    required this.address,
    required this.files,
    required this.knownQueue,
    required this.status,
    required this.bytesPerSecond,
    required this.updatedAt,
    this.id = '',
  });

  /// Local identifier of this announced batch, stable for its whole life
  /// so its persisted resume queue can be updated instead of duplicated.
  /// Random, never sent to the peer, and not a credential. Empty only for
  /// values constructed without a server, such as previews and tests.
  final String id;
  final String sender, address;
  final List<IncomingFileProgress> files;
  final bool knownQueue;
  final IncomingBatchStatus status;
  final double bytesPerSecond;
  final DateTime updatedAt;
  int get total => files.fold(0, (sum, f) => sum + f.offer.size);
  int get done => files.fold(0, (sum, f) => sum + f.done);
  int get completed =>
      files.where((f) => f.status == IncomingFileStatus.complete).length;
  double get fraction => total == 0
      ? (files.isNotEmpty && completed == files.length ? 1 : 0)
      : (done / total).clamp(0.0, 1.0).toDouble();
  Duration? get remaining =>
      status != IncomingBatchStatus.receiving ||
          !knownQueue ||
          bytesPerSecond <= 0 ||
          total <= done ||
          DateTime.now().difference(updatedAt) > const Duration(seconds: 5)
      ? null
      : Duration(seconds: ((total - done) / bytesPerSecond).ceil());
}

/// Rolling-window speed meter over aggregate bytes. The old display
/// divided one file's bytes by time since its offer (including join
/// and setup) and overwrote the batch speed per file, so three files
/// at ~450 KB/s each displayed as one file's 256 KB/s while the
/// status bar showed ~1.4 MB/s. This meters total bytes over the
/// last few seconds only.
class SpeedMeter {
  SpeedMeter({this.window = const Duration(seconds: 3)});
  final Duration window;
  final List<(DateTime, int)> _samples = [];
  double add(int totalBytes, [DateTime? now]) {
    final at = now ?? DateTime.now();
    if (_samples.isEmpty || totalBytes != _samples.last.$2) {
      _samples.add((at, totalBytes));
    }
    _samples.removeWhere((e) => at.difference(e.$1) > window);
    if (_samples.length < 2) return 0;
    final first = _samples.first;
    final seconds = at.difference(first.$1).inMicroseconds / 1000000;
    if (seconds < 0.25) return 0;
    final delta = totalBytes - first.$2;
    return delta <= 0 ? 0 : delta / seconds;
  }

  void reset() => _samples.clear();
}

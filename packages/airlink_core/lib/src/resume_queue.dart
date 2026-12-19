/// Persisted descriptions of transfers that did not finish, so a queue
/// survives the OS killing the app instead of living only in memory.
///
/// Security contract, deliberately narrow:
///
/// * Only queue metadata is stored: file offers (name, size, SHA-256), the
///   local source path of an outgoing file, a display name, and the peer's
///   public TLS certificate fingerprint. The fingerprint is the pin that was
///   shown in the receiver QR; it is not a credential.
/// * QR secrets, browser codes, session tokens and download tickets are
///   never written here, expired or not. There is no field for them.
/// * A stored queue therefore cannot resume anything by itself. Resuming
///   always goes through a fresh pairing, which means a new QR or code,
///   explicit approval on the receiver, and the same TLS pin check as a
///   first transfer. Nothing in this file opens a socket.
/// * Partial chunks stay where they already were, in the transfer store
///   manifests; this file only remembers which files were still owed.
///   Cancelling or expiring a queue removes metadata only and never
///   deletes chunks or received files.
library;

import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'model.dart';

/// What a stored queue needs in order to move again.
enum ResumeQueueKind {
  /// Files this device was sending. Resumable after re-pairing with the
  /// same receiver fingerprint.
  outgoing,

  /// Files this device was pulling from a peer. Resumable after re-pairing,
  /// provided the peer still shares them.
  download,

  /// A queue another device announced to this receiver. Passive: this
  /// device cannot pull it, it only remembers it so the sender can re-pair
  /// and re-announce, at which point saved chunks are reused.
  incoming,
}

enum ResumeItemState { pending, complete }

/// How long an untouched queue is remembered. Activity extends it; expiry
/// drops the metadata only, never the partial chunks.
const defaultResumeQueueTtl = Duration(days: 30);

class ResumeQueueItem {
  ResumeQueueItem({
    required this.offer,
    this.sourcePath,
    this.sourceModifiedAt,
    this.state = ResumeItemState.pending,
  }) {
    final path = sourcePath;
    if (path != null &&
        (path.isEmpty || path.length > 4096 || path.contains('\u0000'))) {
      throw const FormatException('Invalid resume source path');
    }
    if (path == null && sourceModifiedAt != null) {
      throw const FormatException('Resume source time without a source');
    }
  }

  final FileOffer offer;

  /// Local path of the file being sent. Only outgoing items have one.
  final String? sourcePath;

  /// Source modification time when the queue was stored. On resume, an
  /// unchanged size and time skip re-hashing; anything else must hash to
  /// [FileOffer.digest] again before a byte is sent.
  final DateTime? sourceModifiedAt;
  final ResumeItemState state;

  bool get isComplete => state == ResumeItemState.complete;

  ResumeQueueItem copyWith({ResumeItemState? state}) => ResumeQueueItem(
    offer: offer,
    sourcePath: sourcePath,
    sourceModifiedAt: sourceModifiedAt,
    state: state ?? this.state,
  );

  Map<String, dynamic> toJson() => {
    'offer': offer.toJson(),
    'state': state.name,
    if (sourcePath != null) 'sourcePath': sourcePath,
    if (sourceModifiedAt != null)
      'sourceModifiedAt': sourceModifiedAt!.toUtc().toIso8601String(),
  };

  factory ResumeQueueItem.fromJson(Map<String, dynamic> json) {
    final raw = json['offer'] as Map<String, dynamic>;
    final offer = FileOffer.fromJson(raw);
    // FileOffer already validates name, size and digest. The derived id and
    // the chunk size must also match, so edited metadata cannot point a
    // queue at different chunks than the ones on disk.
    if (raw['id'] != offer.id || raw['chunkSize'] != offer.chunkSizeBytes) {
      throw const FormatException('Resume offer does not match its id');
    }
    final modified = json['sourceModifiedAt'];
    return ResumeQueueItem(
      offer: offer,
      sourcePath: json['sourcePath'] as String?,
      sourceModifiedAt: modified == null
          ? null
          : DateTime.parse(modified as String),
      state: ResumeItemState.values.byName(json['state'] as String),
    );
  }
}

class ResumeQueue {
  ResumeQueue({
    required this.id,
    required this.kind,
    required List<ResumeQueueItem> items,
    required this.createdAt,
    required this.updatedAt,
    required this.expiresAt,
    String? peerName,
    this.peerFingerprint,
  }) : items = List.unmodifiable(items),
       peerName = _cleanPeerName(peerName) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) {
      throw const FormatException('Invalid resume queue id');
    }
    if (items.isEmpty || items.length > 50000) {
      throw const FormatException('Invalid resume queue length');
    }
    final pin = peerFingerprint;
    if (pin != null && !RegExp(r'^[a-f0-9]{64}$').hasMatch(pin)) {
      throw const FormatException('Invalid resume peer fingerprint');
    }
    final seen = <String>{};
    for (final item in items) {
      if (!seen.add(item.offer.id)) {
        throw const FormatException('Duplicate file in resume queue');
      }
      // A source path is meaningful only for files this device sends.
      // Refusing it elsewhere keeps a peer-supplied queue from naming
      // local paths.
      if ((kind == ResumeQueueKind.outgoing) != (item.sourcePath != null)) {
        throw const FormatException('Resume source path does not fit queue');
      }
    }
  }

  factory ResumeQueue.create({
    required ResumeQueueKind kind,
    required List<ResumeQueueItem> items,
    String? id,
    String? peerName,
    String? peerFingerprint,
    DateTime? now,
    Duration ttl = defaultResumeQueueTtl,
  }) {
    final at = now ?? DateTime.now();
    return ResumeQueue(
      id: id ?? randomToken(16),
      kind: kind,
      items: items,
      createdAt: at,
      updatedAt: at,
      expiresAt: at.add(ttl),
      peerName: peerName,
      peerFingerprint: peerFingerprint,
    );
  }

  final String id;
  final ResumeQueueKind kind;
  final List<ResumeQueueItem> items;
  final DateTime createdAt, updatedAt, expiresAt;

  /// Display name only, cleaned of control characters and bounded. For an
  /// incoming queue from an older client this may be its local address,
  /// because that is all the peer announced. Never used for trust.
  final String? peerName;

  /// Public TLS certificate SHA-256 of the peer, when this device paired
  /// with it. Null for incoming queues: a receiver does not authenticate
  /// the sender's certificate, so it must not invent an identity for it.
  final String? peerFingerprint;

  List<ResumeQueueItem> get pendingItems =>
      List.unmodifiable(items.where((item) => !item.isComplete));
  bool get isComplete => items.every((item) => item.isComplete);
  int get completedCount => items.where((item) => item.isComplete).length;
  int get totalBytes => items.fold(0, (sum, item) => sum + item.offer.size);
  int get pendingBytes => items
      .where((item) => !item.isComplete)
      .fold(0, (sum, item) => sum + item.offer.size);

  ResumeQueue copyWith({
    List<ResumeQueueItem>? items,
    DateTime? updatedAt,
    DateTime? expiresAt,
  }) => ResumeQueue(
    id: id,
    kind: kind,
    items: items ?? this.items,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    expiresAt: expiresAt ?? this.expiresAt,
    peerName: peerName,
    peerFingerprint: peerFingerprint,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (peerName != null) 'peerName': peerName,
    if (peerFingerprint != null) 'peerFingerprint': peerFingerprint,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    'items': items.map((item) => item.toJson()).toList(),
  };

  factory ResumeQueue.fromJson(Map<String, dynamic> json) => ResumeQueue(
    id: json['id'] as String,
    kind: ResumeQueueKind.values.byName(json['kind'] as String),
    peerName: json['peerName'] as String?,
    peerFingerprint: json['peerFingerprint'] as String?,
    createdAt: DateTime.parse(json['createdAt'] as String),
    updatedAt: DateTime.parse(json['updatedAt'] as String),
    expiresAt: DateTime.parse(json['expiresAt'] as String),
    items: (json['items'] as List)
        .map((row) => ResumeQueueItem.fromJson(row as Map<String, dynamic>))
        .toList(),
  );

  static String? _cleanPeerName(String? value) {
    if (value == null) return null;
    final cleaned = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
    if (cleaned.isEmpty) return null;
    return cleaned.length <= 128 ? cleaned : cleaned.substring(0, 128);
  }
}

/// One checksummed JSON file in application-private storage.
///
/// Writes go to a temporary file, are flushed, then renamed over the old
/// file, so a kill mid-write leaves either the old or the new queue list,
/// not half of one. A file that fails its checksum, version or size bound
/// is quarantined beside the original as `.corrupt` and the store starts
/// empty; a single semantically invalid queue is skipped without losing
/// the others. Mutations are serialized within this process; the app owns
/// one store, and no cross-process locking is claimed.
class ResumeQueueStore {
  ResumeQueueStore(
    this.file, {
    this.ttl = defaultResumeQueueTtl,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const int maxQueues = 64;
  static const int maxFileBytes = 64 * 1024 * 1024;

  final File file;
  final Duration ttl;
  final DateTime Function() _clock;
  List<ResumeQueue> _queues = [];
  bool _loaded = false;
  Future<void> _tail = Future<void>.value();

  /// Queues known in memory. Call [load] once at start-up first.
  List<ResumeQueue> get queues => List.unmodifiable(_queues);

  ResumeQueue? byId(String id) {
    for (final queue in _queues) {
      if (queue.id == id) return queue;
    }
    return null;
  }

  /// The stored queue for exactly these files and peer, if there is one.
  /// Re-sending an interrupted selection reuses its record, including the
  /// files already marked complete, instead of starting a duplicate.
  ResumeQueue? matching({
    required ResumeQueueKind kind,
    required Iterable<String> offerIds,
    String? peerFingerprint,
  }) {
    final ids = offerIds.toSet();
    for (final queue in _queues) {
      if (queue.kind == kind &&
          queue.peerFingerprint == peerFingerprint &&
          _sameIds(queue, ids)) {
        return queue;
      }
    }
    return null;
  }

  static bool _sameIds(ResumeQueue queue, Set<String> ids) =>
      queue.items.length == ids.length &&
      queue.items.every((item) => ids.contains(item.offer.id));

  Future<T> _serialized<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// Reads the file again, dropping expired, finished and invalid queues.
  Future<List<ResumeQueue>> load() => _serialized(() async {
    await _loadLocked();
    return queues;
  });

  Future<void> _ensureLoaded() async {
    if (!_loaded) await _loadLocked();
  }

  Future<void> _loadLocked() async {
    _loaded = true;
    _queues = [];
    if (!await file.exists()) return;
    try {
      if (await file.length() > maxFileBytes) {
        throw const FormatException('Resume queue file too large');
      }
      final envelope =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (envelope['version'] != 1) {
        throw const FormatException('Unsupported resume queue version');
      }
      final payload = envelope['payload'] as String;
      if (sha256.convert(utf8.encode(payload)).toString() !=
          envelope['sha256']) {
        throw const FormatException('Resume queue checksum mismatch');
      }
      final rows =
          (jsonDecode(payload) as Map<String, dynamic>)['queues'] as List;
      if (rows.length > maxQueues) {
        throw const FormatException('Too many resume queues');
      }
      final now = _clock();
      final loaded = <ResumeQueue>[];
      final seen = <String>{};
      for (final row in rows) {
        try {
          final queue = ResumeQueue.fromJson(row as Map<String, dynamic>);
          if (queue.expiresAt.isAfter(now) &&
              !queue.isComplete &&
              seen.add(queue.id)) {
            loaded.add(queue);
          }
        } catch (_) {
          /* One invalid queue must not lose the rest. */
        }
      }
      _queues = loaded;
      if (loaded.length != rows.length) {
        // Do not leave expired or invalid metadata on disk. A failed
        // rewrite is not fatal: the next mutation writes the same list.
        try {
          await _saveLocked();
        } catch (_) {}
      }
    } catch (_) {
      _queues = [];
      await _quarantine();
    }
  }

  Future<void> _quarantine() async {
    try {
      var target = File('${file.path}.corrupt');
      if (await target.exists()) {
        target = File(
          '${file.path}.corrupt-${_clock().millisecondsSinceEpoch}',
        );
      }
      await file.rename(target.path);
    } catch (_) {
      /* Unreadable metadata is ignored either way; chunks are untouched. */
    }
  }

  Future<void> _saveLocked() async {
    await file.parent.create(recursive: true);
    final payload = jsonEncode({
      'queues': _queues.map((queue) => queue.toJson()).toList(),
    });
    final temporary = File('${file.path}.${randomToken(6)}.tmp');
    try {
      await temporary.writeAsString(
        jsonEncode({
          'version': 1,
          'sha256': sha256.convert(utf8.encode(payload)).toString(),
          'payload': payload,
        }),
        flush: true,
      );
      try {
        await temporary.rename(file.path);
      } on FileSystemException {
        // Some platforms refuse to rename over an existing file.
        if (await file.exists()) await file.delete();
        await temporary.rename(file.path);
      }
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  bool _pruneExpiredLocked() {
    final before = _queues.length;
    final now = _clock();
    _queues.removeWhere((queue) => !queue.expiresAt.isAfter(now));
    return _queues.length != before;
  }

  /// Drops queues whose [ResumeQueue.expiresAt] has passed. Metadata only.
  Future<List<ResumeQueue>> pruneExpired() => _serialized(() async {
    await _ensureLoaded();
    if (_pruneExpiredLocked()) await _saveLocked();
    return queues;
  });

  /// Stores [queue], refreshing its update and expiry times from this
  /// store's clock and [ttl]. A queue for the same kind, peer fingerprint
  /// and exact file set is replaced, so a sender re-announcing an incoming
  /// queue after a restart does not leave a stale twin behind. A finished
  /// queue is removed rather than stored. Beyond [maxQueues] the least
  /// recently updated queue is forgotten.
  Future<ResumeQueue> upsert(ResumeQueue queue) => _serialized(() async {
    await _ensureLoaded();
    _pruneExpiredLocked();
    final now = _clock();
    final stored = queue.copyWith(updatedAt: now, expiresAt: now.add(ttl));
    final ids = stored.items.map((item) => item.offer.id).toSet();
    _queues.removeWhere(
      (other) =>
          other.id == stored.id ||
          (other.kind == stored.kind &&
              other.peerFingerprint == stored.peerFingerprint &&
              _sameIds(other, ids)),
    );
    if (!stored.isComplete) _queues.add(stored);
    while (_queues.length > maxQueues) {
      var oldest = 0;
      for (var i = 1; i < _queues.length; i++) {
        if (_queues[i].updatedAt.isBefore(_queues[oldest].updatedAt)) {
          oldest = i;
        }
      }
      _queues.removeAt(oldest);
    }
    await _saveLocked();
    return stored;
  });

  /// Marks one file verified-complete and persists it before returning, so
  /// a kill cannot make the app send it again. Returns the queue, or null
  /// when it is finished and removed, or was not stored at all. Marking a
  /// cancelled queue is a no-op and never resurrects it.
  Future<ResumeQueue?> markItemComplete(String queueId, String offerId) =>
      _serialized(() async {
        await _ensureLoaded();
        final index = _queues.indexWhere((queue) => queue.id == queueId);
        if (index < 0) return null;
        final queue = _queues[index];
        if (!queue.items.any((item) => item.offer.id == offerId)) {
          return queue;
        }
        final now = _clock();
        final updated = queue.copyWith(
          items: [
            for (final item in queue.items)
              item.offer.id == offerId
                  ? item.copyWith(state: ResumeItemState.complete)
                  : item,
          ],
          updatedAt: now,
          expiresAt: now.add(ttl),
        );
        if (updated.isComplete) {
          _queues.removeAt(index);
        } else {
          _queues[index] = updated;
        }
        await _saveLocked();
        return updated.isComplete ? null : updated;
      });

  /// Forgets a queue. Partial chunks and received files are retained, so
  /// selecting the same file again can still reuse them; this does not
  /// interrupt a transfer already in flight.
  Future<bool> cancel(String id) => _serialized(() async {
    await _ensureLoaded();
    final before = _queues.length;
    _queues.removeWhere((queue) => queue.id == id);
    if (_queues.length == before) return false;
    await _saveLocked();
    return true;
  });

  /// Alias of [cancel] for queues removed for a reason other than a
  /// user cancellation.
  Future<bool> remove(String id) => cancel(id);
}

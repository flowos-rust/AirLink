import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'identity.dart';
import 'model.dart';

const int _gibibyte = 1024 * 1024 * 1024;

/// Temporary receive allowance used until the user chooses another.
/// Chunks land directly at their offsets in one partial file, so an
/// unfinished file costs its own size once, not twice.
const int defaultReceiveQuotaBytes = 20 * _gibibyte;
const int minReceiveQuotaBytes = 1 * _gibibyte;

/// Twice the 1 TiB single-file limit, so the largest choice can still
/// receive and verify one maximum-size file with room to spare.
const int maxReceiveQuotaBytes = 2 * 1024 * _gibibyte;

/// Allowances a settings screen can offer as-is, in bytes.
const List<int> receiveQuotaChoicesBytes = [
  5 * _gibibyte,
  10 * _gibibyte,
  20 * _gibibyte,
  50 * _gibibyte,
  100 * _gibibyte,
  250 * _gibibyte,
  500 * _gibibyte,
  1024 * _gibibyte,
  2 * 1024 * _gibibyte,
];

/// Brings a user or stored value inside [minReceiveQuotaBytes] and
/// [maxReceiveQuotaBytes]. The low-level [TransferStore] quota itself only
/// has to be positive, which keeps small quotas testable.
int clampReceiveQuotaBytes(int bytes) => bytes < minReceiveQuotaBytes
    ? minReceiveQuotaBytes
    : bytes > maxReceiveQuotaBytes
    ? maxReceiveQuotaBytes
    : bytes;

/// Atomic chunk commits survive process restarts. No complete file enters RAM.
class TransferStore {
  TransferStore(
    this.root, {
    int quota = defaultReceiveQuotaBytes,
    this.freeSpace,
  }) : _quota = quota {
    if (quota <= 0) {
      throw ArgumentError.value(quota, 'quota', 'must be positive');
    }
  }
  final Directory root;
  int _quota;

  /// Temporary receive allowance in bytes. Changing it takes effect for
  /// the next newly prepared file; partials already on disk are never
  /// deleted or refused because the allowance was lowered, and the real
  /// free-space check in [prepare] still applies on top of it.
  int get quota => _quota;
  set quota(int bytes) {
    if (bytes <= 0) {
      throw ArgumentError.value(bytes, 'quota', 'must be positive');
    }
    _quota = bytes;
  }

  /// Unfinished files whose manifests were found on disk, for showing or
  /// reconciling a persisted resume queue after a restart.
  List<FileOffer> get unfinishedOffers => List.unmodifiable(_offers.values);
  bool hasPartial(String offerId) => _offers.containsKey(offerId);
  final Future<int?> Function()? freeSpace;
  final Map<String, FileOffer> _offers = {};
  final Map<String, Future<void>> _locks = {};
  final Set<String> _activeChunks = {};
  final Map<String, Set<int>> _done = {};

  /// Contiguous bytes landed through the streaming endpoint, per file.
  /// This is the resume offset: one persistent connection per file
  /// instead of an HTTP request per chunk.
  final Map<String, int> _streamBytes = {};
  Directory get _partial => Directory(p.join(root.path, '.airlink-partials'));
  Directory _dir(String id) => Directory(p.join(_partial.path, id));
  File _chunk(String id, int index) =>
      File(p.join(_dir(id).path, '$index.chunk'));
  File _meta(String id) => File(p.join(_dir(id).path, 'offer.json'));

  /// Direct-offset partial: chunks are written at their final offsets
  /// in this one file, so finishing is a hash and a rename instead of
  /// assembling a second full copy. [_doneFile] records which chunks
  /// landed, which is what resume reads after a restart. Partials from
  /// older builds have per-chunk files instead and keep that path.
  File _data(String id) => File(p.join(_dir(id).path, 'data.part'));
  File _doneFile(String id) => File(p.join(_dir(id).path, 'done.json'));
  bool _direct(String id) => _data(id).existsSync();

  Future<void> initialize() async {
    await root.create(recursive: true);
    await _partial.create(recursive: true);
    await for (final e in _partial.list()) {
      if (e is! Directory) continue;
      try {
        final offer = FileOffer.fromStoredJson(
          jsonDecode(await File(p.join(e.path, 'offer.json')).readAsString())
              as Map<String, dynamic>,
        );
        if (p.basename(e.path) == offer.id) {
          _offers[offer.id] = offer;
          await for (final file in e.list(followLinks: false)) {
            if (file is File && file.path.endsWith('.tmp')) await file.delete();
          }
          await completed(offer.id);
        }
      } catch (_) {
        /* Incomplete metadata is never trusted. */
      }
    }
  }

  Future<T> _locked<T>(String id, Future<T> Function() body) async {
    final previous = _locks[id] ?? Future<void>.value();
    final completer = bodyAfter(previous, body);
    final tail = completer.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _locks[id] = tail;
    try {
      return await completer;
    } finally {
      if (identical(_locks[id], tail)) _locks.remove(id);
    }
  }

  Future<T> bodyAfter<T>(
    Future<void> previous,
    Future<T> Function() body,
  ) async {
    await previous;
    return body();
  }

  Future<void> prepare(FileOffer offer) => _locked('prepare', () async {
    final existing = _offers[offer.id];
    if (existing != null && !existing.digestKnown && offer.digestKnown) {
      final updated = existing.withDigest(offer.digest);
      await _meta(
        offer.id,
      ).writeAsString(jsonEncode(updated.toJson()), flush: true);
      _offers[offer.id] = updated;
    }
    if (!_offers.containsKey(offer.id)) {
      final reserved = _offers.values.fold<int>(0, (sum, f) => sum + f.size);
      if (offer.size + reserved > quota) {
        throw const FileSystemException(
          'Receive storage allowance exceeded. Free space or increase the limit.',
        );
      }
      if (_offers.length >= 200) {
        throw const FileSystemException('Too many unfinished files');
      }
      final available = await freeSpace?.call();
      if (available != null &&
          offer.size + reserved + 64 * 1024 * 1024 > available) {
        throw const FileSystemException(
          'Not enough free space for safe receipt and verification.',
        );
      }
      await _dir(offer.id).create(recursive: true);
      await _meta(
        offer.id,
      ).writeAsString(jsonEncode(offer.toJson()), flush: true);
      // Pre-size the partial so chunk writes land at their offsets in
      // one file; sparse where the filesystem supports it.
      final raf = await _data(offer.id).open(mode: FileMode.write);
      try {
        await raf.truncate(offer.size);
      } finally {
        await raf.close();
      }
      await _doneFile(offer.id).writeAsString('[]', flush: true);
      _offers[offer.id] = offer;
    }
  });

  String partialDataPath(String id) => _data(id).path;

  /// Marks chunks fully covered by native-engine landed ranges.
  Future<void> markRanges(String id, List<(int, int)> ranges) async {
    final f = offer(id);
    await completed(id);
    for (final (start, end) in ranges) {
      _markLanded(id, f, start, end);
    }
    await _persistDone(id);
  }

  FileOffer offer(String id) =>
      _offers[id] ?? (throw const FormatException('Unknown transfer'));

  /// Fills in a digest that was still being computed when the transfer
  /// started. Refuses to change a digest that is already known, so a
  /// second sender cannot re-point verification at other bytes.
  Future<FileOffer> setDigest(String id, String digest) => _locked(
    'prepare',
    () async {
      final current = offer(id);
      if (current.digestKnown) {
        if (current.digest != digest) {
          throw const FormatException('Digest already set for this file');
        }
        return current;
      }
      final updated = current.withDigest(digest);
      await _meta(id).writeAsString(jsonEncode(updated.toJson()), flush: true);
      _offers[id] = updated;
      return updated;
    },
  );
  Future<List<int>> completed(String id) async {
    final f = offer(id);
    if (_done.containsKey(id)) return _done[id]!.toList()..sort();
    if (_direct(id)) {
      var done = <int>{};
      try {
        final raw = jsonDecode(await _doneFile(id).readAsString());
        final list = raw is Map ? raw['chunks'] : raw;
        if (list is List) {
          done = list
              .whereType<int>()
              .where((i) => i >= 0 && i < f.chunks)
              .toSet();
        }
        if (raw is Map && raw['bytes'] is int) {
          _streamBytes[id] = (raw['bytes'] as int).clamp(0, f.size);
        }
      } catch (_) {
        // A torn done-list means nothing is trusted as landed; the
        // sender re-sends and overwrites the same offsets.
        done = {};
      }
      _done[id] = done;
      return done.toList()..sort();
    }
    final done = <int>{};
    await for (final chunk in _dir(id).list(followLinks: false)) {
      if (chunk is! File || !chunk.path.endsWith('.chunk')) continue;
      final i = int.tryParse(p.basenameWithoutExtension(chunk.path));
      if (i != null &&
          i >= 0 &&
          i < f.chunks &&
          await chunk.length() == f.lengthOf(i)) {
        done.add(i);
      }
    }
    _done[id] = done;
    return done.toList()..sort();
  }

  Future<void> writeChunk(
    String id,
    int index,
    Stream<List<int>> stream,
  ) async {
    final f = offer(id);
    final expected = f.lengthOf(index);
    final lock = '$id/$index';
    if (!_activeChunks.add(lock)) {
      throw const FormatException('Chunk already in flight');
    }
    if (_direct(id)) {
      try {
        var bytes = 0;
        final raf = await _data(id).open(mode: FileMode.append);
        try {
          await raf.setPosition(index * f.chunkSizeBytes);
          // Coalesce TLS-record-sized pieces into ~1 MiB writes:
          // awaiting a file write per network packet serializes the
          // socket behind storage latency and caps throughput far
          // below the radio, which is what a phone hotspot showed.
          final buffer = BytesBuilder(copy: false);
          await for (final data in stream) {
            bytes += data.length;
            if (bytes > expected) {
              throw const FormatException('Chunk exceeds declared size');
            }
            buffer.add(data);
            if (buffer.length >= 1024 * 1024) {
              await raf.writeFrom(buffer.takeBytes());
            }
          }
          if (buffer.isNotEmpty) await raf.writeFrom(buffer.takeBytes());
        } finally {
          await raf.close();
        }
        if (bytes != expected) {
          throw const FormatException('Truncated chunk');
        }
        (_done[id] ??= {}).add(index);
        // Persist landed chunks so a restart resumes instead of
        // re-sending; one small write per chunk, no fsync storm.
        await _persistDone(id);
      } finally {
        _activeChunks.remove(lock);
      }
      return;
    }
    final tmp = File('${_chunk(id, index).path}.${randomToken(6)}.tmp');
    IOSink? sink;
    try {
      var bytes = 0;
      sink = tmp.openWrite();
      await sink.addStream(
        stream.map((data) {
          bytes += data.length;
          if (bytes > expected) {
            throw const FormatException('Chunk exceeds declared size');
          }
          return data;
        }),
      );
      await sink.close();
      sink = null;
      if (bytes != expected) throw const FormatException('Truncated chunk');
      final target = _chunk(id, index);
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
      (_done[id] ??= {}).add(index);
    } finally {
      await sink?.close();
      if (await tmp.exists()) await tmp.delete();
      _activeChunks.remove(lock);
    }
  }

  /// Serialized per file: parallel segment streams persist landed
  /// chunks at the same time, and two writers racing one done-file
  /// could tear it and lose resume state.
  Future<void> _persistDone(String id) => _locked(
    'persist:$id',
    () => _doneFile(id).writeAsString(
      jsonEncode({
        'chunks': (_done[id] ?? {}).toList()..sort(),
        'bytes': _streamBytes[id] ?? 0,
      }),
    ),
  );

  /// Bytes the sender may skip: the contiguous prefix already on disk.
  Future<int> contiguousBytes(String id) async {
    final f = offer(id);
    await completed(id);
    final streamed = _streamBytes[id] ?? 0;
    final done = _done[id] ?? {};
    var prefix = 0;
    while (prefix < f.chunks && done.contains(prefix)) {
      prefix++;
    }
    final chunkPrefix = prefix >= f.chunks ? f.size : prefix * f.chunkSizeBytes;
    // Segmented streams land chunks out of order; the legacy
    // contiguous counter may lag the chunk prefix or lead it
    // mid-chunk. Either way the larger is safely on disk.
    return streamed > chunkPrefix ? streamed : chunkPrefix;
  }

  /// Writes one persistent upload stream at [offset], optionally
  /// bounded to [length] bytes so several segment streams of the
  /// same file run in parallel (one TCP flow over a lossy hotspot
  /// is window-limited far below the radio; SHAREit-class tools
  /// open several). Landed chunk boundaries persist as they pass,
  /// so a dropped segment resumes from the done-chunk set. Writes
  /// coalesce to ~1 MiB: awaiting storage per TLS record was a
  /// hard throughput ceiling on the receiver.
  Future<int> writeStream(
    String id,
    int offset,
    Stream<List<int>> stream, {
    int? length,
    void Function(int totalBytes)? onBytes,
  }) async {
    final f = offer(id);
    if (!_direct(id)) {
      throw const FormatException('Streaming unsupported for this partial');
    }
    final end = length == null ? f.size : offset + length;
    if (offset < 0 || end > f.size || end < offset) {
      throw const FormatException('Invalid stream range');
    }
    final lock = '$id/stream/$offset';
    if (!_activeChunks.add(lock)) {
      throw const FormatException('Chunk already in flight');
    }
    try {
      var bytes = offset;
      var lastPersist = offset;
      final raf = await _data(id).open(mode: FileMode.append);
      try {
        await raf.setPosition(offset);
        final buffer = BytesBuilder(copy: false);
        Future<void> flushBuffer() async {
          if (buffer.isEmpty) return;
          await raf.writeFrom(buffer.takeBytes());
          onBytes?.call(bytes);
          if (bytes - lastPersist >= f.chunkSizeBytes) {
            lastPersist = bytes;
            _markLanded(id, f, offset, bytes);
            await _persistDone(id);
          }
        }

        await for (final data in stream) {
          if (bytes + data.length > end) {
            throw const FormatException('Stream exceeds declared size');
          }
          bytes += data.length;
          buffer.add(data);
          if (buffer.length >= 1024 * 1024) await flushBuffer();
        }
        await flushBuffer();
      } finally {
        await raf.close();
      }
      if (length != null && bytes != end) {
        throw const FormatException('Truncated stream segment');
      }
      _markLanded(id, f, offset, bytes);
      await _persistDone(id);
      return bytes;
    } finally {
      _activeChunks.remove(lock);
    }
  }

  /// Records chunks fully covered by [start]..[end] as landed, and
  /// advances the legacy contiguous counter when this stream extends
  /// it (single-stream senders resume mid-chunk from it).
  void _markLanded(String id, FileOffer f, int start, int end) {
    final done = _done[id] ??= {};
    final contiguous = _streamBytes[id] ?? 0;
    for (var i = start ~/ f.chunkSizeBytes; i < f.chunks; i++) {
      final chunkStart = i * f.chunkSizeBytes;
      final chunkEnd = min((i + 1) * f.chunkSizeBytes, f.size);
      if (chunkEnd > end) break;
      // A chunk counts only when every byte is on disk: covered by
      // this stream, or by the contiguous prefix before it.
      if (chunkStart >= start || chunkStart < contiguous) done.add(i);
    }
    if (start <= contiguous && end > contiguous) {
      _streamBytes[id] = end;
    }
  }

  Future<File> finish(String id) => _locked('finalize:$id', () async {
    final f = offer(id);
    if (!f.digestKnown) {
      throw const FormatException('SHA-256 digest not yet provided');
    }
    if (_activeChunks.any((key) => key.startsWith('$id/'))) {
      throw const FormatException('Chunks still in flight');
    }
    if ((await completed(id)).length != f.chunks &&
        (_streamBytes[id] ?? 0) < f.size) {
      throw const FormatException('Missing chunks');
    }
    // Direct partials already are the file: hash and rename, no
    // second copy. Legacy chunk-file partials assemble as before.
    final direct = _direct(id);
    final assembled = direct
        ? _data(id)
        : File(p.join(_dir(id).path, 'assembled.tmp'));
    IOSink? sink;
    try {
      if (!direct) {
        sink = assembled.openWrite();
        for (var i = 0; i < f.chunks; i++) {
          await sink.addStream(_chunk(id, i).openRead());
        }
        await sink.close();
        sink = null;
      }
      if (await hashFile(assembled.path) != f.digest) {
        // Invalid bytes must not become permanent "completed" chunks.
        if (direct) {
          _streamBytes[id] = 0;
          _done[id] = {};
          await _persistDone(id);
        } else {
          for (var i = 0; i < f.chunks; i++) {
            await _chunk(id, i).delete();
          }
        }
        _done.remove(id);
        throw const FormatException(
          'SHA-256 mismatch. Retry to resend the file.',
        );
      }
      // Hashing above runs per file in parallel; only claiming the
      // destination name is serialized, so two same-named files can
      // never both rename onto one path.
      return await _locked('publish', () async {
        final target = File(
          p.joinAll([root.path, ...safeRelativePath(f.name).split('/')]),
        );
        await target.parent.create(recursive: true);
        var destination = target;
        var suffix = 1;
        while (await destination.exists()) {
          if (await hashFile(destination.path) == f.digest) {
            await _dir(id).delete(recursive: true);
            _offers.remove(id);
            _done.remove(id);
            _streamBytes.remove(id);
            return destination;
          }
          destination = File(
            p.join(
              target.parent.path,
              '${p.basenameWithoutExtension(target.path)} ($suffix)${p.extension(target.path)}',
            ),
          );
          suffix++;
        }
        await assembled.rename(destination.path);
        await _dir(id).delete(recursive: true);
        _offers.remove(id);
        _done.remove(id);
        _streamBytes.remove(id);
        return destination;
      });
    } catch (_) {
      await sink?.close();
      rethrow;
    }
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'model.dart';
import 'identity.dart';
import 'store.dart';

typedef PairApproval = Future<bool> Function(String address);

/// Native data-plane hooks injected by the app layer (Android Kotlin
/// socket engine). Core stays platform-free; without hooks the Dart
/// TLS stream path is used exactly as before.
typedef NativeRegister =
    Future<int?> Function(
      String offerId,
      String dataPath,
      int size,
      int chunkSize,
      String token,
      int alreadyDone,
    );
typedef NativeSync = Future<List<(int, int)>> Function(String offerId);
typedef NativeBytes = Future<int> Function(String offerId);

class SharedFile {
  SharedFile(this.offer, this.file, {this.digestFuture});
  // Mutable: a file is selectable and sendable before its hash is
  // done, so the offer starts with a pending digest and is replaced
  // when hashing lands (same id while a transfer may be running).
  FileOffer offer;
  final File file;

  /// Background hash started at selection time, if the digest was not
  /// known yet. Uploads await it only at finish, never before the
  /// first chunk.
  Future<String>? digestFuture;

  /// True once a transfer started under the current offer id, so the
  /// id must not switch to the content-addressed form mid-flight.
  bool sending = false;
}

class AirLinkServer {
  AirLinkServer({
    required this.identity,
    required this.store,
    required this.name,
    required this.approvePair,
    this.browserPage = '',
    this.onReceived,
    this.onProgress,
    this.onIncoming,
    this.nativeRegister,
    this.nativeSync,
    this.nativeBytes,
  });
  final Identity identity;
  final TransferStore store;
  final String name, browserPage;
  final PairApproval approvePair;
  final void Function(File file)? onReceived;
  final void Function(TransferProgress progress)? onProgress;
  final void Function(IncomingTransfer transfer)? onIncoming;
  final NativeRegister? nativeRegister;
  final NativeSync? nativeSync;
  final NativeBytes? nativeBytes;
  final SpeedMeter _speedMeter = SpeedMeter();
  Timer? _nativePoll;
  _IncomingBatch? _incoming;

  final Map<String, Stopwatch> _receiveTimers = {};
  final Map<String, int> _resumeBytes = {};
  final Map<String, int> _receivedBytes = {};
  final Map<String, SharedFile> shared = {};
  final Map<String, DateTime> _tokens = {};
  final Map<String, DateTime> _tickets = {};
  final Map<String, List<DateTime>> _attempts = {};
  final Set<String> _pairPending = {};
  final Map<String, String> _completed = {};
  final Map<String, String> _owners = {};
  HttpServer? _server;
  int _activeUploads = 0;
  String code = '';
  String qrSecret = '';
  DateTime _codeExpires = DateTime.now();
  DateTime get codeExpires => _codeExpires;
  int get port => _server!.port;
  void rotateCode() {
    code = (Random.secure().nextInt(900000) + 100000).toString();
    qrSecret = randomToken(32);
    _codeExpires = DateTime.now().add(const Duration(minutes: 10));
  }

  Future<void> start({int port = 53317, InternetAddress? address}) async {
    await store.initialize();
    rotateCode();
    _server = await HttpServer.bindSecure(
      address ?? InternetAddress.anyIPv4,
      port,
      identity.context,
    );
    _server!.idleTimeout = const Duration(seconds: 120);
    _server!.listen((r) {
      unawaited(_handle(r));
    });
  }

  Future<void> close() async {
    cancelIncoming();
    await _server?.close(force: true);
    _tokens.clear();
    _tickets.clear();
  }

  Future<SharedFile> share(File file, {String? relativeName}) async {
    final offer = FileOffer(
      name: relativeName ?? file.uri.pathSegments.last,
      size: await file.length(),
      digest: await hashFile(file.path),
    );
    final entry = SharedFile(offer, file);
    shared[offer.id] = entry;
    return entry;
  }

  Future<Map<String, dynamic>> _body(
    HttpRequest request, {
    int limit = 16 * 1024,
  }) async {
    final bytes = <int>[];
    await for (final chunk in request.timeout(const Duration(seconds: 20))) {
      bytes.addAll(chunk);
      if (bytes.length > limit) {
        throw const FormatException('Metadata too large');
      }
    }
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }

  void _json(HttpRequest r, Object value, [int status = 200]) {
    r.response.statusCode = status;
    r.response.headers.contentType = ContentType.json;
    r.response.write(jsonEncode(value));
  }

  void _emitIncoming(_IncomingBatch batch) {
    if (!identical(_incoming, batch)) return;
    if (batch.files.isNotEmpty &&
        batch.files.values.every(
          (f) => f.status == IncomingFileStatus.complete,
        ) &&
        batch.status == IncomingBatchStatus.receiving) {
      batch.status = IncomingBatchStatus.complete;
      batch.speed = 0;
    }
    onIncoming?.call(
      IncomingTransfer(
        sender: batch.sender,
        address: batch.address,
        files: List.unmodifiable(batch.files.values),
        knownQueue: batch.knownQueue,
        status: batch.status,
        bytesPerSecond: batch.status == IncomingBatchStatus.receiving
            ? batch.speed
            : 0,
        updatedAt: batch.updatedAt,
        id: batch.id,
      ),
    );
  }

  void pauseIncoming() {
    final batch = _incoming;
    if (batch == null || batch.status != IncomingBatchStatus.receiving) return;
    batch.status = IncomingBatchStatus.paused;
    batch.speed = 0;
    _emitIncoming(batch);
  }

  void resumeIncoming() {
    final batch = _incoming;
    if (batch == null || batch.status != IncomingBatchStatus.paused) return;
    batch.status = IncomingBatchStatus.receiving;
    batch.updatedAt = DateTime.now();
    for (final f in batch.files.values) {
      if (f.status == IncomingFileStatus.receiving) {
        _receiveTimers[f.offer.id] = Stopwatch()..start();
        _resumeBytes[f.offer.id] = f.done;
      }
    }
    _emitIncoming(batch);
  }

  void cancelIncoming() {
    final batch = _incoming;
    if (batch == null ||
        batch.status == IncomingBatchStatus.complete ||
        batch.status == IncomingBatchStatus.cancelled) {
      return;
    }
    batch.status = IncomingBatchStatus.cancelled;
    batch.speed = 0;
    _tokens.remove(batch.token);
    _emitIncoming(batch);
  }

  _IncomingBatch? _batchFor(
    String token,
    HttpRequest r, {
    bool newBatch = false,
    String? sender,
    List<FileOffer> offers = const [],
  }) {
    final current = _incoming;
    final now = DateTime.now();
    if ((newBatch || current?.token != token) &&
        (_activeUploads > 0 ||
            (current?.files.values.any(
                  (f) => f.status == IncomingFileStatus.verifying,
                ) ??
                false))) {
      return null;
    }
    if (current != null &&
        current.token != token &&
        (current.status == IncomingBatchStatus.paused ||
            (current.status == IncomingBatchStatus.receiving &&
                now.difference(current.updatedAt) <
                    const Duration(minutes: 2)))) {
      return null;
    }
    if (current != null &&
        current.token == token &&
        !newBatch &&
        current.status != IncomingBatchStatus.cancelled &&
        !(current.status == IncomingBatchStatus.complete &&
            (current.knownQueue || current.files.length >= 50))) {
      return current;
    }
    final address = r.connectionInfo?.remoteAddress.address ?? 'Unknown peer';
    final batch = _IncomingBatch(token, sender ?? address, address, newBatch);
    for (final offer in offers) {
      batch.files[offer.id] = IncomingFileProgress(
        offer,
        0,
        IncomingFileStatus.waiting,
      );
    }
    _incoming = batch;
    _emitIncoming(batch);
    return batch;
  }

  bool _canReceive(HttpRequest r, String token) {
    if (!_tokens.containsKey(token)) {
      _json(r, {'error': 'Pair first'}, 401);
      return false;
    }
    final batch = _incoming;
    if (batch != null &&
        batch.token == token &&
        batch.status == IncomingBatchStatus.paused) {
      _json(r, {'error': 'Receiver paused'}, 409);
      return false;
    }
    return true;
  }

  void _incomingUpdate(
    _IncomingBatch batch,
    FileOffer offer,
    int done,
    IncomingFileStatus status, {
    double speed = 0,
  }) {
    if (!identical(_incoming, batch)) return;
    final old = batch.files[offer.id];
    final count = done.clamp(0, offer.size).toInt();
    final progress = status == IncomingFileStatus.failed
        ? count
        : max(old?.done ?? 0, count);
    if (old?.status == IncomingFileStatus.complete &&
        status != IncomingFileStatus.complete) {
      return;
    }
    batch.files[offer.id] = IncomingFileProgress(offer, progress, status);
    if (batch.status == IncomingBatchStatus.complete &&
        status != IncomingFileStatus.complete) {
      batch.status = IncomingBatchStatus.receiving;
    }
    // Aggregate rolling speed across every file, never one file's
    // cumulative average overwriting the batch (that displayed
    // 256 KB/s while ~1.4 MB/s was actually landing).
    final totalDone = batch.files.values.fold<int>(0, (sum, f) => sum + f.done);
    batch.speed = _speedMeter.add(totalDone);
    batch.updatedAt = DateTime.now();
    _emitIncoming(batch);
  }

  void _startNativePoll(_IncomingBatch batch) {
    _nativePoll?.cancel();
    _nativePoll = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      if (!identical(_incoming, batch) ||
          batch.status != IncomingBatchStatus.receiving ||
          nativeBytes == null) {
        _nativePoll?.cancel();
        return;
      }
      for (final f in batch.files.values) {
        if (f.status != IncomingFileStatus.receiving) continue;
        try {
          final bytes = await nativeBytes!(f.offer.id);
          if (bytes > f.done) {
            _receivedBytes[f.offer.id] = bytes;
            _incomingUpdate(
              batch,
              f.offer,
              bytes,
              IncomingFileStatus.receiving,
            );
          }
        } catch (_) {}
      }
    });
  }

  Future<void> _handle(HttpRequest r) async {
    final res = r.response;
    try {
      res.headers.set('Cache-Control', 'no-store');
      res.headers.set('X-Content-Type-Options', 'nosniff');
      res.headers.set('Referrer-Policy', 'no-referrer');
      res.headers.set('X-Frame-Options', 'DENY');
      // Same-origin browser gateway only: no permissive CORS or plaintext API.
      final origin = r.headers.value('origin');
      if (origin != null && origin != 'https://${r.headers.host}') {
        _json(r, {'error': 'Cross-origin request denied'}, 403);
        return;
      }
      final path = r.uri.pathSegments;
      if (r.uri.path == '/' && r.method == 'GET') {
        res.headers.contentType = ContentType.html;
        res.headers.set(
          'Content-Security-Policy',
          "default-src 'self'; script-src 'unsafe-inline'; worker-src blob:; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
        );
        res.write(browserPage);
        return;
      }
      if (r.uri.path == '/v1/info' && r.method == 'GET') {
        _json(r, {
          'name': name,
          'protocol': 1,
          'fingerprint': identity.fingerprint,
        });
        return;
      }
      if (r.uri.path == '/v1/pair' && r.method == 'POST') {
        final ip = r.connectionInfo?.remoteAddress.address ?? 'unknown';
        final now = DateTime.now();
        _attempts.removeWhere(
          (_, entries) =>
              entries.every((t) => now.difference(t).inMinutes >= 1),
        );
        if (_attempts.length >= 256 && !_attempts.containsKey(ip)) {
          _json(r, {'error': 'Try again later'}, 429);
          return;
        }
        final attempts = _attempts.putIfAbsent(ip, () => []);
        attempts.removeWhere((t) => now.difference(t).inMinutes >= 1);
        if (attempts.length >= 5 ||
            _pairPending.length >= 3 ||
            _pairPending.contains(ip)) {
          _json(r, {
            'error': 'Too many pairing attempts. Wait one minute.',
          }, 429);
          return;
        }
        final data = await _body(r);
        final viaQr = data['qrToken'] is String && data['qrToken'] == qrSecret;
        if (!viaQr || now.isAfter(_codeExpires)) {
          // Only failures count against the rate limit; counting every
          // attempt locked out legitimate candidate-address retries.
          attempts.add(now);
          if (data['qrToken'] is String) {
            // A QR pairing never falls back to an approval prompt:
            // the secret is stale or rotated, so say exactly that.
            _json(r, {
              'error': now.isAfter(_codeExpires)
                  ? 'QR expired. Scan a fresh QR.'
                  : 'QR token mismatch. Scan a fresh QR.',
            }, 403);
            return;
          }
          if (now.isAfter(_codeExpires) || data['code'] != code) {
            _json(r, {'error': 'Incorrect or expired code'}, 403);
            return;
          }
        }
        _pairPending.add(ip);
        bool accepted;
        try {
          // Scanning the receiver's fresh QR is itself the consent:
          // the secret only exists on the receiver's screen for ten
          // minutes, so asking again on the receiver only delays the
          // send. The typed browser code keeps the approval prompt,
          // because anyone on the network can type a code they saw.
          accepted = viaQr
              ? true
              : await approvePair(
                  ip,
                ).timeout(const Duration(seconds: 45), onTimeout: () => false);
        } finally {
          _pairPending.remove(ip);
        }
        if (!accepted) {
          _json(r, {'error': 'Pairing declined'}, 403);
          return;
        }
        _tokens.removeWhere((_, expiry) => now.isAfter(expiry));
        if (_tokens.length >= 16) {
          _json(r, {
            'error': 'Session limit reached. Restart receive mode.',
          }, 429);
          return;
        }
        final token = randomToken();
        _tokens[token] = now.add(const Duration(hours: 12));
        _json(r, {'token': token, 'name': name});
        return;
      }
      final token = (r.headers.value('authorization') ?? '').replaceFirst(
        'Bearer ',
        '',
      );
      // Browser download links use a short-lived one-use ticket, never session tokens.
      final ticket = r.uri.queryParameters['ticket'];
      final ticketKey = ticket == null ? '' : 'ticket:$ticket:${r.uri.path}';
      final ticketExpiry = ticket == null ? null : _tickets.remove(ticketKey);
      if ((_tokens[token] == null || DateTime.now().isAfter(_tokens[token]!)) &&
          (r.method != 'GET' ||
              ticketExpiry == null ||
              DateTime.now().isAfter(ticketExpiry))) {
        _json(r, {'error': 'Pair first'}, 401);
        return;
      }
      if (r.uri.path == '/v1/files' && r.method == 'GET') {
        // One row per file even when a sending file is also aliased
        // under its content-addressed id, and a known digest is
        // always advertised with that id.
        _json(
          r,
          shared.values
              .toSet()
              .map(
                (e) =>
                    (e.offer.digestKnown
                            ? e.offer.withDigest(
                                e.offer.digest,
                                contentAddressed: true,
                              )
                            : e.offer)
                        .toJson(),
              )
              .toList(),
        );
        return;
      }
      if (path.length == 4 &&
          path[0] == 'v1' &&
          path[1] == 'files' &&
          path[3] == 'digest' &&
          r.method == 'GET') {
        final f = shared[path[2]];
        if (f == null) {
          _json(r, {'error': 'File no longer shared'}, 404);
          return;
        }
        // The hash started at selection time; this normally answers
        // at once, and the downloader asks in parallel with chunks.
        final digest = f.offer.digestKnown
            ? f.offer.digest
            : await (f.digestFuture ?? hashFile(f.file.path)).timeout(
                const Duration(minutes: 15),
              );
        if (!f.offer.digestKnown) f.offer = f.offer.withDigest(digest);
        _json(r, {'sha256': digest});
        return;
      }
      if (path.length == 4 &&
          path[0] == 'v1' &&
          path[1] == 'files' &&
          path[3] == 'ticket' &&
          r.method == 'POST') {
        if (!shared.containsKey(path[2])) {
          _json(r, {'error': 'File no longer shared'}, 404);
          return;
        }
        final t = randomToken();
        _tickets.removeWhere((_, expires) => DateTime.now().isAfter(expires));
        if (_tickets.length >= 256) {
          _json(r, {'error': 'Receiver busy'}, 429);
          return;
        }
        _tickets['ticket:$t:/v1/files/${path[2]}'] = DateTime.now().add(
          const Duration(seconds: 30),
        );
        _json(r, {'ticket': t});
        return;
      }
      if (path.length == 3 &&
          path[0] == 'v1' &&
          path[1] == 'files' &&
          r.method == 'GET') {
        final f = shared[path[2]];
        if (f == null || !await f.file.exists()) {
          _json(r, {'error': 'File no longer available'}, 404);
          return;
        }
        if (await f.file.length() != f.offer.size) {
          _json(r, {'error': 'Source file changed. Select it again.'}, 409);
          return;
        }
        var start = 0, end = f.offer.size;
        final range = r.headers.value('range');
        if (range != null) {
          final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
          if (match == null) {
            _json(r, {'error': 'Unsupported range'}, 416);
            return;
          }
          start = int.parse(match[1]!);
          end = int.parse(match[2]!) + 1;
          if (start >= end || end > f.offer.size) {
            _json(r, {'error': 'Invalid range'}, 416);
            return;
          }
          res.statusCode = 206;
          res.headers.set(
            'Content-Range',
            'bytes $start-${end - 1}/${f.offer.size}',
          );
        }
        res.headers.set('Accept-Ranges', 'bytes');
        res.headers.set(
          'Content-Disposition',
          "attachment; filename*=UTF-8''${Uri.encodeComponent(f.offer.name.split('/').last)}",
        );
        res.headers.contentType = ContentType.binary;
        res.contentLength = end - start;
        await res.addStream(f.file.openRead(start, end));
        return;
      }

      if (r.uri.path == '/v1/uploads/status' && r.method == 'GET') {
        final batch = _incoming;
        _json(r, {
          'paused':
              batch?.token == token &&
              batch?.status == IncomingBatchStatus.paused,
        });
        return;
      }
      if (r.uri.path == '/v1/uploads/batch' && r.method == 'POST') {
        if (!_canReceive(r, token)) return;
        final data = await _body(r, limit: 512 * 1024);
        if (!_canReceive(r, token)) return;
        final rows = data['files'];
        if (rows is! List || rows.isEmpty || rows.length > 50) {
          throw const FormatException('Invalid receive queue');
        }
        final offers = rows
            .map((row) => FileOffer.fromJson(row as Map<String, dynamic>))
            .toList();
        final rawName = data['sender'];
        final sender =
            rawName is String && rawName.isNotEmpty && rawName.length <= 128
            ? rawName
            : null;
        final batch = _batchFor(
          token,
          r,
          newBatch: true,
          sender: sender,
          offers: offers,
        );
        if (batch == null) {
          _json(r, {'error': 'Receiver busy with another device'}, 409);
          return;
        }
        _json(r, {'ok': true});
        return;
      }
      if (r.uri.path == '/v1/uploads' && r.method == 'POST') {
        if (!_canReceive(r, token)) return;
        final f = FileOffer.fromJson(await _body(r));
        if (!_canReceive(r, token)) return;
        final batch = _batchFor(token, r);
        if (batch == null) {
          _json(r, {'error': 'Receiver busy with another device'}, 409);
          return;
        }
        if (batch.knownQueue && !batch.files.containsKey(f.id)) {
          _json(r, {'error': 'File not announced in queue'}, 409);
          return;
        }
        if (batch.files.length >= 50 && !batch.files.containsKey(f.id)) {
          _json(r, {'error': 'Receive queue full; start a new batch'}, 409);
          return;
        }
        if (_completed.containsKey(f.id)) {
          _incomingUpdate(batch, f, f.size, IncomingFileStatus.complete);
          _json(r, {'id': f.id, 'complete': true});
          return;
        }
        if (_owners.containsKey(f.id) && _owners[f.id] != token) {
          // Resume after a new pairing is allowed only by an explicit new offer;
          // chunks are content-addressed and are verified before publication.
          _owners[f.id] = token;
        }
        await store.prepare(f);
        if (nativeSync != null) {
          try {
            await store.markRanges(f.id, await nativeSync!(f.id));
          } catch (_) {}
        }
        _owners[f.id] = token;
        final completed = await store.completed(f.id);
        _receiveTimers[f.id] = Stopwatch()..start();
        _resumeBytes[f.id] = completed.fold<int>(
          0,
          (s, i) => s + f.lengthOf(i),
        );
        _receivedBytes[f.id] = _resumeBytes[f.id]!;
        _incomingUpdate(
          batch,
          f,
          _resumeBytes[f.id]!,
          IncomingFileStatus.receiving,
        );
        int? nativePort;
        if (nativeRegister != null) {
          try {
            nativePort = await nativeRegister!(
              f.id,
              store.partialDataPath(f.id),
              f.size,
              f.chunkSizeBytes,
              token,
              _resumeBytes[f.id] ?? 0,
            );
          } catch (_) {
            nativePort = null;
          }
          if (nativePort != null) _startNativePoll(batch);
        }
        _json(r, {
          'id': f.id,
          'completed': completed,
          'complete': false,
          'contiguousBytes': await store.contiguousBytes(f.id),
          'nativePort': ?nativePort,
        });
        return;
      }
      if (path.length >= 3 && path[0] == 'v1' && path[1] == 'uploads') {
        final id = path[2];
        if (!_canReceive(r, token)) return;
        final batch = _incoming;
        if (_owners[id] != token ||
            batch == null ||
            batch.token != token ||
            !batch.files.containsKey(id)) {
          _json(r, {'error': 'Offer required for this session'}, 403);
          return;
        }
        if (path.length == 4 && path[3] == 'digest' && r.method == 'POST') {
          final data = await _body(r);
          final digest = data['sha256'];
          if (digest is! String ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
            throw const FormatException('Invalid SHA-256 digest');
          }
          final updated = await store.setDigest(id, digest);
          final progress = batch.files[id];
          if (progress != null) {
            _incomingUpdate(batch, updated, progress.done, progress.status);
          }
          _json(r, {'ok': true});
          return;
        }
        if (path.length == 4 && path[3] == 'finish' && r.method == 'POST') {
          final already = _completed[id];
          if (already != null) {
            _json(r, {'saved': already});
            return;
          }
          if (nativeSync != null) {
            try {
              await store.markRanges(id, await nativeSync!(id));
            } catch (_) {}
          }
          final offer = store.offer(id);
          _incomingUpdate(
            batch,
            offer,
            offer.size,
            IncomingFileStatus.verifying,
          );
          late File file;
          try {
            file = await store.finish(id);
          } catch (_) {
            final done = (await store.completed(
              id,
            )).fold<int>(0, (sum, i) => sum + offer.lengthOf(i));
            _incomingUpdate(batch, offer, done, IncomingFileStatus.failed);
            rethrow;
          }
          _incomingUpdate(
            batch,
            offer,
            offer.size,
            IncomingFileStatus.complete,
          );
          _completed[id] = file.uri.pathSegments.last;
          if (_completed.length > 1000) {
            _completed.remove(_completed.keys.first);
          }
          onReceived?.call(file);
          _receiveTimers.remove(id);
          _resumeBytes.remove(id);
          _json(r, {'saved': file.uri.pathSegments.last});
          return;
        }
        if (path.length == 4 && path[3] == 'stream' && r.method == 'PUT') {
          // Persistent TLS streams for the file; with a length, one
          // segment of several running in parallel. The per-chunk
          // endpoint below stays for older senders.
          final offset = int.tryParse(r.uri.queryParameters['offset'] ?? '');
          final length = int.tryParse(r.uri.queryParameters['length'] ?? '');
          final f = store.offer(id);
          if (offset == null ||
              offset < 0 ||
              offset > f.size ||
              (length != null && (length < 0 || offset + length > f.size))) {
            throw const FormatException('Invalid stream offset');
          }
          _activeUploads++;
          try {
            var lastReport = 0;
            var lastSeen = offset;
            final received = await store.writeStream(
              id,
              offset,
              r.timeout(const Duration(seconds: 60)),
              length: length,
              onBytes: (total) {
                // Segments land out of order, so progress sums the
                // deltas of every stream instead of trusting one
                // stream's absolute offset.
                _receivedBytes[id] =
                    (_receivedBytes[id] ?? _resumeBytes[id] ?? 0) +
                    (total - lastSeen);
                lastSeen = total;
                final done = _receivedBytes[id]!;
                if (done - lastReport < 4 * 1024 * 1024) return;
                lastReport = done;
                final elapsed =
                    (_receiveTimers[id]?.elapsedMicroseconds ?? 1) / 1000000;
                final speed =
                    (done - (_resumeBytes[id] ?? 0)) / max(.001, elapsed);
                _incomingUpdate(
                  batch,
                  f,
                  done,
                  IncomingFileStatus.receiving,
                  speed: speed,
                );
              },
            );
            _receivedBytes[id] =
                (_receivedBytes[id] ?? _resumeBytes[id] ?? 0) +
                (received - lastSeen);
            _incomingUpdate(
              batch,
              f,
              _receivedBytes[id]!,
              IncomingFileStatus.receiving,
            );
            _json(r, {'received': received});
          } finally {
            _activeUploads--;
          }
          return;
        }
        if (path.length == 4 && r.method == 'PUT') {
          if (_activeUploads >= 8) {
            _json(r, {'error': 'Receiver busy'}, 429);
            return;
          }
          final index = int.tryParse(path[3]);
          if (index == null) throw const FormatException('Invalid chunk');
          _activeUploads++;
          try {
            await store.writeChunk(
              id,
              index,
              r.timeout(const Duration(seconds: 60)),
            );
          } finally {
            _activeUploads--;
          }
          final f = store.offer(id);
          final done = (await store.completed(
            id,
          )).fold<int>(0, (s, i) => s + f.lengthOf(i));
          final elapsed =
              (_receiveTimers[id]?.elapsedMicroseconds ?? 1) / 1000000;
          final speed = (done - (_resumeBytes[id] ?? 0)) / max(.001, elapsed);
          _incomingUpdate(
            batch,
            f,
            done,
            IncomingFileStatus.receiving,
            speed: speed,
          );
          onProgress?.call(
            TransferProgress(f.name, done, f.size, speed, _activeUploads + 1),
          );
          _json(r, {'ok': true});
          return;
        }
      }
      _json(r, {'error': 'Not found'}, 404);
    } on FileSystemException {
      _json(r, {
        'error':
            'Storage unavailable or receive limit exceeded. Check free space and retry.',
      }, 507);
    } on FormatException catch (e) {
      _json(r, {'error': e.message}, 400);
    } on RangeError {
      _json(r, {'error': 'Invalid chunk index'}, 400);
    } catch (_) {
      try {
        _json(r, {'error': 'Transfer interrupted. Retry to resume.'}, 500);
      } catch (_) {}
    } finally {
      try {
        await res.close();
      } catch (_) {}
    }
  }
}

class _IncomingBatch {
  _IncomingBatch(this.token, this.sender, this.address, this.knownQueue);
  final String id = randomToken(16);
  final String token, sender, address;
  final bool knownQueue;
  final Map<String, IncomingFileProgress> files = {};
  IncomingBatchStatus status = IncomingBatchStatus.receiving;
  DateTime updatedAt = DateTime.now();
  double speed = 0;
}

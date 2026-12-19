import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'model.dart';
import 'identity.dart';
import 'store.dart';

class PeerLink {
  PeerLink(this.uri, this.fingerprint) {
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(fingerprint)) {
      throw const FormatException(
        'Use the full HTTPS link including # fingerprint shown by the receiver.',
      );
    }
  }
  final Uri uri;
  final String fingerprint;
  factory PeerLink.parse(String value) {
    final uri = Uri.parse(value.trim());
    return PeerLink(
      uri.replace(path: '', query: '', fragment: ''),
      uri.fragment.toLowerCase(),
    );
  }
  String get full => '${uri.toString()}#$fingerprint';

  /// Reads public identity only. The caller MUST show this fingerprint for
  /// out-of-band comparison before allowing pairing or sending a code.
  static Future<PeerLink> inspect(Uri uri) async {
    if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      throw const FormatException('Invalid discovery address');
    }
    String? observed;
    final http = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 8)
      ..badCertificateCallback = (cert, host, port) {
        if (host != uri.host || port != uri.port) return false;
        observed = certificateFingerprint(cert);
        return true;
      };
    try {
      final request = await http.getUrl(uri.resolve('/v1/info'));
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final bytes = <int>[];
      await for (final data in response.timeout(const Duration(seconds: 10))) {
        bytes.addAll(data);
        if (bytes.length > 16 * 1024) {
          throw const FormatException('Invalid device identity');
        }
      }
      final info = jsonDecode(utf8.decode(bytes)) as Map;
      if (response.statusCode != 200 ||
          info['protocol'] != 1 ||
          observed == null ||
          info['fingerprint'] != observed) {
        throw const HandshakeException('Device certificate identity mismatch');
      }
      return PeerLink(
        uri.replace(path: '', query: '', fragment: ''),
        observed!,
      );
    } finally {
      http.close(force: true);
    }
  }
}

typedef NativeSend =
    Future<void> Function({
      required String host,
      required int port,
      required String token,
      required String offerId,
      required String filePath,
      required List<(int, int)> segments,
      required void Function(int sentBytes) onBytes,
    });

class AirLinkClient {
  AirLinkClient(this.link, {this.nativeSend}) {
    // Empty trust store forces every server through certificate pin validation,
    // including certificates that would otherwise be trusted by the OS.
    _http = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 4)
      // Headroom above the chunk window so control requests (status,
      // finish) never queue behind chunk uploads for a connection.
      ..maxConnectionsPerHost = 12
      ..idleTimeout = const Duration(seconds: 90)
      ..badCertificateCallback = (cert, host, port) =>
          host == link.uri.host &&
          port == link.uri.port &&
          certificateFingerprint(cert) == link.fingerprint;
  }
  final PeerLink link;
  final NativeSend? nativeSend;
  late final HttpClient _http;
  String? token;
  bool paused = false;

  /// Global chunk budget across every file transferring at once.
  /// Several files move concurrently, but the total number of chunk
  /// uploads/downloads in flight stays bounded, so three files do
  /// not become three times the sockets strangling the Wi-Fi radio.
  static const maxConcurrentChunks = 6;
  int _chunksInFlight = 0;
  final List<Completer<void>> _chunkWaiters = [];

  Future<T> _withChunkBudget<T>(Future<T> Function() body) async {
    while (_chunksInFlight >= maxConcurrentChunks) {
      final waiter = Completer<void>();
      _chunkWaiters.add(waiter);
      await waiter.future;
    }
    _chunksInFlight++;
    try {
      return await body();
    } finally {
      _chunksInFlight--;
      if (_chunkWaiters.isNotEmpty) {
        _chunkWaiters.removeAt(0).complete();
      }
    }
  }

  void close() => _http.close(force: true);
  Uri _url(String path) => link.uri.resolve(path);
  Future<HttpClientRequest> _request(String method, String path) async {
    final request = await _http
        .openUrl(method, _url(path))
        .timeout(const Duration(seconds: 6));
    request.followRedirects = false;
    if (token != null) request.headers.set('Authorization', 'Bearer $token');
    return request;
  }

  Future<dynamic> json(
    String method,
    String path, [
    Object? body,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final r = await _request(method, path);
    if (body != null) {
      r.headers.contentType = ContentType.json;
      r.write(jsonEncode(body));
    }
    return _jsonResponse(await r.close().timeout(timeout));
  }

  Future<dynamic> _jsonResponse(HttpClientResponse response) async {
    final bytes = <int>[];
    await for (final data in response.timeout(const Duration(seconds: 30))) {
      bytes.addAll(data);
      if (bytes.length > 16 * 1024 * 1024) {
        throw const FormatException('Device metadata exceeds the limit');
      }
    }
    final text = utf8.decode(bytes);
    final value = jsonDecode(text);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AirLinkHttpException(
        value is Map ? '${value['error']}' : 'HTTP ${response.statusCode}',
        response.statusCode,
      );
    }
    return value;
  }

  // Receiver-side pause is cooperative. Let in-flight chunks finish, then
  // wait before retrying the rejected request; do not discard saved chunks.
  Future<T> _withReceivePause<T>(Future<T> Function() operation) async {
    final watch = Stopwatch()..start();
    while (true) {
      if (paused) throw TransferCancelled();
      try {
        return await operation();
      } on HttpException catch (e) {
        if (e.message != 'Receiver paused') rethrow;
        do {
          if (paused || watch.elapsed > const Duration(minutes: 10)) {
            throw TransferCancelled();
          }
          await Future<void>.delayed(const Duration(seconds: 1));
          final status = await json('GET', '/v1/uploads/status') as Map;
          if (status['paused'] != true) break;
        } while (true);
      }
    }
  }

  Future<void> announceUploads(List<FileOffer> offers, String sender) async {
    try {
      await _withReceivePause(
        () => json('POST', '/v1/uploads/batch', {
          'sender': sender,
          'files': offers.map((f) => f.toJson()).toList(),
        }),
      );
    } on HttpException catch (e) {
      // Older receivers do not have the optional queue endpoint.
      if (e.message != 'Not found') rethrow;
    }
  }

  Future<String> pair(String code) async {
    final result = await json('POST', '/v1/pair', {'code': code}) as Map;
    token = result['token'] as String;
    return result['name'] as String;
  }

  Future<String> pairQr(String secret) async {
    final result = await json('POST', '/v1/pair', {'qrToken': secret}) as Map;
    token = result['token'] as String;
    return result['name'] as String;
  }

  Future<List<FileOffer>> files() async =>
      (await json('GET', '/v1/files') as List)
          .map((e) => FileOffer.fromJson(e as Map<String, dynamic>))
          .toList();

  Future<void> _run(
    FileOffer offer,
    List<int> completed,
    Future<void> Function(int i) transfer,
    void Function(TransferProgress)? progress,
  ) async {
    final window = AdaptiveWindow();
    final completedSet = completed.toSet();
    final missing = [
      for (var i = 0; i < offer.chunks; i++)
        if (!completedSet.contains(i)) i,
    ];
    var done = completed.fold<int>(0, (sum, i) => sum + offer.lengthOf(i));
    final watch = Stopwatch()..start();
    var measuredBytes = 0;
    void report() => progress?.call(
      TransferProgress(
        offer.name,
        done,
        offer.size,
        measuredBytes /
            (watch.elapsedMicroseconds / 1000000).clamp(.001, double.infinity),
        window.workers,
      ),
    );
    final timer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => report(),
    );
    try {
      report();
      // Continuous workers, no batch barrier: a finished connection takes
      // the next chunk at once instead of idling until the slowest chunk
      // of its batch lands. The adaptive window still bounds concurrency.
      var cursor = 0;
      var active = 0;
      var failed = false;
      Object? failure;
      StackTrace? failureTrace;
      final finished = Completer<void>();
      var sampleWatch = Stopwatch()..start();
      var sampleBytes = 0;
      void maybeSample() {
        if (sampleWatch.elapsedMilliseconds < 1000) return;
        window.sample(
          sampleBytes /
              (sampleWatch.elapsedMicroseconds / 1000000).clamp(
                .001,
                double.infinity,
              ),
          failed: failed,
        );
        failed = false;
        sampleBytes = 0;
        sampleWatch = Stopwatch()..start();
      }

      void pump() {
        while (failure == null &&
            !paused &&
            active < window.workers &&
            cursor < missing.length) {
          final i = missing[cursor++];
          active++;
          () async {
            try {
              for (var attempt = 0; ; attempt++) {
                if (paused) throw TransferCancelled();
                try {
                  await _withChunkBudget(() => transfer(i));
                  break;
                } catch (e) {
                  failed = true;
                  // A hiccup on one chunk must not kill a multi-gigabyte
                  // queue: retry transient failures with growing backoff
                  // (the receiver may still be writing the previous try,
                  // so quick retries only earn "already in flight").
                  if (attempt >= 7 || paused || !isRetryableTransferError(e)) {
                    rethrow;
                  }
                  final backoffMs = 500 * (1 << attempt);
                  await Future<void>.delayed(
                    Duration(milliseconds: backoffMs > 8000 ? 8000 : backoffMs),
                  );
                }
              }
              done += offer.lengthOf(i);
              measuredBytes += offer.lengthOf(i);
              sampleBytes += offer.lengthOf(i);
              maybeSample();
              report();
            } catch (e, trace) {
              failure ??= e;
              failureTrace ??= trace;
            } finally {
              active--;
              if (failure != null || paused) {
                if (active == 0 && !finished.isCompleted) finished.complete();
              } else if (cursor >= missing.length && active == 0) {
                if (!finished.isCompleted) finished.complete();
              } else {
                pump();
              }
            }
          }();
        }
        if (missing.isEmpty && !finished.isCompleted) finished.complete();
        if (paused && active == 0 && !finished.isCompleted) {
          finished.complete();
        }
      }

      pump();
      await finished.future;
      if (failure != null) {
        Error.throwWithStackTrace(failure!, failureTrace!);
      }
      if (paused) throw TransferCancelled();
    } finally {
      timer.cancel();
    }
  }

  Future<void> upload(
    File file,
    FileOffer offer, {
    void Function(TransferProgress)? onProgress,
    Future<String>? digestFuture,
  }) async {
    paused = false;
    // Hashing runs beside the chunks, never before them: the first
    // byte moves as soon as pairing lands, and the digest is only
    // needed at finish. A caller that started hashing at selection
    // time passes that future so the file is read once, not twice.
    final pendingDigest = offer.digestKnown
        ? null
        : (digestFuture ?? hashFile(file.path));
    // A chunk failure must not turn the parallel digest into an
    // unhandled async error; awaiting it later still throws.
    pendingDigest?.then((_) {}, onError: (_) {});
    var state =
        await _withReceivePause(
              () => json('POST', '/v1/uploads', offer.toJson()),
            )
            as Map;
    if (state['complete'] == true) {
      onProgress?.call(
        TransferProgress(offer.name, offer.size, offer.size, 0, 0),
      );
      return;
    }
    // Parallel persistent TLS segment streams. One TCP flow over a
    // lossy, power-saving hotspot is window-limited far below the
    // radio (the single-stream build measured slower than the old
    // 4-chunk path on real phones), so the missing ranges split
    // into up to four segment streams under one global budget
    // across files. A dropped segment resumes from the receiver's
    // landed-chunk set; receivers too old for segmented streams
    // fall back to chunks below.
    var streamed = false;
    for (var attempt = 0; attempt < 8 && !streamed; attempt++) {
      if (paused) throw TransferCancelled();
      final completed = (state['completed'] as List).cast<int>().toSet();
      final contiguous = (state['contiguousBytes'] as num?)?.toInt() ?? 0;
      final ranges = _missingRanges(offer, completed, contiguous);
      if (ranges.isEmpty) {
        streamed = true;
        break;
      }
      final segments = _splitSegments(ranges, offer.chunkSizeBytes);
      final baseDone =
          offer.size - ranges.fold<int>(0, (sum, r) => sum + (r.$2 - r.$1));
      final meter = SpeedMeter();
      var sentTotal = 0;
      var activeSegments = 0;
      void report() {
        onProgress?.call(
          TransferProgress(
            offer.name,
            baseDone + sentTotal,
            offer.size,
            meter.add(sentTotal),
            activeSegments,
          ),
        );
      }

      final timer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => report(),
      );
      Object? failure;
      try {
        report();
        final nativePort = (state['nativePort'] as num?)?.toInt();
        if (nativeSend != null && nativePort != null) {
          activeSegments = segments.length;
          var nativeSent = 0;
          try {
            await nativeSend!(
              host: link.uri.host,
              port: nativePort,
              token: token ?? '',
              offerId: offer.id,
              filePath: file.path,
              segments: segments,
              onBytes: (sent) {
                sentTotal += sent - nativeSent;
                nativeSent = sent;
                report();
              },
            );
          } catch (e) {
            sentTotal -= nativeSent;
            failure = e;
          }
          activeSegments = 0;
        } else {
          await Future.wait([
            for (final segment in segments)
              () async {
                var segmentSent = 0;
                try {
                  await _withChunkBudget(() async {
                    activeSegments++;
                    try {
                      await _withReceivePause(() async {
                        final r = await _request(
                          'PUT',
                          '/v1/uploads/${offer.id}/stream'
                              '?offset=${segment.$1}&length=${segment.$2 - segment.$1}',
                        );
                        r.contentLength = segment.$2 - segment.$1;
                        // No double buffering: bytes go straight to the
                        // socket and flush() is the backpressure signal.
                        r.bufferOutput = false;
                        final raf = await file.open();
                        try {
                          await raf.setPosition(segment.$1);
                          var remaining = segment.$2 - segment.$1;
                          var sinceFlush = 0;
                          while (remaining > 0) {
                            if (paused) throw TransferCancelled();
                            final want = remaining > 256 * 1024
                                ? 256 * 1024
                                : remaining;
                            final data = await raf.read(want);
                            if (data.isEmpty) {
                              throw const FileSystemException(
                                'Source file shrank during transfer',
                              );
                            }
                            r.add(data);
                            segmentSent += data.length;
                            sentTotal += data.length;
                            remaining -= data.length;
                            sinceFlush += data.length;
                            if (sinceFlush >= 1024 * 1024) {
                              sinceFlush = 0;
                              await r.flush().timeout(
                                const Duration(seconds: 60),
                              );
                              report();
                            }
                          }
                        } finally {
                          await raf.close();
                        }
                        await _jsonResponse(
                          await r.close().timeout(const Duration(minutes: 5)),
                        );
                      });
                    } finally {
                      activeSegments--;
                    }
                  });
                } catch (e) {
                  // Roll this segment's unsent tail out of the total;
                  // the retry recomputes ranges from receiver state.
                  sentTotal -= segmentSent;
                  failure ??= e;
                }
              }(),
          ]);
        }
      } finally {
        timer.cancel();
      }
      if (failure == null) {
        streamed = true;
        break;
      }
      final e = failure!;
      if ('$e'.contains('native unsupported')) break;
      if (e is AirLinkHttpException &&
          (e.statusCode == 400 || e.statusCode == 404)) {
        // Older receiver: no segmented streams. Chunk path below.
        break;
      }
      if (attempt >= 7 || paused || !isRetryableTransferError(e)) {
        throw e;
      }
      await Future<void>.delayed(
        Duration(milliseconds: 500 * (1 << attempt.clamp(0, 4))),
      );
      state =
          await _withReceivePause(
                () => json('POST', '/v1/uploads', offer.toJson()),
              )
              as Map;
      if (state['complete'] == true) return;
    }
    if (!streamed) {
      await _run(offer, (state['completed'] as List).cast<int>(), (i) async {
        await _withReceivePause(() async {
          final r = await _request('PUT', '/v1/uploads/${offer.id}/$i');
          r.contentLength = offer.lengthOf(i);
          r.bufferOutput = false;
          await r.addStream(
            file
                .openRead(
                  i * offer.chunkSizeBytes,
                  i * offer.chunkSizeBytes + offer.lengthOf(i),
                )
                .timeout(const Duration(seconds: 45)),
          );
          await _jsonResponse(
            await r.close().timeout(const Duration(seconds: 120)),
          );
        });
      }, onProgress);
    }
    if (pendingDigest != null) {
      final digest = await pendingDigest;
      await _withReceivePause(
        () =>
            json('POST', '/v1/uploads/${offer.id}/digest', {'sha256': digest}),
      );
    }
    await _withReceivePause(
      // Finishing assembles and SHA-256-verifies the whole file on the
      // receiver; on a 460 MB video that legitimately takes far longer
      // than a normal request. A 60 s cap here aborted finished files
      // and every file queued behind them.
      () => json(
        'POST',
        '/v1/uploads/${offer.id}/finish',
        null,
        const Duration(minutes: 15),
      ),
    );
  }

  /// Byte ranges still missing on the receiver, from its landed
  /// chunk set plus the contiguous prefix (which may end mid-chunk
  /// after a dropped legacy stream).
  static List<(int, int)> _missingRanges(
    FileOffer offer,
    Set<int> completed,
    int contiguous,
  ) {
    final ranges = <(int, int)>[];
    var start = contiguous;
    for (var i = 0; i < offer.chunks; i++) {
      final chunkStart = i * offer.chunkSizeBytes;
      final chunkEnd = chunkStart + offer.lengthOf(i);
      if (completed.contains(i) || chunkEnd <= contiguous) {
        if (start < chunkStart) ranges.add((start, chunkStart));
        start = chunkEnd > start ? chunkEnd : start;
      }
    }
    if (start < offer.size) ranges.add((start, offer.size));
    return ranges;
  }

  /// Splits missing ranges into at most four segment streams,
  /// aligned to chunk boundaries so landed chunks stay exact.
  /// Small files stay one stream: parallelism there only adds
  /// connection setup.
  static List<(int, int)> _splitSegments(
    List<(int, int)> ranges,
    int chunkSizeBytes,
  ) {
    final total = ranges.fold<int>(0, (sum, r) => sum + (r.$2 - r.$1));
    var wanted = total ~/ (16 * 1024 * 1024);
    if (wanted > 4) wanted = 4;
    if (wanted < 1) wanted = 1;
    if (wanted == 1) return ranges;
    final target = (total / wanted).ceil();
    final segments = <(int, int)>[];
    for (final range in ranges) {
      var start = range.$1;
      while (range.$2 - start > target && segments.length < wanted - 1) {
        var cut = start + target;
        // Align the cut up to a chunk boundary inside the range.
        final aligned =
            ((cut + chunkSizeBytes - 1) ~/ chunkSizeBytes) * chunkSizeBytes;
        if (aligned > start && aligned < range.$2) cut = aligned;
        segments.add((start, cut));
        start = cut;
      }
      segments.add((start, range.$2));
    }
    return segments;
  }

  Future<File> download(
    FileOffer offer,
    TransferStore store, {
    void Function(TransferProgress)? onProgress,
  }) async {
    paused = false;
    await store.prepare(offer);
    // Same deferred digest as uploads, fetched beside the chunks.
    final pendingDigest = offer.digestKnown
        ? null
        : json(
            'GET',
            '/v1/files/${offer.id}/digest',
          ).then((value) => (value as Map)['sha256'] as String);
    // A chunk failure must not turn the parallel digest into an
    // unhandled async error; awaiting it later still throws.
    pendingDigest?.then((_) {}, onError: (_) {});
    await _run(offer, await store.completed(offer.id), (i) async {
      final r = await _request('GET', '/v1/files/${offer.id}');
      final start = i * offer.chunkSizeBytes;
      r.headers.set('Range', 'bytes=$start-${start + offer.lengthOf(i) - 1}');
      final response = await r.close().timeout(const Duration(seconds: 60));
      if (response.statusCode != 206 ||
          response.headers.value('content-range') !=
              'bytes $start-${start + offer.lengthOf(i) - 1}/${offer.size}') {
        await response.drain<void>();
        throw const HttpException('Invalid range response');
      }
      await store.writeChunk(
        offer.id,
        i,
        response.timeout(const Duration(seconds: 60)),
      );
    }, onProgress);
    if (pendingDigest != null) {
      await store.setDigest(offer.id, await pendingDigest);
    }
    return store.finish(offer.id);
  }
}

/// An HTTP error from the peer, keeping the status code so retry logic
/// can tell a transient failure from a permanent refusal. The message
/// stays exactly what the peer sent, for display mapping.
class AirLinkHttpException extends HttpException {
  AirLinkHttpException(super.message, this.statusCode);
  final int statusCode;
}

/// Whether retrying the same chunk can plausibly succeed. Network
/// drops, timeouts and receiver-busy answers are transient; pairing,
/// permission, storage and integrity refusals are not, and retrying
/// them only delays the real message.
bool isRetryableTransferError(Object error) {
  if (error is TransferCancelled) return false;
  if (error is AirLinkHttpException) {
    if (error.message.contains('already in flight') ||
        error.message.contains('Receiver busy') ||
        error.message.contains('Transfer interrupted')) {
      return true;
    }
    // 507 is storage: retrying cannot free space on the receiver.
    return error.statusCode == 408 ||
        error.statusCode == 429 ||
        (error.statusCode >= 500 && error.statusCode != 507);
  }
  return error is SocketException ||
      error is TimeoutException ||
      error is HttpException ||
      error is HandshakeException;
}

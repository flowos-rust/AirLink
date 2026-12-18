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

class AirLinkClient {
  AirLinkClient(this.link) {
    // Empty trust store forces every server through certificate pin validation,
    // including certificates that would otherwise be trusted by the OS.
    _http = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 10)
      ..maxConnectionsPerHost = 6
      ..badCertificateCallback = (cert, host, port) =>
          host == link.uri.host &&
          port == link.uri.port &&
          certificateFingerprint(cert) == link.fingerprint;
  }
  final PeerLink link;
  late final HttpClient _http;
  String? token;
  bool paused = false;
  void close() => _http.close(force: true);
  Uri _url(String path) => link.uri.resolve(path);
  Future<HttpClientRequest> _request(String method, String path) async {
    final request = await _http
        .openUrl(method, _url(path))
        .timeout(const Duration(seconds: 12));
    request.followRedirects = false;
    if (token != null) request.headers.set('Authorization', 'Bearer $token');
    return request;
  }

  Future<dynamic> json(String method, String path, [Object? body]) async {
    final r = await _request(method, path);
    if (body != null) {
      r.headers.contentType = ContentType.json;
      r.write(jsonEncode(body));
    }
    return _jsonResponse(await r.close().timeout(const Duration(seconds: 60)));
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
      throw HttpException(
        value is Map ? '${value['error']}' : 'HTTP ${response.statusCode}',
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
      const Duration(milliseconds: 250),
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
        if (sampleWatch.elapsedMilliseconds < 2000) return;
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
                  await transfer(i);
                  break;
                } catch (_) {
                  failed = true;
                  if (attempt >= 3 || paused) rethrow;
                  await Future<void>.delayed(
                    Duration(milliseconds: 300 * (1 << attempt)),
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
  }) async {
    paused = false;
    final state =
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
    await _run(offer, (state['completed'] as List).cast<int>(), (i) async {
      await _withReceivePause(() async {
        final r = await _request('PUT', '/v1/uploads/${offer.id}/$i');
        r.contentLength = offer.lengthOf(i);
        await r.addStream(
          file.openRead(i * chunkSize, i * chunkSize + offer.lengthOf(i)),
        );
        await _jsonResponse(
          await r.close().timeout(const Duration(seconds: 45)),
        );
      });
    }, onProgress);
    await _withReceivePause(
      () => json('POST', '/v1/uploads/${offer.id}/finish'),
    );
  }

  Future<File> download(
    FileOffer offer,
    TransferStore store, {
    void Function(TransferProgress)? onProgress,
  }) async {
    paused = false;
    await store.prepare(offer);
    await _run(offer, await store.completed(offer.id), (i) async {
      final r = await _request('GET', '/v1/files/${offer.id}');
      final start = i * chunkSize;
      r.headers.set('Range', 'bytes=$start-${start + offer.lengthOf(i) - 1}');
      final response = await r.close().timeout(const Duration(seconds: 30));
      if (response.statusCode != 206 ||
          response.headers.value('content-range') !=
              'bytes $start-${start + offer.lengthOf(i) - 1}/${offer.size}') {
        await response.drain<void>();
        throw const HttpException('Invalid range response');
      }
      await store.writeChunk(
        offer.id,
        i,
        response.timeout(const Duration(seconds: 30)),
      );
    }, onProgress);
    return store.finish(offer.id);
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:airlink_core/airlink_core.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'support.dart';

void main() {
  late Directory temp;
  late Identity identity;
  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('airlink-test-');
    identity = await Identity.load(Directory('${temp.path}/identity'));
  });
  tearDownAll(() => temp.delete(recursive: true));

  test('rejects traversal, absolute, reserved and Windows unsafe paths', () {
    for (final name in [
      '../x',
      '/root',
      'a/../../x',
      'C:\\x',
      'a//b',
      'NUL.txt',
      'x.',
      'x ',
      'x\u0000',
    ]) {
      expect(() => safeRelativePath(name), throwsFormatException, reason: name);
    }
    expect(safeRelativePath('رحلة/صورة.jpg'), 'رحلة/صورة.jpg');
  });
  test('adaptive window is bounded and backs off on failure', () {
    final w = AdaptiveWindow();
    expect(w.workers, 4, reason: 'starts at the chunk budget');
    for (var i = 1; i < 40; i++) {
      w.sample(i * 100);
      expect(w.workers, inInclusiveRange(1, 4));
    }
    w.sample(0, failed: true);
    expect(w.workers, lessThanOrEqualTo(2));
  });
  test('chunk retries only for transient failures', () {
    expect(
      isRetryableTransferError(
        AirLinkHttpException('Chunk already in flight', 400),
      ),
      isTrue,
    );
    expect(
      isRetryableTransferError(AirLinkHttpException('Receiver busy', 429)),
      isTrue,
    );
    expect(
      isRetryableTransferError(
        AirLinkHttpException('Transfer interrupted. Retry to resume.', 500),
      ),
      isTrue,
    );
    expect(isRetryableTransferError(const SocketException('reset')), isTrue);
    expect(isRetryableTransferError(TimeoutException('slow')), isTrue);
    expect(
      isRetryableTransferError(AirLinkHttpException('Pair first', 401)),
      isFalse,
    );
    expect(
      isRetryableTransferError(
        AirLinkHttpException('Storage unavailable', 507),
      ),
      isFalse,
    );
    expect(isRetryableTransferError(TransferCancelled()), isFalse);
  });
  test(
    'storage quota and actual free space are enforced before receipt',
    () async {
      final f = FileOffer(name: 'space.bin', size: 10, digest: '1' * 64);
      final quota = TransferStore(Directory('${temp.path}/quota'), quota: 9);
      await quota.initialize();
      await expectLater(quota.prepare(f), throwsA(isA<FileSystemException>()));
      final disk = TransferStore(
        Directory('${temp.path}/disk'),
        freeSpace: () async => 10,
      );
      await disk.initialize();
      await expectLater(disk.prepare(f), throwsA(isA<FileSystemException>()));
    },
  );
  test(
    'concurrent files with the same name never overwrite each other',
    () async {
      final store = TransferStore(Directory('${temp.path}/collisions'));
      await store.initialize();
      final a = FileOffer(
        name: 'same.txt',
        size: 1,
        digest: sha256.convert([1]).toString(),
      );
      final b = FileOffer(
        name: 'same.txt',
        size: 1,
        digest: sha256.convert([2]).toString(),
      );
      await store.prepare(a);
      await store.prepare(b);
      await store.writeChunk(a.id, 0, Stream.value([1]));
      await store.writeChunk(b.id, 0, Stream.value([2]));
      final saved = await Future.wait([store.finish(a.id), store.finish(b.id)]);
      expect(saved[0].path, isNot(saved[1].path));
      expect(await saved[0].readAsBytes(), [1]);
      expect(await saved[1].readAsBytes(), [2]);
    },
  );
  test(
    'atomic partial survives restart; truncated and corrupt chunks fail',
    () async {
      final root = Directory('${temp.path}/resume');
      var store = TransferStore(root);
      await store.initialize();
      final bytes = utf8.encode('resumable data');
      final offer = FileOffer(
        name: 'folder/hello.txt',
        size: bytes.length,
        digest: sha256.convert(bytes).toString(),
      );
      await store.prepare(offer);
      await expectLater(
        store.writeChunk(offer.id, 0, Stream.value([1])),
        throwsFormatException,
      );
      expect(await store.completed(offer.id), isEmpty);
      await store.writeChunk(offer.id, 0, Stream.value(bytes));
      store = TransferStore(root);
      await store.initialize();
      expect(await store.completed(offer.id), [0]);
      final output = await store.finish(offer.id);
      expect(await output.readAsBytes(), bytes);
      await store.prepare(offer);
      await store.writeChunk(offer.id, 0, Stream.value(bytes));
      expect((await store.finish(offer.id)).path, output.path); // deduplication
      final bad = FileOffer(name: 'bad.bin', size: 2, digest: '0' * 64);
      await store.prepare(bad);
      await store.writeChunk(bad.id, 0, Stream.value([1, 2]));
      await expectLater(store.finish(bad.id), throwsFormatException);
      expect(await store.completed(bad.id), isEmpty);
    },
  );

  test(
    'incoming queue reports committed bytes, pause, resume and verified completion',
    () async {
      final events = <IncomingTransfer>[];
      final host = AirLinkServer(
        identity: identity,
        store: TransferStore(Directory('${temp.path}/incoming-ui')),
        name: 'Receiver',
        approvePair: (_) async => true,
        onIncoming: events.add,
      );
      await host.start(port: 0, address: InternetAddress.loopbackIPv6);
      final link = await testLink(
        Uri.parse('https://[::1]:${host.port}'),
        identity,
      );
      final sender = AirLinkClient(link);
      addTearDown(() async {
        sender.close();
        await host.close();
      });
      await sender.pair(host.code);
      final first = File('${temp.path}/incoming-first.bin');
      final second = File('${temp.path}/incoming-second.bin');
      await first.writeAsBytes([1, 2, 3]);
      await second.writeAsBytes([4, 5]);
      final a = FileOffer(
        name: 'first.bin',
        size: 3,
        digest: sha256.convert([1, 2, 3]).toString(),
      );
      final b = FileOffer(
        name: 'second.bin',
        size: 2,
        digest: sha256.convert([4, 5]).toString(),
      );
      await sender.announceUploads([a, b], 'Sender');
      expect(events.last.sender, 'Sender');
      expect(events.last.total, 5);
      expect(events.last.done, 0);
      expect(
        events.last.files.every((f) => f.status == IncomingFileStatus.waiting),
        isTrue,
      );
      host.pauseIncoming();
      expect(events.last.status, IncomingBatchStatus.paused);
      expect(
        (await sender.json('GET', '/v1/uploads/status') as Map)['paused'],
        isTrue,
      );
      final upload = sender.upload(first, a);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(events.last.done, 0);
      host.resumeIncoming();
      await upload;
      expect(events.last.done, 3);
      expect(events.last.completed, 1);
      expect(events.last.status, IncomingBatchStatus.receiving);
      await sender.upload(second, b);
      expect(events.last.completed, 2);
      expect(events.last.done, 5);
      expect(events.last.status, IncomingBatchStatus.complete);
      final last = FileOffer(name: 'cancel.bin', size: 3, digest: a.digest);
      await sender.announceUploads([last], 'Sender');
      host.cancelIncoming();
      expect(events.last.status, IncomingBatchStatus.cancelled);
      await expectLater(
        sender.upload(first, last),
        throwsA(isA<HttpException>()),
      );
      await sender.pair(host.code);
      await sender.announceUploads([last], 'Sender');
      await sender.upload(first, last);
      expect(events.last.status, IncomingBatchStatus.complete);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'TLS pairing, push/pull, restart resume, empty file, integrity and authorization',
    () async {
      final root = Directory('${temp.path}/server');
      final store = TransferStore(root);
      final server = AirLinkServer(
        identity: identity,
        store: store,
        name: 'Test host',
        approvePair: (_) async => true,
      );
      await server.start(port: 0, address: InternetAddress.loopbackIPv6);
      final link = await testLink(
        Uri.parse('https://[::1]:${server.port}'),
        identity,
      );
      final client = AirLinkClient(link);
      if (link.fingerprint == identity.fingerprint) {
        expect(
          (await PeerLink.inspect(link.uri)).fingerprint,
          identity.fingerprint,
        );
      }
      addTearDown(() async {
        client.close();
        await server.close();
      });
      await expectLater(client.files(), throwsA(isA<HttpException>()));
      await expectLater(client.pair('wrong'), throwsA(isA<HttpException>()));
      expect(await client.pair(server.code), 'Test host');
      final source = File('${temp.path}/source.bin');
      final random = Random(42);
      await source.writeAsBytes(
        List<int>.generate(chunkSize * 3 + 123, (_) => random.nextInt(256)),
      );
      final shared = await server.share(source, relativeName: 'photo/data.bin');
      final metadata = (await client.files()).single;
      expect(metadata.digest, shared.offer.digest);
      final ticket =
          await client.json('POST', '/v1/files/${metadata.id}/ticket') as Map;
      final sessionToken = client.token;
      client.token = 'ticket:${ticket['ticket']}:/v1/files/${metadata.id}';
      await expectLater(client.files(), throwsA(isA<HttpException>()));
      client.token = sessionToken;
      // Preseed one chunk, modeling an interrupted transfer / app restart.
      await store.prepare(metadata);
      await store.writeChunk(metadata.id, 0, source.openRead(0, chunkSize));
      final samples = <TransferProgress>[];
      await client.upload(source, metadata, onProgress: samples.add);
      expect(await hashFile('${root.path}/photo/data.bin'), metadata.digest);
      expect(samples.first.done, chunkSize);
      final downloadStore = TransferStore(Directory('${temp.path}/downloads'));
      await downloadStore.initialize();
      final downloaded = await client.download(metadata, downloadStore);
      expect(await hashFile(downloaded.path), metadata.digest);
      final empty = File('${temp.path}/empty.txt');
      await empty.writeAsBytes([]);
      final emptyShared = await server.share(empty);
      await client.upload(empty, emptyShared.offer);
      expect(await File('${root.path}/empty.txt').length(), 0);
      final wrong = AirLinkClient(PeerLink(link.uri, '0' * 64));
      await expectLater(wrong.pair(server.code), throwsA(anything));
      wrong.close();
      if (link.fingerprint != identity.fingerprint) {
        final original = AirLinkClient(
          PeerLink(link.uri, identity.fingerprint),
        );
        await expectLater(
          original.pair(server.code),
          throwsA(isA<HandshakeException>()),
        );
        original.close();
      }
      final hostile = HttpClient(
        context: SecurityContext(withTrustedRoots: false),
      )..badCertificateCallback = (_, _, _) => true;
      final req = await hostile.postUrl(link.uri.resolve('/v1/pair'));
      req.headers.set('Origin', 'https://evil.invalid');
      req.write('{}');
      final res = await req.close();
      expect(res.statusCode, 403);
      await res.drain<void>();
      hostile.close();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'QR pairing needs no receiver approval; browser code still does',
    () async {
      final server = AirLinkServer(
        identity: identity,
        store: TransferStore(Directory('${temp.path}/no-approval')),
        name: 'Receiver',
        approvePair: (_) async => false,
      );
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      final client = AirLinkClient(
        PeerLink(
          Uri.parse('https://127.0.0.1:${server.port}'),
          identity.fingerprint,
        ),
      );
      addTearDown(() async {
        client.close();
        await server.close();
      });
      // Scanning the fresh QR is the consent.
      expect(await client.pairQr(server.qrSecret), 'Receiver');
      // A typed code can come from anyone who saw it: still gated.
      await expectLater(
        client.pair(server.code),
        throwsA(isA<HttpException>()),
      );
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'deferred digest: chunks move before hashing finishes, finish verifies',
    () async {
      final events = <IncomingTransfer>[];
      final server = AirLinkServer(
        identity: identity,
        store: TransferStore(Directory('${temp.path}/deferred')),
        name: 'Receiver',
        approvePair: (_) async => false,
        onIncoming: events.add,
      );
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      final client = AirLinkClient(
        PeerLink(
          Uri.parse('https://127.0.0.1:${server.port}'),
          identity.fingerprint,
        ),
      );
      addTearDown(() async {
        client.close();
        await server.close();
      });
      await client.pairQr(server.qrSecret);
      final bytes = List<int>.generate(300000, (i) => i % 251);
      final source = File('${temp.path}/deferred.bin');
      await source.writeAsBytes(bytes);
      final offer = FileOffer(
        name: 'deferred.bin',
        size: bytes.length,
        digest: '',
        id: randomOfferId(),
      );
      await client.announceUploads([offer], 'Sender');
      final digest = Completer<String>();
      final upload = client.upload(source, offer, digestFuture: digest.future);
      // Bytes arrive while the digest is still unknown.
      for (var i = 0; i < 100; i++) {
        if (events.isNotEmpty && events.last.done == bytes.length) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(events.last.done, bytes.length);
      expect(events.last.completed, 0);
      digest.complete(sha256.convert(bytes).toString());
      await upload;
      expect(events.last.completed, 1);
      expect(
        await File('${temp.path}/deferred/deferred.bin').readAsBytes(),
        bytes,
      );
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test('stale QR token is refused by name, never by approval', () async {
    var approvals = 0;
    final server = AirLinkServer(
      identity: identity,
      store: TransferStore(Directory('${temp.path}/stale-qr')),
      name: 'Receiver',
      approvePair: (_) async {
        approvals++;
        return true;
      },
    );
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    final client = AirLinkClient(
      PeerLink(
        Uri.parse('https://127.0.0.1:${server.port}'),
        identity.fingerprint,
      ),
    );
    addTearDown(() async {
      client.close();
      await server.close();
    });
    await expectLater(
      client.pairQr('stale-secret'),
      throwsA(
        isA<AirLinkHttpException>().having(
          (e) => e.message,
          'message',
          contains('QR token mismatch'),
        ),
      ),
    );
    expect(approvals, 0, reason: 'QR flow must never prompt approval');
  });

  test('streamed upload resumes from contiguous bytes after restart', () async {
    final root = Directory('${temp.path}/stream-resume');
    var store = TransferStore(root);
    await store.initialize();
    final bytes = List<int>.generate(100000, (i) => i % 249);
    final offer = FileOffer(
      name: 'stream.bin',
      size: bytes.length,
      digest: sha256.convert(bytes).toString(),
    );
    await store.prepare(offer);
    final landed = await store.writeStream(
      offer.id,
      0,
      Stream.fromIterable([bytes.sublist(0, 40000)]),
    );
    expect(landed, 40000);
    // Restart: the resume offset survives, no chunk files involved.
    store = TransferStore(root);
    await store.initialize();
    expect(await store.contiguousBytes(offer.id), 40000);
    await store.writeStream(
      offer.id,
      40000,
      Stream.fromIterable([bytes.sublist(40000)]),
    );
    final output = await store.finish(offer.id);
    expect(await output.readAsBytes(), bytes);
  });

  test('parallel segment streams land out of order and finish', () async {
    final root = Directory('${temp.path}/segments');
    final store = TransferStore(root);
    await store.initialize();
    // 40 MiB at 8 MiB chunks: five chunks, segments split them.
    final bytes = List<int>.generate(
      40 * 1024 * 1024,
      (i) => (i * 7 + i ~/ 1024) % 251,
    );
    final offer = FileOffer(
      name: 'segments.bin',
      size: bytes.length,
      digest: sha256.convert(bytes).toString(),
    );
    await store.prepare(offer);
    Stream<List<int>> pieces(int start, int end) async* {
      var at = start;
      while (at < end) {
        final next = at + 65536 > end ? end : at + 65536;
        yield bytes.sublist(at, next);
        at = next;
      }
    }

    final mib = 1024 * 1024;
    await Future.wait([
      store.writeStream(
        offer.id,
        24 * mib,
        pieces(24 * mib, 40 * mib),
        length: 16 * mib,
      ),
      store.writeStream(offer.id, 0, pieces(0, 16 * mib), length: 16 * mib),
      store.writeStream(
        offer.id,
        16 * mib,
        pieces(16 * mib, 24 * mib),
        length: 8 * mib,
      ),
    ]);
    expect((await store.completed(offer.id)).length, offer.chunks);
    final output = await store.finish(offer.id);
    expect(await hashFile(output.path), offer.digest);
  });

  test('offer chunk size rides the wire; legacy offers keep 2 MiB', () {
    final fresh = FileOffer(name: 'a.bin', size: 10, digest: '1' * 64);
    expect(fresh.chunkSizeBytes, 8 * 1024 * 1024);
    expect(FileOffer.fromJson(fresh.toJson()).chunkSizeBytes, 8 * 1024 * 1024);
    final legacy = FileOffer.fromJson({
      'id': fresh.id,
      'name': 'a.bin',
      'size': 10,
      'sha256': '1' * 64,
      'chunkSize': 2 * 1024 * 1024,
    });
    expect(legacy.chunkSizeBytes, 2 * 1024 * 1024);
    expect(legacy.lengthOf(0), 10);
  });

  test('three files upload concurrently under one chunk budget', () async {
    final server = AirLinkServer(
      identity: identity,
      store: TransferStore(Directory('${temp.path}/concurrent')),
      name: 'Receiver',
      approvePair: (_) async => false,
    );
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    final client = AirLinkClient(
      PeerLink(
        Uri.parse('https://127.0.0.1:${server.port}'),
        identity.fingerprint,
      ),
    );
    addTearDown(() async {
      client.close();
      await server.close();
    });
    await client.pairQr(server.qrSecret);
    final offers = <FileOffer>[];
    final sources = <File>[];
    for (var f = 0; f < 3; f++) {
      final bytes = List<int>.generate(2500000, (i) => (i + f) % 253);
      final source = File('${temp.path}/concurrent-$f.bin');
      await source.writeAsBytes(bytes);
      sources.add(source);
      offers.add(
        FileOffer(
          name: 'concurrent-$f.bin',
          size: bytes.length,
          digest: sha256.convert(bytes).toString(),
        ),
      );
    }
    await client.announceUploads(offers, 'Sender');
    await Future.wait([
      for (var f = 0; f < 3; f++) client.upload(sources[f], offers[f]),
    ]);
    for (var f = 0; f < 3; f++) {
      expect(
        await File('${temp.path}/concurrent/concurrent-$f.bin').length(),
        2500000,
      );
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}

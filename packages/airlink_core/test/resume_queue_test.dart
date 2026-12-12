import 'dart:convert';
import 'dart:io';
import 'package:airlink_core/airlink_core.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'support.dart';

FileOffer offerOf(String name, List<int> bytes) => FileOffer(
  name: name,
  size: bytes.length,
  digest: sha256.convert(bytes).toString(),
);

Future<void> writeEnvelope(File file, List<Object> queues) async {
  final payload = jsonEncode({'queues': queues});
  await file.writeAsString(
    jsonEncode({
      'version': 1,
      'sha256': sha256.convert(utf8.encode(payload)).toString(),
      'payload': payload,
    }),
  );
}

void main() {
  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('airlink-resume-');
  });
  tearDown(() => temp.delete(recursive: true));

  File queueFile() => File('${temp.path}/resume_queues.json');
  final pin = 'a' * 64;

  ResumeQueue outgoing({String? id}) => ResumeQueue.create(
    id: id,
    kind: ResumeQueueKind.outgoing,
    peerName: 'Receiver',
    peerFingerprint: pin,
    items: [
      ResumeQueueItem(
        offer: offerOf('a.bin', [1, 2, 3]),
        sourcePath: '${temp.path}/a.bin',
        sourceModifiedAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
      ),
      ResumeQueueItem(
        offer: offerOf('folder/b.bin', [4, 5]),
        sourcePath: '${temp.path}/b.bin',
      ),
    ],
  );

  test(
    'queues of every kind reload from storage, without credentials',
    () async {
      final store = ResumeQueueStore(queueFile());
      final sent = await store.upsert(outgoing());
      await store.upsert(
        ResumeQueue.create(
          kind: ResumeQueueKind.incoming,
          peerName: 'Sender',
          items: [
            ResumeQueueItem(offer: offerOf('in.bin', [7])),
          ],
        ),
      );
      await store.upsert(
        ResumeQueue.create(
          kind: ResumeQueueKind.download,
          peerFingerprint: 'b' * 64,
          items: [
            ResumeQueueItem(offer: offerOf('down.bin', [8, 9])),
          ],
        ),
      );
      await store.markItemComplete(sent.id, sent.items.first.offer.id);

      // A new store over the same file is what a restarted app sees.
      final reloaded = ResumeQueueStore(queueFile());
      final queues = await reloaded.load();
      expect(queues, hasLength(3));
      final queue = reloaded.byId(sent.id)!;
      expect(queue.kind, ResumeQueueKind.outgoing);
      expect(queue.peerName, 'Receiver');
      expect(queue.peerFingerprint, pin);
      expect(queue.completedCount, 1);
      expect(queue.pendingItems.single.offer.name, 'folder/b.bin');
      expect(queue.pendingBytes, 2);
      expect(
        queue.items.first.sourceModifiedAt!.millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch,
      );
      expect(
        queues
            .singleWhere((q) => q.kind == ResumeQueueKind.incoming)
            .peerFingerprint,
        isNull,
      );
      expect(
        reloaded
            .matching(
              kind: ResumeQueueKind.outgoing,
              offerIds: queue.items.map((item) => item.offer.id),
              peerFingerprint: pin,
            )
            ?.id,
        sent.id,
      );

      // The schema itself has nowhere to put a secret, code or token.
      final envelope =
          jsonDecode(await queueFile().readAsString()) as Map<String, dynamic>;
      expect(envelope.keys.toSet(), {'version', 'sha256', 'payload'});
      final payload =
          jsonDecode(envelope['payload'] as String) as Map<String, dynamic>;
      for (final row in payload['queues'] as List) {
        final stored = row as Map<String, dynamic>;
        expect(
          stored.keys.toSet().difference({
            'id',
            'kind',
            'peerName',
            'peerFingerprint',
            'createdAt',
            'updatedAt',
            'expiresAt',
            'items',
          }),
          isEmpty,
        );
        for (final item in stored['items'] as List) {
          expect(
            (item as Map<String, dynamic>).keys.toSet().difference({
              'offer',
              'state',
              'sourcePath',
              'sourceModifiedAt',
            }),
            isEmpty,
          );
        }
      }
    },
  );

  test(
    'a finished queue is removed and a cancelled one is not revived',
    () async {
      final store = ResumeQueueStore(queueFile());
      final queue = await store.upsert(outgoing());
      expect(
        await store.markItemComplete(queue.id, queue.items.first.offer.id),
        isNotNull,
      );
      expect(
        await store.markItemComplete(queue.id, queue.items.last.offer.id),
        isNull,
      );
      expect(await ResumeQueueStore(queueFile()).load(), isEmpty);

      final again = await store.upsert(outgoing(id: 'cancelled-queue'));
      expect(await store.cancel(again.id), isTrue);
      expect(await store.cancel(again.id), isFalse);
      // A transfer that was in flight when the user cancelled finishes a
      // file afterwards; that must not bring the queue back.
      expect(
        await store.markItemComplete(again.id, again.items.first.offer.id),
        isNull,
      );
      expect(await ResumeQueueStore(queueFile()).load(), isEmpty);
    },
  );

  test('cancellation forgets metadata only and keeps partial chunks', () async {
    final root = Directory('${temp.path}/received');
    final chunks = TransferStore(root);
    await chunks.initialize();
    final offer = offerOf('a.bin', [1, 2, 3]);
    await chunks.prepare(offer);
    await chunks.writeChunk(offer.id, 0, Stream.value([1, 2, 3]));
    final store = ResumeQueueStore(queueFile());
    final queue = await store.upsert(
      ResumeQueue.create(
        kind: ResumeQueueKind.incoming,
        items: [ResumeQueueItem(offer: offer)],
      ),
    );
    expect(await store.cancel(queue.id), isTrue);
    expect(await ResumeQueueStore(queueFile()).load(), isEmpty);

    final restarted = TransferStore(root);
    await restarted.initialize();
    expect(restarted.hasPartial(offer.id), isTrue);
    expect(await restarted.completed(offer.id), [0]);
    expect(restarted.unfinishedOffers.single.id, offer.id);
  });

  test(
    'corrupt or tampered metadata is quarantined, chunks untouched',
    () async {
      final root = Directory('${temp.path}/received');
      final chunks = TransferStore(root);
      await chunks.initialize();
      final offer = offerOf('a.bin', [1, 2, 3]);
      await chunks.prepare(offer);
      await chunks.writeChunk(offer.id, 0, Stream.value([1, 2, 3]));
      await ResumeQueueStore(queueFile()).upsert(outgoing());

      // Editing a name inside the payload breaks the checksum.
      final text = await queueFile().readAsString();
      await queueFile().writeAsString(text.replaceAll('a.bin', 'z.bin'));
      expect(await ResumeQueueStore(queueFile()).load(), isEmpty);
      expect(await File('${queueFile().path}.corrupt').exists(), isTrue);
      expect(await queueFile().exists(), isFalse);

      final restarted = TransferStore(root);
      await restarted.initialize();
      expect(await restarted.completed(offer.id), [0]);

      // Garbage and an unknown version behave the same way, and the store
      // is usable again afterwards.
      await queueFile().writeAsString('not json at all');
      expect(await ResumeQueueStore(queueFile()).load(), isEmpty);
      await queueFile().writeAsString(
        jsonEncode({'version': 2, 'sha256': 'x', 'payload': '{}'}),
      );
      final store = ResumeQueueStore(queueFile());
      expect(await store.load(), isEmpty);
      await store.upsert(outgoing());
      expect(await ResumeQueueStore(queueFile()).load(), hasLength(1));
    },
  );

  test('one invalid queue does not lose the valid ones', () async {
    final valid = outgoing(id: 'valid-queue');
    final bad = outgoing(id: 'bad-queue').toJson()
      ..['peerFingerprint'] = 'not-a-fingerprint';
    final edited = outgoing(id: 'edited-queue').toJson();
    (((edited['items'] as List).first as Map<String, dynamic>)['offer']
            as Map<String, dynamic>)['id'] =
        'c' * 64;
    await writeEnvelope(queueFile(), [bad, valid.toJson(), edited]);
    final queues = await ResumeQueueStore(queueFile()).load();
    expect(queues.single.id, 'valid-queue');
    // Invalid metadata is not left on disk.
    expect(
      (await ResumeQueueStore(queueFile()).load()).single.id,
      'valid-queue',
    );
  });

  test('queues expire, and activity extends them', () async {
    var now = DateTime.utc(2026, 1, 1);
    ResumeQueueStore at() => ResumeQueueStore(queueFile(), clock: () => now);
    final queue = await at().upsert(outgoing());

    now = now.add(const Duration(days: 29));
    expect(await at().load(), hasLength(1));
    await at().markItemComplete(queue.id, queue.items.first.offer.id);

    // Past the original expiry, inside the extended one.
    now = DateTime.utc(2026, 1, 1).add(const Duration(days: 58));
    expect(await at().load(), hasLength(1));

    now = DateTime.utc(2026, 1, 1).add(const Duration(days: 60));
    expect(await at().load(), isEmpty);
    expect(await at().pruneExpired(), isEmpty);
  });

  test(
    're-announcing the same incoming queue replaces the stale record',
    () async {
      final store = ResumeQueueStore(queueFile());
      ResumeQueue incoming(String id) => ResumeQueue.create(
        id: id,
        kind: ResumeQueueKind.incoming,
        peerName: 'Sender',
        items: [
          ResumeQueueItem(offer: offerOf('in.bin', [7])),
        ],
      );
      await store.upsert(incoming('before-restart'));
      await store.upsert(incoming('after-restart'));
      final queues = await ResumeQueueStore(queueFile()).load();
      expect(queues.single.id, 'after-restart');
    },
  );

  test('queue metadata that cannot be trusted is refused', () {
    final offer = offerOf('a.bin', [1]);
    expect(
      () => ResumeQueue.create(
        kind: ResumeQueueKind.outgoing,
        items: [ResumeQueueItem(offer: offer)],
      ),
      throwsFormatException,
    );
    expect(
      () => ResumeQueue.create(
        kind: ResumeQueueKind.incoming,
        items: [
          ResumeQueueItem(offer: offer, sourcePath: '${temp.path}/a.bin'),
        ],
      ),
      throwsFormatException,
    );
    expect(
      () => ResumeQueue.create(
        kind: ResumeQueueKind.download,
        peerFingerprint: 'secret',
        items: [ResumeQueueItem(offer: offer)],
      ),
      throwsFormatException,
    );
    expect(
      () => ResumeQueue.create(
        kind: ResumeQueueKind.download,
        items: [
          ResumeQueueItem(offer: offer),
          ResumeQueueItem(offer: offer),
        ],
      ),
      throwsFormatException,
    );
    // A peer-supplied display name is bounded and stripped of controls.
    final named = ResumeQueue.create(
      kind: ResumeQueueKind.incoming,
      peerName: 'bad\nname\u0000${'x' * 300}',
      items: [ResumeQueueItem(offer: offer)],
    );
    expect(named.peerName, isNot(contains('\n')));
    expect(named.peerName!.length, lessThanOrEqualTo(128));
  });

  test(
    'receive quota is configurable and never drops existing partials',
    () async {
      expect(defaultReceiveQuotaBytes, 20 * 1024 * 1024 * 1024);
      expect(receiveQuotaChoicesBytes, contains(defaultReceiveQuotaBytes));
      expect(
        receiveQuotaChoicesBytes.every(
          (bytes) =>
              bytes >= minReceiveQuotaBytes && bytes <= maxReceiveQuotaBytes,
        ),
        isTrue,
      );
      expect(clampReceiveQuotaBytes(0), minReceiveQuotaBytes);
      expect(
        clampReceiveQuotaBytes(maxReceiveQuotaBytes + 1),
        maxReceiveQuotaBytes,
      );
      expect(
        clampReceiveQuotaBytes(defaultReceiveQuotaBytes),
        defaultReceiveQuotaBytes,
      );
      expect(() => TransferStore(temp, quota: 0), throwsArgumentError);

      final store = TransferStore(Directory('${temp.path}/quota'), quota: 19);
      await store.initialize();
      final offer = FileOffer(name: 'space.bin', size: 10, digest: '1' * 64);
      await expectLater(
        store.prepare(offer),
        throwsA(isA<FileSystemException>()),
      );

      // Raising it in the same run lets the same file in.
      store.quota = 100;
      await store.prepare(offer);
      await store.writeChunk(offer.id, 0, Stream.value(List.filled(10, 1)));

      // Lowering it refuses new files, but the partial already on disk can
      // still be resumed and finished.
      store.quota = 1;
      expect(store.hasPartial(offer.id), isTrue);
      expect(await store.completed(offer.id), [0]);
      await store.prepare(offer);
      await expectLater(
        store.prepare(FileOffer(name: 'other.bin', size: 10, digest: '2' * 64)),
        throwsA(isA<FileSystemException>()),
      );
      expect(() => store.quota = 0, throwsArgumentError);
      expect(store.quota, 1);
    },
  );

  test(
    'a stored queue resumes only after fresh pairing, reusing chunks',
    () async {
      final identity = await Identity.load(Directory('${temp.path}/identity'));
      final root = Directory('${temp.path}/received');
      var approvals = 0;
      final events = <IncomingTransfer>[];
      AirLinkServer host() => AirLinkServer(
        identity: identity,
        store: TransferStore(root),
        name: 'Receiver',
        approvePair: (_) async {
          approvals++;
          return true;
        },
        onIncoming: events.add,
      );

      final first = File('${temp.path}/first.bin');
      await first.writeAsBytes([1, 2, 3]);
      final second = File('${temp.path}/second.bin');
      final bytes = List<int>.generate(chunkSize + 3, (i) => i % 251);
      await second.writeAsBytes(bytes);
      final a = offerOf('first.bin', [1, 2, 3]);
      final b = offerOf('second.bin', bytes);
      final queues = ResumeQueueStore(queueFile());
      final queue = await queues.upsert(
        ResumeQueue.create(
          kind: ResumeQueueKind.outgoing,
          peerName: 'Receiver',
          peerFingerprint: identity.fingerprint,
          items: [
            ResumeQueueItem(offer: a, sourcePath: first.path),
            ResumeQueueItem(offer: b, sourcePath: second.path),
          ],
        ),
      );

      var server = host();
      await server.start(port: 0, address: InternetAddress.loopbackIPv6);
      var client = AirLinkClient(
        await testLink(Uri.parse('https://[::1]:${server.port}'), identity),
      );
      await client.pair(server.code);
      await client.announceUploads([a, b], 'Sender');
      final batchId = events.last.id;
      expect(batchId, isNotEmpty);
      await client.upload(first, a);
      await queues.markItemComplete(queue.id, a.id);
      expect(events.last.id, batchId);
      // One committed chunk of the second file, then both apps die.
      await server.store.prepare(b);
      await server.store.writeChunk(b.id, 0, second.openRead(0, chunkSize));
      client.close();
      await server.close();

      final stored = (await ResumeQueueStore(queueFile()).load()).single;
      expect(stored.pendingItems.single.offer.id, b.id);
      expect(stored.peerFingerprint, identity.fingerprint);

      server = host();
      await server.start(port: 0, address: InternetAddress.loopbackIPv6);
      client = AirLinkClient(
        await testLink(Uri.parse('https://[::1]:${server.port}'), identity),
      );
      addTearDown(() async {
        client.close();
        await server.close();
      });
      // Stored metadata is not a credential: without pairing, the receiver
      // refuses the very file the queue describes.
      await expectLater(
        client.upload(second, b),
        throwsA(isA<HttpException>()),
      );
      await client.pair(server.code);
      expect(approvals, 2);
      await client.announceUploads([b], 'Sender');
      expect(events.last.id, isNot(batchId));
      final samples = <TransferProgress>[];
      await client.upload(second, b, onProgress: samples.add);
      expect(samples.first.done, chunkSize);
      expect(await hashFile('${root.path}/second.bin'), b.digest);
      expect(await File('${root.path}/first.bin').readAsBytes(), [1, 2, 3]);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

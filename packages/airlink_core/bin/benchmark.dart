import 'dart:convert';
import 'dart:io';
import 'package:airlink_core/airlink_core.dart';
import '../test/support.dart';

Future<void> main(List<String> args) async {
  final temp = await Directory.systemTemp.createTemp('airlink-benchmark-');
  final identity = await Identity.load(Directory('${temp.path}/identity'));
  final store = TransferStore(Directory('${temp.path}/received'));
  final host = AirLinkServer(
    identity: identity,
    store: store,
    name: 'Benchmark',
    approvePair: (_) async => true,
  );
  await host.start(port: 0, address: InternetAddress.loopbackIPv4);
  final link = await testLink(
    Uri.parse('https://127.0.0.1:${host.port}'),
    identity,
  );
  final client = AirLinkClient(link);
  try {
    final source = File('${temp.path}/sample.bin');
    final sink = source.openWrite();
    final block = List<int>.generate(
      1024 * 1024,
      (i) => (i * 31 + i ~/ 256) % 256,
    );
    final mib = args.length > 1 ? int.parse(args[1]) : 64;
    for (var i = 0; i < mib; i++) {
      sink.add(block);
      await sink.flush();
    }
    await sink.close();
    final offer = (await host.share(source)).offer;
    await client.pair(host.code);
    final rssBefore = ProcessInfo.currentRss;
    final watch = Stopwatch()..start();
    final workers = <int>{};
    await client.upload(
      source,
      offer,
      onProgress: (p) => workers.add(p.workers),
    );
    watch.stop();
    final digest = await hashFile('${store.root.path}/sample.bin');
    final result = {
      'environment':
          'loopback TLS; same machine, synthetic file; not Wi-Fi or phone speed',
      'tls_intercepted_by_test_pc_norton':
          link.fingerprint != identity.fingerprint,
      'bytes': offer.size,
      'seconds': watch.elapsedMicroseconds / 1000000,
      'MiB_per_second_including_final_SHA256':
          mib / (watch.elapsedMicroseconds / 1000000),
      'rss_before_bytes': rssBefore,
      'rss_after_bytes': ProcessInfo.currentRss,
      'peak_rss_bytes': ProcessInfo.maxRss,
      'workers_observed': workers.toList(),
      'integrity_verified': digest == offer.digest,
      'dart': Platform.version,
      'timestamp_utc': DateTime.now().toUtc().toIso8601String(),
    };
    final output = const JsonEncoder.withIndent('  ').convert(result);
    stdout.writeln(output);
    if (args.isNotEmpty) await File(args.first).writeAsString(output);
  } finally {
    client.close();
    await host.close();
    await temp.delete(recursive: true);
  }
}

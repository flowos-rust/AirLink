import 'dart:io';
import 'package:airlink_core/airlink_core.dart';
import 'package:test/test.dart';

void main() {
  final clock = DateTime.utc(2026, 11, 28);
  PairingQr payload({
    List<String>? addresses,
    String? secret,
    DateTime? expires,
  }) => PairingQr(
    addresses: addresses ?? ['192.168.1.7', '10.0.0.4'],
    port: 53317,
    fingerprint: 'ab' * 32,
    secret: secret ?? randomToken(32),
    expires: expires ?? clock.add(const Duration(minutes: 10)),
  );
  test(
    'receiver QR round trip carries pin and secret without manual fields',
    () {
      final original = payload();
      final parsed = PairingQr.parse(original.encode(), now: clock);
      expect(parsed.secret, original.secret);
      expect(parsed.fingerprint, original.fingerprint);
      expect(parsed.peer(parsed.addresses.first).uri.host, '192.168.1.7');
      expect(parsed.addresses.length, 2);
    },
  );
  test('hotspot credentials ride in the QR for the sender to join', () {
    final withHotspot = PairingQr(
      addresses: ['192.168.43.1'],
      port: 53317,
      fingerprint: 'ab' * 32,
      secret: randomToken(32),
      expires: clock.add(const Duration(minutes: 10)),
      hotspotSsid: 'AndroidShare_1234',
      hotspotPassphrase: 'secret-pass-9',
    );
    final parsed = PairingQr.parse(withHotspot.encode(), now: clock);
    expect(parsed.hasHotspot, isTrue);
    expect(parsed.hotspotSsid, 'AndroidShare_1234');
    expect(parsed.hotspotPassphrase, 'secret-pass-9');
    expect(payload().hasHotspot, isFalse);
    for (final bad in [
      PairingQr(
        addresses: ['192.168.43.1'],
        port: 53317,
        fingerprint: 'ab' * 32,
        secret: randomToken(32),
        expires: clock.add(const Duration(minutes: 10)),
        hotspotSsid: 'x' * 33,
        hotspotPassphrase: 'secret-pass-9',
      ),
      PairingQr(
        addresses: ['192.168.43.1'],
        port: 53317,
        fingerprint: 'ab' * 32,
        secret: randomToken(32),
        expires: clock.add(const Duration(minutes: 10)),
        hotspotSsid: 'AndroidShare_1234',
        hotspotPassphrase: 'short',
      ),
    ]) {
      expect(
        () => PairingQr.parse(bad.encode(), now: clock),
        throwsFormatException,
      );
    }
  });
  test(
    'rejects stale, malformed, internet, hostname and oversized QR payloads',
    () {
      for (final raw in [
        payload(expires: clock.subtract(const Duration(seconds: 1))).encode(),
        payload(addresses: ['example.com']).encode(),
        payload(addresses: ['8.8.8.8']).encode(),
        payload(secret: '').encode(),
        'https://example.com',
        'airlink://pair?v=99',
        'x' * 5000,
      ]) {
        expect(() => PairingQr.parse(raw, now: clock), throwsFormatException);
      }
    },
  );
  test(
    'live pairing tolerates device clock skew but still validates pin, secret and local addresses',
    () {
      final original = payload();
      for (final skew in [
        const Duration(minutes: 23),
        const Duration(minutes: -23),
      ]) {
        final phoneClock = clock.add(skew);
        expect(
          () => PairingQr.parse(original.encode(), now: phoneClock),
          throwsFormatException,
        );
        final parsed = PairingQr.parse(
          original.encode(),
          now: phoneClock,
          checkExpiry: false,
        );
        expect(parsed.secret, original.secret);
        expect(parsed.fingerprint, original.fingerprint);
      }
      for (final raw in [
        payload(addresses: ['100.76.80.112']).encode(),
        payload(secret: '').encode(),
        'https://example.com',
      ]) {
        expect(
          () => PairingQr.parse(raw, checkExpiry: false),
          throwsFormatException,
        );
      }
    },
  );
  test(
    'QR token pairs over pinned TLS and rotation revokes the previous QR',
    () async {
      final root = await Directory.systemTemp.createTemp('airlink-qr-test-');
      final identity = await Identity.load(Directory('${root.path}/identity'));
      final server = AirLinkServer(
        identity: identity,
        store: TransferStore(Directory('${root.path}/files')),
        name: 'Receiver',
        approvePair: (_) async => true,
      );
      AirLinkClient? client;
      try {
        await server.start(port: 0, address: InternetAddress.loopbackIPv4);
        client = AirLinkClient(
          PeerLink(
            Uri.parse('https://127.0.0.1:${server.port}'),
            identity.fingerprint,
          ),
        );
        final oldSecret = server.qrSecret;
        expect(await client.pairQr(oldSecret), 'Receiver');
        server.rotateCode();
        await expectLater(
          client.pairQr(oldSecret),
          throwsA(isA<HttpException>()),
        );
        expect(await client.pairQr(server.qrSecret), 'Receiver');
      } finally {
        client?.close();
        await server.close();
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}

import 'dart:convert';
import 'dart:io';
import 'client.dart';

/// The receiver creates this payload. The sender scans it; a typed link or
/// six-digit code is not part of native mobile pairing.
class PairingQr {
  PairingQr({
    required this.addresses,
    required this.port,
    required this.fingerprint,
    required this.secret,
    required this.expires,
    this.hotspotSsid,
    this.hotspotPassphrase,
  });
  final List<String> addresses;
  final int port;
  final String fingerprint, secret;
  final DateTime expires;

  /// When the receiver created a local-only hotspot for this pairing,
  /// its credentials ride in the QR so the scanning device can join
  /// that network by itself instead of the user hunting through Wi-Fi
  /// settings. Null on a shared Wi-Fi pairing. The QR already carries
  /// the pairing secret, so this adds no new exposure class: whoever
  /// can see the QR can join the temporary hotspot, which dies with
  /// receive mode.
  final String? hotspotSsid;
  final String? hotspotPassphrase;
  bool get hasHotspot => hotspotSsid != null && hotspotSsid!.isNotEmpty;

  String encode() => Uri(
    scheme: 'airlink',
    host: 'pair',
    queryParameters: {
      'v': '1',
      'data': base64Url
          .encode(
            utf8.encode(
              jsonEncode({
                'addresses': addresses,
                'port': port,
                'pin': fingerprint,
                'secret': secret,
                'expires': expires.millisecondsSinceEpoch,
                if (hasHotspot) 'hs': hotspotSsid,
                if (hasHotspot && hotspotPassphrase != null)
                  'hp': hotspotPassphrase,
              }),
            ),
          )
          .replaceAll('=', ''),
    },
  ).toString();

  // During live pairing the receiver enforces expiry with its own clock. Devices
  // on an offline LAN may have different wall clocks; callers can defer this
  // check to the receiver without changing pin, secret or address validation.
  factory PairingQr.parse(
    String raw, {
    DateTime? now,
    bool checkExpiry = true,
  }) {
    if (raw.length > 4096) throw const FormatException('Invalid AirLink QR');
    try {
      final uri = Uri.parse(raw);
      if (uri.scheme != 'airlink' ||
          uri.host != 'pair' ||
          uri.queryParameters['v'] != '1') {
        throw const FormatException(
          'Scan the QR displayed by the AirLink receiver',
        );
      }
      final data =
          jsonDecode(
                utf8.decode(
                  base64Url.decode(
                    base64Url.normalize(uri.queryParameters['data']!),
                  ),
                ),
              )
              as Map;
      final result = PairingQr(
        addresses: (data['addresses'] as List).cast<String>(),
        port: data['port'] as int,
        fingerprint: data['pin'] as String,
        secret: data['secret'] as String,
        expires: DateTime.fromMillisecondsSinceEpoch(data['expires'] as int),
        hotspotSsid: data['hs'] as String?,
        hotspotPassphrase: data['hp'] as String?,
      );
      final clock = now ?? DateTime.now();
      if (checkExpiry && result.expires.isBefore(clock)) {
        throw const FormatException('Receiver QR expired. Generate a new QR.');
      }
      if ((checkExpiry &&
              result.expires.isAfter(clock.add(const Duration(minutes: 15)))) ||
          result.port < 1 ||
          result.port > 65535 ||
          result.addresses.isEmpty ||
          result.addresses.length > 16 ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(result.fingerprint) ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(result.secret) ||
          result.addresses.any((value) => !isLocalAddress(value)) ||
          (result.hotspotSsid != null &&
              (result.hotspotSsid!.isEmpty ||
                  result.hotspotSsid!.length > 32)) ||
          (result.hotspotPassphrase != null &&
              (result.hotspotPassphrase!.length < 8 ||
                  result.hotspotPassphrase!.length > 63))) {
        throw const FormatException('Invalid AirLink receiver QR');
      }
      return result;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid AirLink QR');
    }
  }

  static bool isLocalAddress(String value) {
    final ip = InternetAddress.tryParse(value);
    if (ip == null || ip.type != InternetAddressType.IPv4) return false;
    final b = ip.rawAddress;
    return b[0] == 10 ||
        b[0] == 127 ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 169 && b[1] == 254);
  }

  PeerLink peer(String address) =>
      PeerLink(Uri(scheme: 'https', host: address, port: port), fingerprint);
}

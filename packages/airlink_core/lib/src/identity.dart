import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

class Identity {
  Identity(this.certificate, this.privateKey);
  final String certificate, privateKey;
  String get fingerprint {
    return sha256
        .convert(CryptoUtils.getBytesFromPEMString(certificate))
        .toString();
  }

  SecurityContext get context => SecurityContext()
    ..useCertificateChainBytes(Uint8List.fromList(certificate.codeUnits))
    ..usePrivateKeyBytes(Uint8List.fromList(privateKey.codeUnits));
  static Future<Identity> load(Directory directory) async {
    await directory.create(recursive: true);
    final cert = File(p.join(directory.path, 'certificate.pem'));
    final key = File(p.join(directory.path, 'private.pem'));
    if (await cert.exists() && await key.exists()) {
      return Identity(await cert.readAsString(), await key.readAsString());
    }
    final result = await Isolate.run(() {
      final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
      final pub = pair.publicKey as RSAPublicKey;
      final priv = pair.privateKey as RSAPrivateKey;
      final csr = X509Utils.generateRsaCsrPem(
        {'CN': 'AirLink local device'},
        priv,
        pub,
      );
      return [
        X509Utils.generateSelfSignedCertificate(priv, csr, 3650),
        CryptoUtils.encodeRSAPrivateKeyToPem(priv),
      ];
    });
    await key.writeAsString(result[1], flush: true);
    await cert.writeAsString(result[0], flush: true);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', key.path]);
    }
    return Identity(result[0], result[1]);
  }
}

String certificateFingerprint(X509Certificate certificate) =>
    sha256.convert(certificate.der).toString();

/// Optional platform SHA-256 (Android MessageDigest uses hardware
/// acceleration). Pure-Dart SHA-256 tops out around 55 MiB/s on a desktop
/// and far less on a phone, and hashing runs before the first byte and
/// after the last one, so on a 500 MiB file it alone felt like a hang.
/// The app installs this hook where a native implementation exists; any
/// failure or malformed result falls back to the Dart implementation.
Future<String?> Function(String path)? nativeHashFile;

Future<String> hashFile(String path) async {
  final native = nativeHashFile;
  if (native != null) {
    try {
      final digest = await native(path);
      if (digest != null && RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        return digest;
      }
    } catch (_) {
      // Fall through to the portable implementation.
    }
  }
  return Isolate.run(
    () async => (await sha256.bind(File(path).openRead()).first).toString(),
  );
}

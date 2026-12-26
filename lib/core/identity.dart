import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart' hide Digest;
import 'package:crypto/crypto.dart';

final _random = Random.secure();

Uint8List randomBytes(int length) =>
    Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256)));

String randomToken([int bytes = 32]) =>
    base64Url.encode(randomBytes(bytes)).replaceAll('=', '');

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// The phone's long-lived TLS identity. A computer remembers [fingerprint]
/// when it pairs and refuses any other certificate afterwards.
class Identity {
  Identity({required this.certificatePem, required this.privateKeyPem})
    : fingerprint = sha256Hex(
        CryptoUtils.getBytesFromPEMString(certificatePem),
      );

  factory Identity.generate() {
    final pair = CryptoUtils.generateEcKeyPair(curve: 'prime256v1');
    final privateKey = pair.privateKey as ECPrivateKey;
    final csr = X509Utils.generateEccCsrPem(
      {'CN': 'localfiles'},
      privateKey,
      pair.publicKey as ECPublicKey,
    );
    return Identity(
      certificatePem: X509Utils.generateSelfSignedCertificate(
        privateKey,
        csr,
        36500,
        serialNumber: BigInt.parse(
          '1${sha256Hex(randomBytes(16)).substring(0, 30)}',
          radix: 16,
        ).toString(),
      ),
      privateKeyPem: CryptoUtils.encodeEcPrivateKeyToPem(privateKey),
    );
  }

  factory Identity.fromJson(Map<String, dynamic> json) => Identity(
    certificatePem: json['certificate'] as String,
    privateKeyPem: json['privateKey'] as String,
  );

  final String certificatePem;
  final String privateKeyPem;
  final String fingerprint;

  Map<String, dynamic> toJson() => {
    'certificate': certificatePem,
    'privateKey': privateKeyPem,
  };

  SecurityContext serverContext() => SecurityContext()
    ..useCertificateChainBytes(utf8.encode(certificatePem))
    ..usePrivateKeyBytes(utf8.encode(privateKeyPem));
}

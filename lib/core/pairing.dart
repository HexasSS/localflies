import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Pairing works by comparing a short code on both screens:
///
/// 1. The PC sends a commitment (hash) to its random nonce.
/// 2. The phone answers with its own nonce.
/// 3. The PC reveals its nonce, and the phone checks it against the commitment.
/// 4. Both sides compute [pairingCode] from the phone's certificate and both
///    nonces.
///
/// An impostor between the two must present its own certificate, which changes
/// the code. Because the PC committed first, the impostor cannot search for
/// nonces that make the codes match, so it has a one in a million chance.
String pairingCommitment(String pcNonce) =>
    sha256.convert(utf8.encode('localfiles-commit-v1|$pcNonce')).toString();

String pairingCode({
  required String phoneFingerprint,
  required String pcNonce,
  required String phoneNonce,
}) {
  final digest = sha256
      .convert(
        utf8.encode(
          'localfiles-code-v1|$phoneFingerprint|$pcNonce|$phoneNonce',
        ),
      )
      .bytes;
  var value = 0;
  for (final byte in digest.take(6)) {
    value = value * 256 + byte;
  }
  return (value % 1000000).toString().padLeft(6, '0');
}

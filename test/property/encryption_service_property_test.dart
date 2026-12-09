import 'dart:typed_data';

import 'package:ghostcopy/services/impl/encryption_service.dart';
import 'package:glados/glados.dart';

final _config = ExploreConfig(numRuns: 120);

Generator<String> _unicodeString() {
  return any
      .listWithLengthInRange(0, 64, any.intInRange(0, 0xD7FF))
      .map(String.fromCharCodes);
}

Generator<Uint8List> _key32() {
  return any.listWithLength(32, any.intInRange(0, 255)).map(Uint8List.fromList);
}

Generator<Uint8List> _payloadBytes() {
  return any
      .listWithLengthInRange(0, 256, any.intInRange(0, 255))
      .map(Uint8List.fromList);
}

Uint8List _differentKey(Uint8List key) {
  final copy = Uint8List.fromList(key);
  copy[0] ^= 0xFF;
  return copy;
}

void main() {
  group('EncryptionService property tests', () {
    Glados2(_unicodeString(), _key32(), _config).test(
      '**Feature: ghostcopy, Property 10: encryptTextSync and decryptTextSync satisfy round-trip identity with randomized nonces**',
      (plaintext, key) {
        final cipher1 = encryptTextSync(plaintext, key);
        final cipher2 = encryptTextSync(plaintext, key);

        expect(decryptTextSync(cipher1, key), equals(plaintext));
        expect(decryptTextSync(cipher2, key), equals(plaintext));
        expect(
          cipher1,
          isNot(equals(cipher2)),
          reason: 'Fresh random nonces must produce distinct ciphertexts',
        );
      },
    );

    Glados2(_unicodeString(), _key32(), _config).test(
      '**Feature: ghostcopy, Property 11: decryptTextSync fails with EncryptionException under any wrong key**',
      (plaintext, key) {
        final cipher = encryptTextSync(plaintext, key);
        final wrongKey = _differentKey(key);

        expect(
          () => decryptTextSync(cipher, wrongKey),
          throwsA(isA<EncryptionException>()),
        );
      },
    );

    Glados2(_payloadBytes(), _key32(), _config).test(
      '**Feature: ghostcopy, Property 12: encryptFileBytesSync and decryptFileBytesSync satisfy identity and detect wrong keys or tampering**',
      (plain, key) {
        final cipher = encryptFileBytesSync(plain, key);
        expect(decryptFileBytesSync(cipher, key), equals(plain));

        final wrongKey = _differentKey(key);
        expect(
          () => decryptFileBytesSync(cipher, wrongKey),
          throwsA(isA<EncryptionException>()),
        );

        final tampered = Uint8List.fromList(cipher);
        tampered[tampered.length - 1] ^= 0x01;
        expect(
          () => decryptFileBytesSync(tampered, key),
          throwsA(isA<EncryptionException>()),
        );
      },
    );
  });
}

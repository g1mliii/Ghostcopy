import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/impl/encryption_service.dart';
import 'package:glados/glados.dart' hide expect, group, test;

/// At least the 100 runs CLAUDE.md asks of every property test.
final _explore = ExploreConfig(numRuns: 150);

/// A 32-byte AES-256 key from [seed]; distinct seeds give distinct keys.
Uint8List _key(int seed) => Uint8List.fromList(
  List.generate(32, (i) => (seed * 131 + i * 17 + (seed >> 8)) & 0xff),
);

/// Every Unicode scalar value, so text round-trips through UTF-8. A lone
/// surrogate does not: UTF-8 cannot represent one, utf8.encode writes U+FFFD
/// for it, and no layer (the clipboard, Postgres text) keeps it either.
final _scalar = any.oneOf([
  any.intInRange(0x20, 0x7f),
  any.intInRange(0, 0xd800),
  any.intInRange(0xe000, 0x110000),
]);

final _text = any.list(_scalar).map(String.fromCharCodes);

final _bytes = any.list(any.intInRange(0, 256)).map(Uint8List.fromList);

void main() {
  group('**Feature: ghostcopy, Property 2: text encryption round-trips**', () {
    Glados2(_text, any.positiveIntOrZero, _explore).test(
      'decrypt(encrypt(text, key), key) == text',
      (text, seed) {
        final key = _key(seed);
        expect(decryptTextSync(encryptTextSync(text, key), key), text);
      },
    );

    Glados2(_text, any.positiveIntOrZero, _explore).test(
      'the stored form is base64(IV):base64(ciphertext + tag)',
      (text, seed) {
        final stored = encryptTextSync(text, _key(seed));
        final parts = stored.split(':');
        expect(parts, hasLength(2));
        expect(base64Decode(parts[0]), hasLength(16));
        expect(
          base64Decode(parts[1]),
          hasLength(utf8.encode(text).length + 16),
        );
      },
    );
  });

  group('**Feature: ghostcopy, Property 3: the wrong key never decrypts**', () {
    Glados2(_text, any.positiveIntOrZero, _explore).test(
      'text sealed under one key fails under another',
      (text, seed) {
        final stored = encryptTextSync(text, _key(seed));
        expect(
          () => decryptTextSync(stored, _key(seed + 1)),
          throwsA(isA<EncryptionException>()),
        );
      },
    );

    Glados2(_bytes, any.positiveIntOrZero, _explore).test(
      'file bytes sealed under one key fail under another',
      (bytes, seed) {
        final stored = encryptFileBytesSync(bytes, _key(seed));
        expect(
          () => decryptFileBytesSync(stored, _key(seed + 1)),
          throwsA(isA<EncryptionException>()),
        );
      },
    );
  });

  group('**Feature: ghostcopy, Property 4: file encryption round-trips**', () {
    Glados2(_bytes, any.positiveIntOrZero, _explore).test(
      'decrypt(encrypt(bytes)) == bytes, at a flat 32 bytes of overhead',
      (bytes, seed) {
        final key = _key(seed);
        final stored = encryptFileBytesSync(bytes, key);
        expect(stored, hasLength(bytes.length + 32));
        expect(decryptFileBytesSync(stored, key), bytes);
      },
    );

    Glados3(
      _bytes,
      any.positiveIntOrZero,
      any.positiveIntOrZero,
      _explore,
    ).test('flipping any stored byte is detected', (bytes, seed, at) {
      final key = _key(seed);
      final stored = encryptFileBytesSync(bytes, key);
      stored[at % stored.length] ^= 0x01;
      expect(
        () => decryptFileBytesSync(stored, key),
        throwsA(isA<EncryptionException>()),
      );
    });
  });

  group('**Feature: ghostcopy, Property 5: malformed ciphertext is an '
      'EncryptionException, never a crash**', () {
    Glados2(any.letterOrDigits, any.positiveIntOrZero, _explore).test(
      'arbitrary text',
      (junk, seed) {
        for (final stored in [junk, '$junk:$junk', ':$junk', '$junk:']) {
          expect(
            () => decryptTextSync(stored, _key(seed)),
            throwsA(isA<EncryptionException>()),
          );
        }
      },
    );

    Glados2(_bytes, any.positiveIntOrZero, _explore).test('arbitrary bytes', (
      junk,
      seed,
    ) {
      expect(
        () => decryptFileBytesSync(junk, _key(seed)),
        throwsA(isA<EncryptionException>()),
      );
    });
  });
}

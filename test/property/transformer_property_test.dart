import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/impl/transformer_service.dart';
import 'package:ghostcopy/services/transformer_service.dart';
import 'package:glados/glados.dart' hide expect, group, test;

/// At least the 100 runs CLAUDE.md asks of every property test.
final _explore = ExploreConfig(numRuns: 150);

const _hexDigits = '0123456789abcdefABCDEF';

/// JSON values a clipboard plausibly holds: scalars, and objects and arrays
/// of them a couple of levels deep.
final Generator<Object?> _scalar = any.oneOf<Object?>([
  any.null_,
  any.bool,
  any.int,
  any.letterOrDigits,
  any.doubleInRange(-1000000, 1000000),
]);
final Generator<Object?> _shallow = any.oneOf<Object?>([
  _scalar,
  any.list(_scalar),
  any.map(any.letters, _scalar),
]);
final Generator<Object?> _container = any.oneOf<Object?>([
  any.list(_shallow),
  any.map(any.letterOrDigits, _shallow),
]);

/// An `exp` claim anywhere in a 64-bit int's range: a signed power of two
/// near any magnitude, nudged by a little. Plain `any.int` stays within a few
/// hundred of zero, and glados shrinks ints one step at a time, so a raw huge
/// value would take forever to shrink.
final _exp = any.combine3(
  any.intInRange(0, 63),
  any.intInRange(-1000, 1000),
  any.bool,
  (bits, nudge, negative) {
    final magnitude = (1 << bits) + nudge;
    return negative ? -magnitude : magnitude;
  },
);

String _base64Url(Object json) =>
    base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

/// A JWT whose payload carries [exp] when given, signed with junk: the
/// transformer only reads it, it never verifies.
String _jwt(Map<String, Object?> claims) =>
    '${_base64Url({'alg': 'HS256', 'typ': 'JWT'})}.'
    '${_base64Url(claims)}.c2lnbmF0dXJl';

void main() {
  final service = TransformerService();

  group(
    '**Feature: ghostcopy, Property 6: any JSON object or array is detected '
    'and prettified without changing its value**',
    () {
      Glados(_container, _explore).test('detect, then prettify', (value) async {
        final text = jsonEncode(value);
        // Detection only bothers with content of three characters or more.
        if (text.length < 3) return;
        final detected = await service.detectContentType(text);
        expect(detected.type, TransformerContentType.json, reason: text);

        final result = await service.transform(
          text,
          TransformerContentType.json,
        );
        expect(result.isSuccess, isTrue, reason: result.error);
        expect(jsonDecode(result.transformedContent!), value);
        // Prettifying is idempotent.
        final again = await service.transform(
          result.transformedContent!,
          TransformerContentType.json,
        );
        expect(again.transformedContent, result.transformedContent);
      });
    },
  );

  group('**Feature: ghostcopy, Property 7: JWT decoding never throws, whatever '
      'the claims**', () {
    Glados2(
      any.letterOrDigits,
      _exp,
      _explore,
    ).test('a token with any exp decodes to a preview', (subject, exp) async {
      final token = _jwt({'sub': subject, 'exp': exp});
      final detected = await service.detectContentType(token);
      expect(detected.type, TransformerContentType.jwt);

      final result = await service.transform(token, TransformerContentType.jwt);
      expect(result.error, isNull);
      expect(result.preview, contains('"exp": $exp'));
    });

    Glados(_container, _explore).test('a token with any payload', (
      payload,
    ) async {
      final token = _jwt({'data': payload});
      final result = await service.transform(token, TransformerContentType.jwt);
      expect(result.error, isNull);
      expect(result.preview, contains('No expiration'));
    });

    Glados(any.letterOrDigits, _explore).test(
      'a malformed token is an error result, not an exception',
      (junk) async {
        for (final token in [
          'eyJ$junk.eyJ$junk.$junk',
          '$junk.$junk',
          'eyJhbGciOiJIUzI1NiJ9.$junk.sig',
        ]) {
          final result = await service.transform(
            token,
            TransformerContentType.jwt,
          );
          expect(result.transformedContent, isNull);
        }
      },
    );
  });

  group('**Feature: ghostcopy, Property 8: hex colours are detected with their '
      'length**', () {
    Glados2(
      any.choose([3, 6, 8]),
      any.list(any.choose(_hexDigits.split(''))),
      _explore,
    ).test('#RGB, #RRGGBB and #RRGGBBAA', (length, digits) async {
      final hex = (digits.join() * 8).padRight(8, 'a').substring(0, length);
      final detected = await service.detectContentType('#$hex');
      expect(detected.type, TransformerContentType.hexColor);
      expect(detected.metadata, {'color': '#$hex', 'length': length});
    });
  });

  group('**Feature: ghostcopy, Property 9: detection never throws on arbitrary '
      'text**', () {
    Glados(
      any.stringOf('{}[]":,.#yJ0123456789abcdefABCDEF -_\n\t\\/'),
      _explore,
    ).test('any mix of JSON, JWT and hex syntax', (text) async {
      final detected = await service.detectContentType(text);
      if (detected.type == TransformerContentType.json) {
        // Detected as JSON means it parses.
        expect(() => jsonDecode(text), returnsNormally);
      }
    });
  });
}

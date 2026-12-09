import 'dart:convert';

import 'package:ghostcopy/services/impl/transformer_service.dart';
import 'package:ghostcopy/services/transformer_service.dart';
import 'package:glados/glados.dart';

final _config = ExploreConfig(numRuns: 120);

Generator<String> _arbitraryString() {
  return any
      .listWithLengthInRange(0, 64, any.intInRange(0, 0xD7FF))
      .map(String.fromCharCodes);
}

const _hexDigits = '0123456789abcdefABCDEF';
const _safeChars =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-';

Generator<String> _safeString({int min = 1, int max = 12}) {
  return any
      .listWithLengthInRange(min, max, any.choose(_safeChars.split('')))
      .map((chars) => chars.join());
}

Generator<Map<String, Object?>> _jsonObject() {
  return any.combine3(
    _safeString(max: 8),
    any.choose<Object?>(const [true, false, null, 0, 42, -7, 'hello', 'world']),
    any.listWithLengthInRange(0, 4, any.intInRange(-100, 100)),
    (key, value, numbers) => <String, Object?>{key: value, 'nums': numbers},
  );
}

Generator<String> _hexColor() {
  return any
      .choose(const [3, 6, 8])
      .bind(
        (len) => any
            .listWithLength(len, any.choose(_hexDigits.split('')))
            .map((digits) => '#${digits.join()}'),
      );
}

Generator<({String token, Map<String, Object?> payload})> _jwtToken() {
  return any.combine4(
    _safeString(),
    any.intInRange(1, 10000).map((offset) => 1700000000 + offset),
    any.choose<int?>(const [
      null,
      1700000000,
      1900000000,
      99999999999999,
      -99999999999999,
    ]),
    any.listWithLengthInRange(
      8,
      16,
      any.choose(_safeChars.replaceAll(' ', '').split('')),
    ),
    (sub, iat, exp, sigChars) {
      final header = <String, Object?>{'alg': 'HS256', 'typ': 'JWT'};
      final payload = <String, Object?>{'sub': sub, 'iat': iat, 'exp': ?exp};
      String encodePart(Map<String, Object?> map) =>
          base64Url.encode(utf8.encode(jsonEncode(map))).replaceAll('=', '');
      final token =
          '${encodePart(header)}.${encodePart(payload)}.${sigChars.join()}';
      return (token: token, payload: payload);
    },
  );
}

void main() {
  final service = TransformerService();

  group('TransformerService property tests', () {
    Glados(_arbitraryString(), _config).test(
      '**Feature: ghostcopy, Property 6: TransformerService.detectContentType never throws on arbitrary input**',
      (input) async {
        final result = await service.detectContentType(input);
        expect(TransformerContentType.values, contains(result.type));
      },
    );

    Glados(_jsonObject(), _config).test(
      '**Feature: ghostcopy, Property 7: Valid JSON objects are detected and prettify idempotently with semantic round-trip**',
      (map) async {
        final compact = jsonEncode(map);
        final detection = await service.detectContentType(compact);
        expect(detection.type, TransformerContentType.json);
        expect(detection.isTransformable, isTrue);

        final transformed = await service.transform(
          compact,
          TransformerContentType.json,
        );
        expect(transformed.isSuccess, isTrue, reason: transformed.error);
        expect(jsonDecode(transformed.transformedContent!), equals(map));

        final secondPass = await service.transform(
          transformed.transformedContent!,
          TransformerContentType.json,
        );
        expect(secondPass.isSuccess, isTrue);
        expect(secondPass.transformedContent, transformed.transformedContent);
      },
    );

    Glados(_jwtToken(), _config).test(
      '**Feature: ghostcopy, Property 8: Valid JWT tokens are detected and decoded to their original JSON payload**',
      (sample) async {
        final detection = await service.detectContentType(sample.token);
        expect(detection.type, TransformerContentType.jwt);

        final transformed = await service.transform(
          sample.token,
          TransformerContentType.jwt,
        );
        expect(transformed.error, isNull);
        expect(transformed.preview, isNotNull);
        final expectedPretty = const JsonEncoder.withIndent(
          '  ',
        ).convert(sample.payload);
        expect(transformed.preview, contains(expectedPretty));
      },
    );

    Glados(_hexColor(), _config).test(
      '**Feature: ghostcopy, Property 9: Valid 3-, 6-, and 8-digit hex colors are detected with accurate metadata**',
      (color) async {
        final detection = await service.detectContentType(color);
        expect(detection.type, TransformerContentType.hexColor);
        expect(detection.metadata?['color'], color);
        expect(detection.metadata?['length'], color.length - 1);
      },
    );
  });
}

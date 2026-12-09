import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/impl/transformer_service.dart';
import 'package:ghostcopy/services/transformer_service.dart';

import '../../support/jwt_fixture.dart';

void main() {
  final service = TransformerService();

  group('JWT expiration', () {
    // Found by test/property/transformer_property_test.dart: an exp past
    // DateTime's range threw a RangeError out of transform().
    for (final exp in [
      8796093022208,
      -8796093022208,
      8640000000001,
      9223372036854775807,
      -9223372036854775808,
    ]) {
      test('an exp of $exp is reported as invalid, not thrown', () async {
        final result = await service.transform(
          fakeJwt({'sub': 'u1', 'exp': exp}),
          TransformerContentType.jwt,
        );
        expect(result.error, isNull);
        expect(result.preview, contains('Invalid expiration timestamp'));
        expect(result.preview, contains('User ID: u1'));
      });
    }

    test('the edge of DateTime range still decodes', () async {
      final result = await service.transform(
        fakeJwt({'exp': 8640000000000}),
        TransformerContentType.jwt,
      );
      expect(result.preview, contains('Expires: 275760-09-13'));
    });
  });
}

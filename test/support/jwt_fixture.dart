import 'dart:convert';

/// An unsigned JWT carrying [claims], for tests of code that only reads
/// tokens and never verifies them. The signature segment is junk.
String fakeJwt(Map<String, Object?> claims) =>
    '${_segment({'alg': 'HS256', 'typ': 'JWT'})}.'
    '${_segment(claims)}.c2lnbmF0dXJl';

String _segment(Object json) =>
    base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

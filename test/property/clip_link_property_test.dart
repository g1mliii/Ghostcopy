import 'package:ghostcopy/models/clip_link.dart';
import 'package:glados/glados.dart';

final _config = ExploreConfig(numRuns: 120);

Generator<String> _arbitraryString() {
  return any
      .listWithLengthInRange(0, 64, any.intInRange(0, 0xD7FF))
      .map(String.fromCharCodes);
}

const _hostChars = 'abcdefghijklmnopqrstuvwxyz0123456789';
const _pathChars = 'abcdefghijklmnopqrstuvwxyz0123456789-_';
const _emailLocalChars = 'abcdefghijklmnopqrstuvwxyz0123456789._+-';
const _tlds = ['com', 'org', 'net', 'io', 'dev', 'app', 'co', 'de', 'uk'];
const _dangerousSchemes = [
  'javascript',
  'file',
  'data',
  'vbscript',
  'intent',
  'ms-msdt',
  'shortcuts',
  'steam',
  'raycast',
];
const _adversarialPrefixes = [
  '',
  'http://',
  'https://',
  'www.',
  'mailto:',
  'tel:',
  'geo:',
  'sgnl://signal.me/#',
  'sgnl://signal.group/#',
  'obsidian://open?',
  'vscode://file/',
  'spotify:',
  'zoommtg://zoom.us/join?',
  'javascript:',
];

Generator<String> _nonEmptyFrom(String alphabet, {int maxLen = 16}) {
  return any
      .listWithLengthInRange(1, maxLen, any.choose(alphabet.split('')))
      .map((chars) => chars.join());
}

Generator<String> _safeHost() {
  return any.combine2(
    _nonEmptyFrom(_hostChars, maxLen: 12),
    any.choose(_tlds),
    (label, tld) => '$label.$tld',
  );
}

Generator<String> _safeHttpUrl() {
  return any.combine4(
    any.choose(const ['http', 'https']),
    _safeHost(),
    any.listWithLengthInRange(0, 3, _nonEmptyFrom(_pathChars, maxLen: 10)),
    any.bool,
    (scheme, host, segments, withQuery) {
      final path = segments.isEmpty ? '' : '/${segments.join('/')}';
      final query = withQuery ? '?k=v' : '';
      return '$scheme://$host$path$query';
    },
  );
}

Generator<String> _validEmail() {
  return any.combine3(
    _nonEmptyFrom('abcdefghijklmnopqrstuvwxyz0123456789', maxLen: 10),
    _nonEmptyFrom(
      _emailLocalChars,
      maxLen: 6,
    ).map((s) => s.replaceAll('..', 'a').replaceAll(RegExp(r'^\.|\.$'), 'a')),
    _safeHost(),
    (head, tail, host) => '$head$tail@$host',
  );
}

Generator<String> _adversarialInput() {
  return any.combine3(
    any.choose(_adversarialPrefixes),
    any.letterOrDigits,
    any.choose(const [
      '',
      '%FF',
      '%zz',
      '%',
      '/%2e%2e/',
      ' ',
      '\n123 Main St',
      ';ext=123',
      '?x=1&y=%FF',
      '#%zz',
      '   ',
    ]),
    (prefix, body, suffix) => '$prefix$body$suffix',
  );
}

void main() {
  group('ClipLink property tests', () {
    Glados(_arbitraryString(), _config).test(
      '**Feature: ghostcopy, Property 1: ClipLink.detect never throws on arbitrary strings**',
      (input) {
        final result = ClipLink.detect(input);
        if (result != null) {
          expect(result.label, isNotEmpty);
          expect(result.uri.toString(), isNotEmpty);
        }
      },
    );

    Glados(_adversarialInput(), _config).test(
      '**Feature: ghostcopy, Property 2: ClipLink.detect never throws on adversarial scheme and percent-encoded inputs**',
      (input) {
        final result = ClipLink.detect(input);
        if (result != null) {
          expect(result.label, isNotEmpty);
        }
      },
    );

    Glados(_safeHttpUrl(), _config).test(
      '**Feature: ghostcopy, Property 3: ClipLink.detect trims whitespace invariantly and is idempotent on web URLs**',
      (url) {
        final direct = ClipLink.detect(url);
        expect(direct, isNotNull, reason: 'Expected $url to be detected');
        expect(direct!.kind, ClipLinkKind.web);

        final padded = ClipLink.detect('  \t$url\r\n  ');
        expect(padded, isNotNull);
        expect(padded!.kind, direct.kind);
        expect(padded.uri, direct.uri);
        expect(padded.label, direct.label);
        expect(padded.service, direct.service);

        final redetected = ClipLink.detect(direct.uri.toString());
        expect(redetected, isNotNull);
        expect(redetected!.kind, direct.kind);
        expect(redetected.uri, direct.uri);
        expect(redetected.label, direct.label);
      },
    );

    Glados(_validEmail(), _config).test(
      '**Feature: ghostcopy, Property 4: ClipLink.detect round-trips valid email addresses through mailto URIs**',
      (email) {
        final direct = ClipLink.detect(email);
        expect(direct, isNotNull, reason: 'Expected $email to be detected');
        expect(direct!.kind, ClipLinkKind.email);
        expect(direct.label, email);
        expect(direct.uri.scheme, 'mailto');

        final fromMailto = ClipLink.detect(direct.uri.toString());
        expect(fromMailto, isNotNull);
        expect(fromMailto!.kind, ClipLinkKind.email);
        expect(fromMailto.label, email);
      },
    );

    Glados2(
      any.choose(_dangerousSchemes),
      _nonEmptyFrom(_pathChars, maxLen: 20),
      _config,
    ).test(
      '**Feature: ghostcopy, Property 5: ClipLink.detect rejects disallowed and dangerous URI schemes**',
      (scheme, payload) {
        final input = '$scheme://$payload';
        expect(
          ClipLink.detect(input),
          isNull,
          reason: 'Disallowed scheme $input must never be detected as a link',
        );
      },
    );
  });
}

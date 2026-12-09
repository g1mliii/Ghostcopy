import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/models/clip_link.dart';
import 'package:glados/glados.dart' hide expect, group, test;

/// At least the 100 runs CLAUDE.md asks of every property test; more here,
/// because the parser has many branches for random text to find.
final _explore = ExploreConfig(numRuns: 400);

/// Openings that steer detect() into each of its branches.
const _prefixes = [
  '',
  'https://',
  'http://',
  'HTTPS://',
  'www.',
  'tel:',
  'tel:+',
  'mailto:',
  'geo:',
  'obsidian://',
  'zoommtg://',
  'spotify:',
  'vscode://file/',
  'localhost:',
  '127.0.0.1:',
  '+44 (0)',
  '1Z',
  'https://maps.google.com/?q=',
  'https://www.youtube.com/watch?v=',
  'https://zoom.us/j/',
  'https://meet.google.com/',
  'https://twitch.tv/',
  'https://vimeo.com/',
];

/// URL and address syntax, digits, letters, spaces, and a few characters
/// outside ASCII - the material every branch of the parser reads.
const _alphabet = '%:/?#@.-_=&;+(),~[]* 0123456789abcxyzXYZ\nAéü中 ';

final _clip = any.combine2(
  any.choose(_prefixes),
  any.stringOf(_alphabet),
  (prefix, body) => '$prefix$body',
);

/// What two detections must agree on to count as the same link.
String? _describe(ClipLink? link) => link == null
    ? null
    : '${link.kind} ${link.service} ${link.uri} ${link.label}';

void main() {
  group(
    '**Feature: ghostcopy, Property 10: ClipLink.detect never throws**',
    () {
      // It runs while a history row builds, so anything it throws replaces
      // that row with an error on every device the clip synced to.
      Glados(_clip, _explore).test('on link-shaped text', (clip) {
        expect(() => ClipLink.detect(clip), returnsNormally, reason: clip);
      });

      Glados(any.stringOf(_alphabet), _explore).test('on arbitrary text', (
        clip,
      ) {
        expect(() => ClipLink.detect(clip), returnsNormally, reason: clip);
      });
    },
  );

  group('**Feature: ghostcopy, Property 11: surrounding whitespace does not '
      'change what a clip is**', () {
    Glados2(_clip, any.choose([' ', '\n', '\t', '  \n ']), _explore).test(
      'padded and bare detect alike',
      (clip, pad) {
        expect(
          _describe(ClipLink.detect('$pad$clip$pad')),
          _describe(ClipLink.detect(clip)),
          reason: clip,
        );
      },
    );
  });

  group(
    '**Feature: ghostcopy, Property 12: a detected web link is stable**',
    () {
      // The link the row opens, copied again and sent on, is the same link.
      Glados(_clip, _explore).test('detect(link.uri) is the same link', (clip) {
        final link = ClipLink.detect(clip);
        if (link == null || link.kind != ClipLinkKind.web) return;
        final again = ClipLink.detect(link.uri.toString());
        expect(again?.kind, ClipLinkKind.web, reason: clip);
        expect(again?.uri, link.uri, reason: clip);
      });
    },
  );

  group(
    '**Feature: ghostcopy, Property 13: nothing past maxLength is a link**',
    () {
      Glados2(any.choose(_prefixes), any.intInRange(1, 64), _explore).test(
        'an over-long clip stays text',
        (prefix, extra) {
          final clip = prefix.padRight(ClipLink.maxLength + extra, 'a');
          expect(ClipLink.detect(clip), isNull);
        },
      );
    },
  );
}

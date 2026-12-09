import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/clipboard_service.dart';

void main() {
  final bytes = Uint8List.fromList([1, 2, 3]);
  final none = Uint8List(0);

  test('each kind answers the old getters as before', () {
    const empty = ClipboardContent.empty();
    expect(empty, isA<EmptyClipboardContent>());
    expect((empty.isEmpty, empty.readFailed), (true, false));

    const unavailable = ClipboardContent.unavailable();
    expect((unavailable.isEmpty, unavailable.readFailed), (true, true));

    const text = ClipboardContent.text('hi');
    expect((text.text, text.hasText, text.hasHtml), ('hi', true, false));

    // HTML doubles as its own plain text.
    const html = ClipboardContent.html('<b>hi</b>');
    expect(
      (html.text, html.html, html.hasText),
      ('<b>hi</b>', '<b>hi</b>', true),
    );

    final image = ClipboardContent.image(bytes, 'image/png');
    expect(
      (image.imageBytes, image.mimeType, image.hasImage),
      (bytes, 'image/png', true),
    );
    expect(image.fileBytes, isNull);

    final file = ClipboardContent.file(bytes, 'a.pdf');
    expect(
      (file.fileBytes, file.filename, file.mimeType),
      (bytes, 'a.pdf', null),
    );
  });

  test('a kind holding nothing is empty, as before', () {
    expect(const ClipboardContent.text('').isEmpty, isTrue);
    expect(ClipboardContent.image(none, 'image/png').isEmpty, isTrue);
    expect(ClipboardContent.file(none, 'a').isEmpty, isTrue);
  });

  test('toString describes each kind without its content', () {
    expect(
      '${const ClipboardContent.text('secret')}',
      'ClipboardContent(text: 6 chars)',
    );
    expect(
      '${const ClipboardContent.html('<p>x</p>')}',
      'ClipboardContent(html: 8 chars)',
    );
    expect(
      '${ClipboardContent.image(bytes, 'image/png')}',
      'ClipboardContent(image: 3 bytes, image/png)',
    );
    expect(
      '${ClipboardContent.file(bytes, 'a.pdf', 'application/pdf')}',
      'ClipboardContent(file: a.pdf, 3 bytes, application/pdf)',
    );
    expect(
      '${const ClipboardContent.unavailable()}',
      'ClipboardContent(unavailable)',
    );
    expect('${const ClipboardContent.text('')}', 'ClipboardContent(empty)');
  });
}

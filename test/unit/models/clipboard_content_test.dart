import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/services/clipboard_service.dart';

String _describeExhaustively(ClipboardContent content) {
  return switch (content) {
    EmptyClipboardContent() => 'empty',
    UnavailableClipboardContent() => 'unavailable',
    TextClipboardContent(:final text) => 'text:$text',
    HtmlClipboardContent(:final html) => 'html:$html',
    ImageClipboardContent(:final mimeType, :final imageBytes) =>
      'image:$mimeType:${imageBytes.length}',
    FileClipboardContent(:final filename, :final fileBytes) =>
      'file:$filename:${fileBytes.length}',
  };
}

void main() {
  group('ClipboardContent sealed hierarchy', () {
    test('constructs distinct sealed subtypes and preserves helpers', () {
      const empty = ClipboardContent.empty();
      const unavailable = ClipboardContent.unavailable();
      final text = ClipboardContent.text('hello');
      final html = ClipboardContent.html('<b>hi</b>');
      final image = ClipboardContent.image(
        Uint8List.fromList([1, 2, 3]),
        'image/png',
      );
      final file = ClipboardContent.file(
        Uint8List.fromList([4, 5]),
        'notes.txt',
        'text/plain',
      );

      expect(empty, isA<EmptyClipboardContent>());
      expect(empty.isEmpty, isTrue);
      expect(empty.readFailed, isFalse);

      expect(unavailable, isA<UnavailableClipboardContent>());
      expect(unavailable.isEmpty, isTrue);
      expect(unavailable.readFailed, isTrue);

      expect(text, isA<TextClipboardContent>());
      expect(text.hasText, isTrue);
      expect(text.isEmpty, isFalse);

      expect(html, isA<HtmlClipboardContent>());
      expect(html.hasHtml, isTrue);
      expect(html.hasText, isTrue);
      expect(html.text, '<b>hi</b>');

      expect(image, isA<ImageClipboardContent>());
      expect(image.hasImage, isTrue);
      expect(image.mimeType, 'image/png');

      expect(file, isA<FileClipboardContent>());
      expect(file.hasFile, isTrue);
      expect(file.filename, 'notes.txt');
      expect(file.mimeType, 'text/plain');

      expect(_describeExhaustively(empty), 'empty');
      expect(_describeExhaustively(unavailable), 'unavailable');
      expect(_describeExhaustively(text), 'text:hello');
      expect(_describeExhaustively(html), 'html:<b>hi</b>');
      expect(_describeExhaustively(image), 'image:image/png:3');
      expect(_describeExhaustively(file), 'file:notes.txt:2');
    });

    test('toString matches each variant including empty payloads', () {
      expect(
        const ClipboardContent.empty().toString(),
        'ClipboardContent(empty)',
      );
      expect(
        const ClipboardContent.unavailable().toString(),
        'ClipboardContent(unavailable)',
      );
      expect(ClipboardContent.text('').toString(), 'ClipboardContent(empty)');
      expect(
        ClipboardContent.text('abc').toString(),
        'ClipboardContent(text: 3 chars)',
      );
      expect(
        ClipboardContent.html('<p>a</p>').toString(),
        'ClipboardContent(html: 8 chars)',
      );
      expect(
        ClipboardContent.image(Uint8List(4), 'image/png').toString(),
        'ClipboardContent(image: 4 bytes, image/png)',
      );
      expect(
        ClipboardContent.file(
          Uint8List(5),
          'a.bin',
          'application/octet-stream',
        ).toString(),
        'ClipboardContent(file: a.bin, 5 bytes, application/octet-stream)',
      );
    });
  });
}

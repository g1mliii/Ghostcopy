import 'dart:io';
import 'dart:typed_data';

export 'impl/clipboard_service.dart';

/// What was read from, or is about to be written to, the clipboard.
///
/// A sealed family, so code that must handle every kind - hashing, writing,
/// describing - can `switch` over it exhaustively and the analyzer reports a
/// kind it forgot. The named constructors and the nullable getters below are
/// kept for the many call sites that only ask "is there text?".
sealed class ClipboardContent {
  const ClipboardContent();

  /// Create empty clipboard content
  const factory ClipboardContent.empty() = EmptyClipboardContent;

  /// Nothing was read because reading failed - on Windows, typically another
  /// process holding the clipboard open. Empty to every caller, but unlike
  /// [ClipboardContent.empty] the same clipboard may read fine a moment later.
  const factory ClipboardContent.unavailable() = UnavailableClipboardContent;

  /// Create text-only clipboard content from [text].
  const factory ClipboardContent.text(String text) = TextClipboardContent;

  /// Create HTML clipboard content from [html], which is also its plain text
  /// fallback.
  const factory ClipboardContent.html(String html) = HtmlClipboardContent;

  /// Create image clipboard content: [bytes] encoded as [mimeType].
  const factory ClipboardContent.image(Uint8List bytes, String mimeType) =
      ImageClipboardContent;

  /// Create file clipboard content: [bytes] of the file named [filename],
  /// with its [mimeType] when known.
  const factory ClipboardContent.file(
    Uint8List bytes,
    String filename, [
    String? mimeType,
  ]) = FileClipboardContent;

  String? get text => null;
  String? get html => null;
  Uint8List? get imageBytes => null;
  Uint8List? get fileBytes => null;
  String? get filename => null;
  String? get mimeType => null;

  /// See [ClipboardContent.unavailable].
  bool get readFailed => false;

  bool get hasText => text?.isNotEmpty ?? false;
  bool get hasHtml => html?.isNotEmpty ?? false;
  bool get hasImage => imageBytes?.isNotEmpty ?? false;
  bool get hasFile => fileBytes?.isNotEmpty ?? false;
  bool get isEmpty => !hasText && !hasHtml && !hasImage && !hasFile;

  @override
  String toString() => switch (this) {
    FileClipboardContent(:final bytes, :final filename, :final mimeType)
        when bytes.isNotEmpty =>
      'ClipboardContent(file: $filename, ${bytes.length} bytes, $mimeType)',
    ImageClipboardContent(:final bytes, :final mimeType)
        when bytes.isNotEmpty =>
      'ClipboardContent(image: ${bytes.length} bytes, $mimeType)',
    HtmlClipboardContent(:final html) when html.isNotEmpty =>
      'ClipboardContent(html: ${html.length} chars)',
    TextClipboardContent(:final text) when text.isNotEmpty =>
      'ClipboardContent(text: ${text.length} chars)',
    UnavailableClipboardContent() => 'ClipboardContent(unavailable)',
    EmptyClipboardContent() ||
    TextClipboardContent() ||
    HtmlClipboardContent() ||
    ImageClipboardContent() ||
    FileClipboardContent() => 'ClipboardContent(empty)',
  };
}

/// Nothing on the clipboard.
final class EmptyClipboardContent extends ClipboardContent {
  const EmptyClipboardContent();
}

/// The clipboard could not be read this time; see
/// [ClipboardContent.unavailable].
final class UnavailableClipboardContent extends ClipboardContent {
  const UnavailableClipboardContent();

  @override
  bool get readFailed => true;
}

/// Plain [text].
final class TextClipboardContent extends ClipboardContent {
  const TextClipboardContent(this.text);

  @override
  final String text;
}

/// [html], which doubles as its own plain-text form.
final class HtmlClipboardContent extends ClipboardContent {
  const HtmlClipboardContent(this.html);

  @override
  final String html;

  @override
  String get text => html;
}

/// An image: [bytes] encoded as [mimeType].
final class ImageClipboardContent extends ClipboardContent {
  const ImageClipboardContent(this.bytes, this.mimeType);

  final Uint8List bytes;

  @override
  final String mimeType;

  @override
  Uint8List get imageBytes => bytes;
}

/// A file: its [bytes], [filename] and, when known, [mimeType].
final class FileClipboardContent extends ClipboardContent {
  const FileClipboardContent(this.bytes, this.filename, [this.mimeType]);

  final Uint8List bytes;

  @override
  final String filename;

  @override
  final String? mimeType;

  @override
  Uint8List get fileBytes => bytes;
}

/// Abstract interface for clipboard operations
abstract class IClipboardService {
  /// Read clipboard content (file, image, HTML, or text)
  ///
  /// Priority: File > Image > HTML > Text
  /// Returns ClipboardContent with available formats. Never throws: a failed
  /// read returns [ClipboardContent.unavailable].
  Future<ClipboardContent> read();

  /// Write plain text to clipboard
  Future<void> writeText(String text);

  /// Write HTML to clipboard (with plain text fallback)
  Future<void> writeHtml(String html);

  /// Write image to clipboard
  Future<void> writeImage(Uint8List bytes);

  /// Write file path to clipboard (Windows/macOS file URI)
  ///
  /// Note: This writes the file path, not the file content
  /// Used for auto-receive to copy downloaded files
  Future<void> writeFilePath(String filePath);

  /// Write bytes to a temporary file and return the file
  /// Used for sharing files/images via native share sheet
  Future<File> writeTempFile(Uint8List bytes, String filename);

  /// Clear the clipboard
  Future<void> clear();
}

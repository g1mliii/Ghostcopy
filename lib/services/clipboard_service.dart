import 'dart:io';
import 'dart:typed_data';

export 'impl/clipboard_service.dart';

/// Clipboard content wrapper supporting text, HTML, images, files, empty,
/// and unavailable (read-failed) states.
sealed class ClipboardContent {
  const ClipboardContent();

  /// Create empty clipboard content.
  const factory ClipboardContent.empty() = EmptyClipboardContent;

  /// Nothing was read because reading failed - on Windows, typically another
  /// process holding the clipboard open. Empty to every caller, but unlike
  /// [ClipboardContent.empty] the same clipboard may read fine a moment later.
  const factory ClipboardContent.unavailable() = UnavailableClipboardContent;

  /// Create text-only clipboard content with [text].
  factory ClipboardContent.text(String text) = TextClipboardContent;

  /// Create HTML clipboard content from [html] (with plain text fallback).
  factory ClipboardContent.html(String html) = HtmlClipboardContent;

  /// Create image clipboard content with [bytes] and [mimeType].
  factory ClipboardContent.image(Uint8List bytes, String mimeType) =
      ImageClipboardContent;

  /// Create file clipboard content with [bytes], [filename], and optional
  /// [mimeType].
  factory ClipboardContent.file(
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

  bool get hasText => text != null && text!.isNotEmpty;
  bool get hasHtml => html != null && html!.isNotEmpty;
  bool get hasImage => imageBytes != null && imageBytes!.isNotEmpty;
  bool get hasFile => fileBytes != null && fileBytes!.isNotEmpty;
  bool get isEmpty => !hasText && !hasHtml && !hasImage && !hasFile;

  @override
  String toString() => switch (this) {
    FileClipboardContent(:final filename, :final fileBytes, :final mimeType)
        when fileBytes.isNotEmpty =>
      'ClipboardContent(file: $filename, ${fileBytes.length} bytes, $mimeType)',
    ImageClipboardContent(:final imageBytes, :final mimeType)
        when imageBytes.isNotEmpty =>
      'ClipboardContent(image: ${imageBytes.length} bytes, $mimeType)',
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

/// Clipboard had no readable content.
final class EmptyClipboardContent extends ClipboardContent {
  const EmptyClipboardContent();
}

/// Clipboard read failed (e.g. another process temporarily held the clipboard).
final class UnavailableClipboardContent extends ClipboardContent {
  const UnavailableClipboardContent();

  @override
  bool get readFailed => true;
}

/// Plain-text clipboard content.
final class TextClipboardContent extends ClipboardContent {
  /// Creates plain-text content holding [text].
  const TextClipboardContent(this.text);

  @override
  final String text;
}

/// HTML clipboard content with plain-text fallback.
final class HtmlClipboardContent extends ClipboardContent {
  /// Creates HTML content holding [html].
  const HtmlClipboardContent(this.html);

  @override
  final String html;

  @override
  String get text => html;
}

/// Image clipboard content.
final class ImageClipboardContent extends ClipboardContent {
  /// Creates image content holding [imageBytes] and [mimeType].
  const ImageClipboardContent(this.imageBytes, this.mimeType);

  @override
  final Uint8List imageBytes;

  @override
  final String mimeType;
}

/// File clipboard content.
final class FileClipboardContent extends ClipboardContent {
  /// Creates file content holding [fileBytes], [filename], and optional
  /// [mimeType].
  const FileClipboardContent(this.fileBytes, this.filename, [this.mimeType]);

  @override
  final Uint8List fileBytes;

  @override
  final String filename;

  @override
  final String? mimeType;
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

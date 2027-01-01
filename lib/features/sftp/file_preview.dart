import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../core/errors/app_exception.dart';
import '../../core/utilities/format.dart';
import 'file_source.dart';
import 'file_sort.dart';
import 'folder_walk.dart';

/// What a preview of a file shows.
sealed class FilePreview {
  const FilePreview();
}

/// The start of a text file, or all of it.
class TextPreview extends FilePreview {
  const TextPreview(this.text, {required this.cut});
  final String text;

  /// The file goes on after [text].
  final bool cut;
}

/// A picture, already scaled down to a size that is safe to draw.
class ImagePreview extends FilePreview {
  const ImagePreview(this.image, {required this.width, required this.height});
  final ui.Image image;

  /// The picture's own size in pixels.
  final int width;
  final int height;
}

/// Nothing to show, and why.
class NoPreview extends FilePreview {
  const NoPreview(this.reason);
  final String reason;
}

/// How much is read, at most, to preview a file.
abstract final class PreviewLimits {
  static const text = 1024 * 1024;
  static const imageBytes = 10 * 1024 * 1024;

  /// A small file can hold an enormous picture; the size it unpacks to
  /// decides whether it is opened at all.
  static const imagePixels = 50 * 1000 * 1000;

  /// The longer side of the picture as decoded.
  static const shownSide = 1600;
}

const _imageTypes = {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp'};

/// Reads enough of the file at [path] to preview it, and no more.
Future<FilePreview> loadPreview(FileSource source, FileEntry entry, {SizeCancellation? cancel}) async {
  if (_imageTypes.contains(fileType(entry))) {
    // The size of what is there now; for a link, of its target.
    final size = (await source.stat(entry.path)).size;
    if (size != null && size > PreviewLimits.imageBytes) {
      return NoPreview(
        'This picture is ${formatBytes(size)}. Pictures up to ${formatBytes(PreviewLimits.imageBytes)} are shown here; '
        'transfer it to open it.',
      );
    }
    final bytes = await source.read(entry.path, limit: PreviewLimits.imageBytes + 1, cancel: cancel);
    if (bytes.length > PreviewLimits.imageBytes) return const NoPreview('This picture is too large to show here.');
    final image = await _decode(bytes);
    if (image != null) return image;
    // Not a picture after all: perhaps an error page saved under its name.
    return textPreview(
      bytes.length > PreviewLimits.text ? Uint8List.sublistView(bytes, 0, PreviewLimits.text) : bytes,
      cut: bytes.length > PreviewLimits.text,
    );
  }
  final bytes = await source.read(entry.path, limit: PreviewLimits.text + 1, cancel: cancel);
  final cut = bytes.length > PreviewLimits.text;
  return textPreview(cut ? Uint8List.sublistView(bytes, 0, PreviewLimits.text) : bytes, cut: cut);
}

/// [bytes] as text, unless they are something else. With [cut], a character
/// split by the cut is left out rather than shown broken.
FilePreview textPreview(Uint8List bytes, {required bool cut}) {
  if (bytes.isEmpty) return const NoPreview('This file is empty.');
  if (bytes.contains(0)) return const NoPreview('This file is not text, so there is nothing to show here.');
  var end = bytes.length;
  if (cut) {
    // Back to the start of the last character, at most three bytes away.
    var start = end - 1;
    while (start > 0 && end - start < 4 && bytes[start] & 0xC0 == 0x80) {
      start--;
    }
    if (bytes[start] >= 0xC0) end = start;
  }
  final part = Uint8List.sublistView(bytes, 0, end);
  String text;
  try {
    text = utf8.decode(part);
  } on FormatException {
    // Older files are often in Latin-1, where every byte is a character;
    // many control characters mean it is no text in any encoding.
    final odd = part.where((b) => b < 0x20 && b != 9 && b != 10 && b != 12 && b != 13 && b != 27).length;
    if (odd * 50 > part.length) return const NoPreview('This file is not text, so there is nothing to show here.');
    text = latin1.decode(part);
  }
  // Line by line, so that only the line ends survive of what controls the
  // way text is drawn.
  final lines = [for (final l in const LineSplitter().convert(text)) printable(l.replaceAll('\t', '    '))];
  return TextPreview(lines.join('\n'), cut: cut);
}

/// The picture in [bytes], or null when they are not one.
Future<FilePreview?> _decode(Uint8List bytes) async {
  if (bytes.isEmpty) return const NoPreview('This file is empty.');
  final ui.ImageDescriptor about;
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    about = await ui.ImageDescriptor.encoded(buffer);
  } on Object {
    buffer.dispose();
    return null;
  }
  try {
    final width = about.width;
    final height = about.height;
    if (width * height > PreviewLimits.imagePixels) {
      return NoPreview('This picture is $width × $height pixels, too large to show here.');
    }
    final longer = width > height ? width : height;
    final scale = longer > PreviewLimits.shownSide ? PreviewLimits.shownSide / longer : 1.0;
    final codec = await about.instantiateCodec(
      targetWidth: (width * scale).round().clamp(1, width),
      targetHeight: (height * scale).round().clamp(1, height),
    );
    try {
      final frame = await codec.getNextFrame();
      return ImagePreview(frame.image, width: width, height: height);
    } finally {
      codec.dispose();
    }
  } on Object catch (e) {
    throw AppException(FailureKind.validation, 'This picture could not be opened; it may be damaged.', cause: e);
  } finally {
    about.dispose();
    buffer.dispose();
  }
}

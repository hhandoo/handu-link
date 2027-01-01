import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../domain/entities/transfer.dart';

/// The name a file has while it is being copied: beside its destination, so
/// that putting it in place is a rename, and unlike any name a user chooses.
/// It holds the transfer's id and the file's number in it, so a partial file
/// is found again after a crash, two transfers never share one, and a file
/// that merely looks alike is never taken for one.
abstract final class TransferPartial {
  static const suffix = 'handulink-part';
  static const _backupSuffix = 'handulink-old';

  /// The longest name common file systems take, in bytes.
  static const _maxName = 255;

  static String nameFor(TransferFileId file, String target) => _name(file, target, suffix);

  /// The name the file being replaced has for the moment between two
  /// renames, on servers that cannot replace in one step.
  static String backupNameFor(TransferFileId file, String target) => _name(file, target, _backupSuffix);

  static String _name(TransferFileId file, String target, String suffix) {
    final (id, seq) = file;
    final short = id.replaceAll('-', '');
    final tail = '.${short.substring(0, short.length < 12 ? short.length : 12)}-$seq.$suffix';
    return '.${_truncate(target, _maxName - 1 - tail.length)}$tail';
  }

  /// As much of [name] as fits in [bytes] of UTF-8 without splitting a
  /// character.
  static String _truncate(String name, int bytes) {
    if (utf8.encode(name).length <= bytes) return name;
    final out = StringBuffer();
    var used = 0;
    for (final rune in name.runes) {
      used += rune < 0x80 ? 1 : (rune < 0x800 ? 2 : (rune < 0x10000 ? 3 : 4));
      if (used > bytes) break;
      out.writeCharCode(rune);
    }
    return out.toString();
  }

  /// Whether [name] is one of these, of any transfer.
  static bool isPartial(String name) =>
      name.startsWith('.') && (name.endsWith('.$suffix') || name.endsWith('.$_backupSuffix'));
}

/// A transfer's id and the number of a file in it.
typedef TransferFileId = (String id, int seq);

/// The part of a partial file that is compared with its source before
/// copying goes on: its last bytes, up to 64 KiB.
const transferTailLength = 64 * 1024;

/// Reads [length] bytes of [file] from [offset]; fewer at its end.
Future<Uint8List> readLocalRange(RandomAccessFile file, int offset, int length) async {
  await file.setPosition(offset);
  final out = BytesBuilder(copy: false);
  while (out.length < length) {
    final chunk = await file.read(length - out.length);
    if (chunk.isEmpty) break;
    out.add(chunk);
  }
  return out.takeBytes();
}

bool sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Seconds since the epoch, as SFTP has them.
int epochSeconds(DateTime t) => (t.millisecondsSinceEpoch / 1000).floor();

/// Joins the parts of a [TransferFile.path] to [root] with [context].
String joinTransferPath(p.Context context, String root, String path) =>
    path.isEmpty ? root : context.joinAll([root, ...path.split('/')]);

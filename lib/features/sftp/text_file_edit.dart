import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/digests/sha256.dart';
import 'package:uuid/uuid.dart';

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../core/security/private_files.dart';
import '../../core/utilities/format.dart';
import 'file_source.dart';
import 'remote_fs.dart';
import 'text_content.dart';
import 'transfer_partial.dart';

final _log = Logger('sftp.edit');

/// Why a file cannot simply be replaced by its new version.
enum SaveHurdle {
  /// The file has other names (hard links), which a replacement would leave
  /// with the old text.
  hardLinked,

  /// The folder takes no new files, but the file can be written.
  folder,

  /// A replacement would have another owner, group or permissions.
  ownership,
}

/// How to save over a [SaveHurdle].
enum SaveWay { inPlace, replace }

/// Asks the user how to go on; null to leave the file as it is.
typedef AskSaveWay = Future<SaveWay?> Function(SaveHurdle hurdle);

/// The file is no longer the one that was opened.
class EditConflict implements Exception {
  const EditConflict({this.seen, this.interrupted = false});

  /// The checksum of what is there now; null when nothing is.
  final String? seen;

  /// The last save stopped while it wrote into the file itself.
  final bool interrupted;

  bool get isGone => seen == null;

  @override
  String toString() => 'The file changed since it was opened';
}

/// The file as a save found it, the checksum of its content, and how much of
/// it was read for that.
typedef _Seen = (EditedFile file, String digest, int limit);

/// One text file being edited: where it is and what was last read from or
/// written to it. Its text is only held in memory, never in a file on this
/// computer other than the one edited. The source is given to each call, as
/// a lost connection is followed by a new one.
class TextFileEdit {
  TextFileEdit._(this._path, this.content, this._known, this._sha);

  String _path;

  /// The path the user opened, or saved under since; perhaps a link.
  String get path => _path;

  /// The file as last read.
  TextContent content;

  /// What the file was like when last read or saved.
  EditedFile _known;
  String _sha;

  /// The file behind [path].
  String get target => _known.path;

  /// Nobody may write to it, as its permissions say.
  bool get isReadOnly => _known.isReadOnly;

  /// Names this editor's temporary files, so a save finds what an earlier
  /// one had to leave when its connection dropped.
  final _id = const Uuid().v4();

  Future<int?>? _links;
  bool _interrupted = false;

  /// A save stopped while it wrote into the file itself, so the file may be
  /// incomplete.
  bool get isInterrupted => _interrupted;

  /// The temporary files made, until they are known to be gone.
  final _temps = <String>{};

  /// The old version while it is put aside, on servers that cannot replace a
  /// file in one step, and the path it belongs at.
  (String backup, String real)? _aside;

  /// The name the old version may have on the server, when the last save was
  /// cut off before it was back in its place.
  String? get asideAt => _aside?.$1;

  /// Reads the file at [path]. Throws [NotEditable] when it is no UTF-8 text
  /// of at most [TextContent.maxBytes].
  static Future<TextFileEdit> open(FileSource source, String path) async {
    final place = _Place.of(source);
    final (known, bytes, content) = await _read(place, source, path);
    return TextFileEdit._(path, content, known, _digest(bytes)).._countLinks(place);
  }

  /// Reads the file again; the text replaces [content].
  Future<void> reload(FileSource source) async {
    final (known, bytes, read) = await _read(_Place.of(source), source, path);
    content = read;
    _known = known;
    _sha = _digest(bytes);
    _interrupted = false;
    // Perhaps another file under the same name.
    _countLinks(_Place.of(source));
  }

  static Future<(EditedFile, Uint8List, TextContent)> _read(_Place place, FileSource source, String path) async {
    final real = await place.resolve(path);
    final known = await place.stat(real);
    if (known == null) throw AppException(FailureKind.notFound, '${_name(source, path)} is no longer there.');
    if (!known.isFile) throw NotEditable('Only regular files can be edited.');
    if (known.size > TextContent.maxBytes) throw TextContent.tooLarge();
    final bytes = await place.read(real, TextContent.maxBytes + 1);
    return (known, bytes, TextContent.decode(bytes));
  }

  void _countLinks(_Place place) {
    final counting = _links = place.linkCount(target).then<int?>((n) => n, onError: (Object _) => null);
    // Asked again by the next save when it could not be told.
    unawaited(
      counting.then((n) {
        if (n == null && identical(_links, counting)) _links = null;
      }),
    );
  }

  static String _name(FileSource source, String path) => printable(source.pathContext.basename(path));

  /// SHA-256, in hex.
  static String _digest(Uint8List bytes) =>
      SHA256Digest().process(bytes).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Writes [bytes] to the file, or returns false when the user chose not to
  /// at one of the questions put with [ask]. Throws [EditConflict] when the
  /// file is not the one last read; [replacing] is the conflict the user
  /// decided to overwrite.
  ///
  /// The new version is written beside the file, private and complete, and
  /// then takes its place in one step: until that moment the old one stays
  /// whole.
  Future<bool> save(FileSource source, Uint8List bytes, {required AskSaveWay ask, EditConflict? replacing}) async {
    final place = _Place.of(source);
    final real = await place.resolve(path);
    if (real != path && await place.isForeignLink(path)) {
      throw AppException(
        FailureKind.storage,
        'Not saved: ${_name(source, path)} is a link that belongs to another user, in a folder everyone may write to.',
        hint: 'Save under another name, or open the file the link leads to.',
      );
    }
    await _tidy(place);
    final now = await place.stat(real);
    if (now == null) {
      if (replacing == null || !replacing.isGone) throw const EditConflict();
      await _createAt(place, real, bytes, _known.mode);
      await _saved(place, real, bytes);
      return true;
    }
    if (!now.isFile) {
      throw AppException(FailureKind.validation, '${_name(source, path)} is no longer a regular file.');
    }
    final limit = _readLimit(bytes);
    final there = _digest(await place.read(real, limit));
    if (there == _digest(bytes)) {
      // Nothing to write; perhaps the last save got through although its
      // connection was lost before the answer came.
      await _saved(place, real, bytes);
      return true;
    }
    if (there != _sha && there != replacing?.seen) throw EditConflict(seen: there, interrupted: _interrupted);

    final name = _name(source, path);
    if (now.isReadOnly) {
      throw AppException(
        FailureKind.storage,
        '$name is read-only: its permissions let nobody write to it.',
        hint: 'Change its permissions first, or save under another name.',
      );
    }
    try {
      await place.checkWritable(real);
    } on Object catch (e) {
      if (!_isRefused(e)) rethrow;
      throw AppException(
        FailureKind.storage,
        'You do not have permission to change $name.',
        cause: e,
        hint: 'Sign in with another account, or save under another name.',
      );
    }

    // Another file, or perhaps one, than that whose names were counted.
    if (real != target || replacing != null) _links = null;
    if (_links == null) {
      _known = now;
      _countLinks(place);
    }
    var inPlace = false;
    if ((await _links ?? 1) > 1) {
      if (await ask(SaveHurdle.hardLinked) == null) return false;
      inPlace = true;
    }
    if (!inPlace) {
      final way = await _replace(place, real, bytes, (now, there, limit), ask);
      if (way == null) return false;
      inPlace = way == SaveWay.inPlace;
    }
    if (inPlace) await _writeInPlace(place, real, bytes, (now, there, limit));
    await _saved(place, real, bytes);
    return true;
  }

  /// Saves under another name, which must be free, and goes on editing that
  /// file.
  Future<void> saveAs(FileSource source, String newPath, Uint8List bytes) async {
    final place = _Place.of(source);
    await _tidy(place);
    if (await source.exists(newPath)) {
      throw AppException(FailureKind.validation, '${_name(source, newPath)} already exists.');
    }
    await _createAt(place, newPath, bytes, _known.mode);
    _path = newPath;
    await _saved(place, newPath, bytes);
    _links = Future.value(1);
  }

  /// Sees to what a save had to leave when its connection dropped.
  Future<void> cleanUp(FileSource source) async {
    if (_temps.isEmpty && _aside == null) return;
    try {
      await _tidy(_Place.of(source));
    } on Object catch (e) {
      _log.warn('Could not clean up after a save', error: e);
    }
  }

  /// More than either version, so that a longer file is seen as another. A
  /// text may have grown past [TextContent.maxBytes] here.
  int _readLimit(Uint8List bytes) => [TextContent.maxBytes, bytes.length, _known.size].reduce(math.max) + 1;

  Future<void> _saved(_Place place, String real, Uint8List bytes) async {
    _sha = _digest(bytes);
    _interrupted = false;
    EditedFile? now;
    try {
      now = await place.stat(real);
    } on Object {
      // Saved all the same; the next save looks again.
    }
    _known = now ?? EditedFile(path: real, size: bytes.length, mode: _known.mode, isFile: true);
  }

  String _temp(_Place place, String real) =>
      place.context.join(place.context.dirname(real), TransferPartial.nameFor((_id, 0), place.context.basename(real)));

  String _backup(_Place place, String real) => place.context.join(
    place.context.dirname(real),
    TransferPartial.backupNameFor((_id, 0), place.context.basename(real)),
  );

  /// Sees to what an earlier save left: the old version comes back when the
  /// new one never took its place.
  Future<void> _tidy(_Place place) async {
    if (_aside case (final backup, final real)) {
      if (await place.stat(backup, followLinks: false) != null) {
        await place.stat(real, followLinks: false) == null
            ? await place.rename(backup, real)
            : await place.remove(backup);
      }
      _aside = null;
    }
    for (final temp in _temps.toList()) {
      await _remove(place, temp);
    }
  }

  Future<void> _remove(_Place place, String temp) async {
    try {
      await place.remove(temp);
      _temps.remove(temp);
    } on Object catch (e) {
      if (_isMissing(e)) {
        _temps.remove(temp);
      } else {
        // Private, and found again by the next save.
        _log.warn('Could not remove a temporary file', error: e);
      }
    }
  }

  /// Puts a new version in place of the file: [SaveWay.replace] once that is
  /// done, [SaveWay.inPlace] when the user wants the file itself written,
  /// null to leave it.
  Future<SaveWay?> _replace(_Place place, String real, Uint8List bytes, _Seen seen, AskSaveWay ask) async {
    final (now, _, _) = seen;
    final temp = _temp(place, real);
    try {
      _temps.add(temp);
      await place.create(temp, bytes);
      await _verify(place, temp, bytes);
      if (!await place.giveAttributes(temp, now)) {
        final way = await ask(SaveHurdle.ownership);
        if (way != SaveWay.replace) return way;
        await place.giveMode(temp, now.mode);
      }
      await _checkStill(place, real, seen);
      final backup = _backup(place, real);
      await place.replace(temp, real, backup, aside: (yes) => _aside = yes ? (backup, real) : null);
      _temps.remove(temp);
      return SaveWay.replace;
    } on Object catch (e) {
      if (!_isRefused(e)) rethrow;
      return await ask(SaveHurdle.folder) == null ? null : SaveWay.inPlace;
    } finally {
      if (_aside != null) await _bringBack(place);
      if (_temps.contains(temp)) await _remove(place, temp);
    }
  }

  /// After a replacement that failed half way. Tried once more by the next
  /// save, or when the editor closes, if it does not work now.
  Future<void> _bringBack(_Place place) async {
    try {
      await _tidy(place);
    } on Object catch (e) {
      _log.warn('Could not put the old version back yet', error: e);
    }
  }

  /// A new file at [path], which is free: complete before it has its name.
  Future<void> _createAt(_Place place, String path, Uint8List bytes, int? mode) async {
    final temp = _temp(place, path);
    try {
      _temps.add(temp);
      await place.create(temp, bytes);
      await _verify(place, temp, bytes);
      await place.giveMode(temp, mode);
      if (await place.stat(path, followLinks: false) != null) {
        throw AppException(FailureKind.validation, '${printable(place.context.basename(path))} already exists.');
      }
      await place.rename(temp, path);
      _temps.remove(temp);
    } on Object catch (e) {
      if (!_isRefused(e)) rethrow;
      throw AppException(
        FailureKind.storage,
        'You do not have permission to create a file in ${printable(place.context.dirname(path))}.',
        cause: e,
      );
    } finally {
      if (_temps.contains(temp)) await _remove(place, temp);
    }
  }

  Future<void> _writeInPlace(_Place place, String real, Uint8List bytes, _Seen seen) async {
    await _checkStill(place, real, seen);
    _interrupted = true;
    await place.overwrite(real, bytes);
    await _verify(place, real, bytes);
  }

  /// The questions and the writing take time: whoever changed the file
  /// meanwhile must not lose it.
  Future<void> _checkStill(_Place place, String real, _Seen seen) async {
    final (before, digest, limit) = seen;
    final now = await place.stat(real);
    if (now == null) throw const EditConflict();
    // The content too: SFTP has times in whole seconds only.
    final there = _digest(await place.read(real, limit));
    if (now.size != before.size || there != digest) throw EditConflict(seen: there);
  }

  Future<void> _verify(_Place place, String path, Uint8List bytes) async {
    if (sameBytes(await place.read(path, bytes.length + 1), bytes)) return;
    throw AppException(
      FailureKind.storage,
      'What was written is not what was sent.',
      hint: 'The disk may be full or failing.',
    );
  }
}

bool _isRefused(Object e) {
  final cause = e is AppException ? e.cause : e;
  if (cause is SftpStatusError) return cause.code == SftpStatusCode.permissionDenied;
  if (cause is! FileSystemException) return false;
  final code = cause.osError?.errorCode;
  return Platform.isWindows ? code == 5 : code == 13 || code == 1;
}

bool _isMissing(Object e) {
  final cause = e is AppException ? e.cause : e;
  if (cause is SftpStatusError) return cause.code == SftpStatusCode.noSuchFile;
  if (cause is! FileSystemException) return false;
  final code = cause.osError?.errorCode;
  return code == 2 || (Platform.isWindows && code == 3);
}

/// A file as the editor needs to know it.
class EditedFile {
  const EditedFile({
    required this.path,
    required this.size,
    required this.isFile,
    this.modified,
    this.mode,
    this.uid,
    this.gid,
  });
  final String path;
  final int size;
  final bool isFile;
  final DateTime? modified;
  final int? mode;
  final int? uid;
  final int? gid;

  bool get isReadOnly => mode != null && mode! & 0x92 == 0;
}

/// What saving needs of each side beyond [FileSource].
abstract class _Place {
  _Place(this.source);

  factory _Place.of(FileSource source) => switch (source) {
    RemoteFileSource() => _RemotePlace(source),
    LocalFileSource() => _LocalPlace(source),
    _ => throw AppException(FailureKind.unsupported, 'Files cannot be edited here.'),
  };

  final FileSource source;
  p.Context get context => source.pathContext;

  /// The file behind [path], links followed; [path] itself when nothing is
  /// there.
  Future<String> resolve(String path);

  /// Whether [path] is a link that [remoteLinkIsForeign] warns of.
  Future<bool> isForeignLink(String path) async => false;

  /// What is at [path], or null when nothing is.
  Future<EditedFile?> stat(String path, {bool followLinks = true}) async {
    try {
      final e = await source.stat(path, followLinks: followLinks);
      return EditedFile(
        path: path,
        size: e.size ?? 0,
        isFile: !e.isDirectory && !e.isSpecial,
        modified: e.modified,
        mode: e.mode,
        uid: e.uid,
        gid: e.gid,
      );
    } on AppException catch (e) {
      if (e.kind == FailureKind.notFound || _isMissing(e)) return null;
      rethrow;
    }
  }

  Future<Uint8List> read(String path, int limit) => source.read(path, limit: limit);

  /// How many names the file has, or null when that cannot be told.
  Future<int?> linkCount(String path);

  /// Fails when the file at [path] may not be written to; changes nothing.
  Future<void> checkWritable(String path);

  /// A new file only the user can read, with [bytes].
  Future<void> create(String path, Uint8List bytes);

  /// Gives [path] the owner, group and permissions of [like], and returns
  /// whether it has them all. Without the owner and group it stays private:
  /// the permissions were meant for others.
  Future<bool> giveAttributes(String path, EditedFile like);
  Future<void> giveMode(String path, int? mode);

  /// Writes over the file's own content.
  Future<void> overwrite(String path, Uint8List bytes);
  Future<void> rename(String from, String to);

  /// Puts [temp] in the place of [target]. Where that takes two steps,
  /// [aside] is told before the old version becomes [backup], and once there
  /// is no such file any more.
  Future<void> replace(String temp, String target, String backup, {required void Function(bool yes) aside});
  Future<void> remove(String path);
}

class _RemotePlace extends _Place {
  _RemotePlace(RemoteFileSource super.source) : _fs = source.fs;
  final RemoteFs _fs;
  SftpClient get _sftp => _fs.client;

  /// A server that went silent must not leave the editor waiting for good.
  /// Longer for content, down to a line of 8 KB a second.
  static Future<T> _limited<T>(Future<T> request, [int bytes = 0]) => request.timeout(
    Duration(seconds: 30 + bytes ~/ 8192),
    onTimeout: () => throw AppException(FailureKind.timeout, 'The server did not answer in time.'),
  );

  // The first request of every operation: it also starts a file server that
  // has ended again.
  @override
  Future<String> resolve(String path) => _limited(_fs.canonical(path));

  @override
  Future<bool> isForeignLink(String path) async {
    final SftpFileAttrs link;
    try {
      link = await _limited(_sftp.stat(path, followLink: false));
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.noSuchFile) return false;
      rethrow;
    }
    return link.isSymbolicLink && await remoteLinkIsForeign(path, link, (path) => _limited(_sftp.stat(path)));
  }

  @override
  Future<EditedFile?> stat(String path, {bool followLinks = true}) =>
      _limited(super.stat(path, followLinks: followLinks));

  @override
  Future<Uint8List> read(String path, int limit) => _limited(super.read(path, limit), limit);

  /// SFTP has no field for it, but OpenSSH's listings are written like those
  /// of `ls -l`, with the count in the second column.
  @override
  Future<int?> linkCount(String path) async {
    final name = context.basename(path);
    for (final n in await _limited(_sftp.listdir(context.dirname(path)), 1 << 20)) {
      if (n.filename != name) continue;
      final count = RegExp(r'^-\S{9,10}\s+(\d+)\s').firstMatch(n.longname)?.group(1);
      return count == null ? null : int.tryParse(count);
    }
    return null;
  }

  @override
  Future<void> checkWritable(String path) async {
    final file = await _limited(_sftp.open(path, mode: SftpFileOpenMode.write));
    await _limited(file.close());
  }

  @override
  Future<void> create(String path, Uint8List bytes) async {
    final file = await _limited(
      _sftp.open(path, mode: SftpFileOpenMode.create | SftpFileOpenMode.exclusive | SftpFileOpenMode.write),
    );
    try {
      // Before it holds anything.
      try {
        await _limited(file.setStat(SftpFileAttrs(mode: const SftpFileMode.value(0x180))));
      } on SftpStatusError catch (e) {
        // A server without permissions, such as one on Windows.
        _log.event('Could not make a temporary file private', {'error': e.message});
      }
      await _limited(file.writeBytes(bytes), bytes.length);
    } finally {
      await _close(file);
    }
  }

  /// The first error is the one to report.
  static Future<void> _close(SftpFile file) async {
    try {
      await _limited(file.close());
    } on Object {
      // Its content is read back anyway.
    }
  }

  @override
  Future<bool> giveAttributes(String path, EditedFile like) async {
    final mine = await stat(path);
    if (like.uid != null && like.gid != null && (mine?.uid != like.uid || mine?.gid != like.gid)) {
      await _tried(() => _sftp.setStat(path, SftpFileAttrs(userID: like.uid, groupID: like.gid)));
    }
    final now = await stat(path);
    if (now?.uid != like.uid || now?.gid != like.gid) return false;
    if (like.mode == null) return true;
    // After the owner, whose change takes the setuid and setgid bits away.
    await _tried(() => _sftp.setStat(path, SftpFileAttrs(mode: SftpFileMode.value(like.mode!))));
    return (await stat(path))?.mode == like.mode;
  }

  @override
  Future<void> giveMode(String path, int? mode) async {
    if (mode != null) await _tried(() => _sftp.setStat(path, SftpFileAttrs(mode: SftpFileMode.value(mode & 0x1FF))));
  }

  /// For what a server may refuse; what came of it is looked at after.
  static Future<void> _tried(Future<void> Function() request) async {
    try {
      await _limited(request());
    } on SftpStatusError {
      // Seen by the caller.
    }
  }

  @override
  Future<void> overwrite(String path, Uint8List bytes) async {
    final file = await _limited(_sftp.open(path, mode: SftpFileOpenMode.write));
    try {
      await _limited(file.writeBytes(bytes), bytes.length);
      // Cut only now: on a full disk, the space the file has is still its own.
      await _limited(file.setStat(SftpFileAttrs(size: bytes.length)));
    } finally {
      await _close(file);
    }
  }

  @override
  Future<void> rename(String from, String to) => _limited(_sftp.rename(from, to));

  /// OpenSSH replaces in one step. With other servers the old version is put
  /// aside first, and comes back should the second step fail.
  @override
  Future<void> replace(String temp, String target, String backup, {required void Function(bool yes) aside}) async {
    try {
      return await rename(temp, target);
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.permissionDenied) rethrow;
    }
    aside(true);
    try {
      await rename(target, backup);
    } on SftpStatusError {
      aside(false);
      rethrow;
    }
    try {
      await rename(temp, target);
    } on SftpStatusError {
      await rename(backup, target);
      aside(false);
      rethrow;
    }
    try {
      await remove(backup);
      aside(false);
    } on Object catch (e) {
      // The new version is in place; the old one is looked for again later.
      _log.warn('Could not remove the old version', error: e);
    }
  }

  @override
  Future<void> remove(String path) => _limited(_sftp.remove(path));
}

class _LocalPlace extends _Place {
  _LocalPlace(super.source);

  @override
  Future<String> resolve(String path) async {
    try {
      return await File(path).resolveSymbolicLinks();
    } on FileSystemException {
      return path;
    }
  }

  @override
  Future<EditedFile?> stat(String path, {bool followLinks = true}) async {
    final e = await super.stat(path, followLinks: followLinks);
    if (e == null || !e.isFile || !source.hasPermissions) return e;
    final (_, uid, gid) = await _facts(path);
    return EditedFile(path: path, size: e.size, isFile: true, modified: e.modified, mode: e.mode, uid: uid, gid: gid);
  }

  /// The number of names, the owner and the group, which dart:io cannot
  /// tell. Windows has no such tool, so there they stay unknown.
  static Future<(int?, int?, int?)> _facts(String path) async {
    if (Platform.isWindows) return (null, null, null);
    final mac = Platform.isMacOS;
    try {
      final r = await Process.run('stat', [mac ? '-f' : '-c', mac ? '%l %u %g' : '%h %u %g', '--', path]);
      final parts = '${r.stdout}'.trim().split(' ');
      if (r.exitCode != 0 || parts.length != 3) return (null, null, null);
      return (int.tryParse(parts[0]), int.tryParse(parts[1]), int.tryParse(parts[2]));
    } on ProcessException {
      return (null, null, null);
    }
  }

  @override
  Future<int?> linkCount(String path) async => (await _facts(path)).$1;

  // Opened to append, which leaves the content as it is.
  @override
  Future<void> checkWritable(String path) async => (await File(path).open(mode: FileMode.append)).close();

  @override
  Future<void> create(String path, Uint8List bytes) async {
    await File(path).create(exclusive: true);
    await PrivateFiles.restrict([path]);
    await File(path).writeAsBytes(bytes, flush: true);
  }

  @override
  Future<bool> giveAttributes(String path, EditedFile like) async {
    if (!source.hasPermissions) return true;
    final mine = await stat(path);
    if (like.uid != null && like.gid != null && (mine?.uid != like.uid || mine?.gid != like.gid)) {
      try {
        await Process.run('chown', ['--', '${like.uid}:${like.gid}', path]);
      } on ProcessException {
        // Seen below.
      }
    }
    final now = await stat(path);
    if (now?.uid != like.uid || now?.gid != like.gid) return false;
    await _chmod(path, like.mode);
    return (await stat(path))?.mode == like.mode;
  }

  @override
  Future<void> giveMode(String path, int? mode) => _chmod(path, mode == null ? null : mode & 0x1FF);

  Future<void> _chmod(String path, int? mode) async {
    if (mode == null || !source.hasPermissions) return;
    try {
      await source.chmod(path, mode);
    } on AppException {
      // What came of it is looked at after.
    }
  }

  @override
  Future<void> overwrite(String path, Uint8List bytes) => File(path).writeAsBytes(bytes, flush: true);

  @override
  Future<void> rename(String from, String to) async => File(from).rename(to);

  @override
  Future<void> replace(String temp, String target, String backup, {required void Function(bool yes) aside}) =>
      rename(temp, target);

  @override
  Future<void> remove(String path) async => File(path).delete();
}

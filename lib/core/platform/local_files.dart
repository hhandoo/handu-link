import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' show GetDiskFreeSpaceEx, PCWSTR;

typedef _ChmodC = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodD = int Function(Pointer<Utf8>, int);
typedef _UtimesC = Int32 Function(Pointer<Utf8>, Pointer<Int64>);
typedef _UtimesD = int Function(Pointer<Utf8>, Pointer<Int64>);

/// What dart:io cannot do with files on this computer: permissions, folder
/// times and free space. Calls the system directly, so it is cheap enough to
/// use for each of thousands of files. Best effort: each says whether it
/// worked.
abstract final class LocalFileAttributes {
  static final _libc = DynamicLibrary.process();
  static final _chmod = _libc.lookupFunction<_ChmodC, _ChmodD>('chmod');
  static final _utimes = _libc.lookupFunction<_UtimesC, _UtimesD>('utimes');

  /// Sets the permission bits of [path] (0777 at most: never setuid and the
  /// like). Nothing is done on Windows, which has none.
  static bool chmod(String path, int mode) {
    if (Platform.isWindows) return false;
    return _withPath(path, (p) => _chmod(p, mode & 0x1FF) == 0);
  }

  /// Sets the modification time of the folder [path].
  static bool setFolderModified(String path, DateTime time) {
    if (Platform.isWindows) return false;
    // Two struct timeval, for access and modification. The microseconds are
    // zero, so their width (32 bits on macOS) does not matter. On a 32-bit
    // phone each struct is half as long.
    final times = calloc<Int64>(4);
    try {
      times[0] = times[sizeOf<IntPtr>() == 4 ? 1 : 2] = time.millisecondsSinceEpoch ~/ 1000;
      return _withPath(path, (p) => _utimes(p, times) == 0);
    } finally {
      calloc.free(times);
    }
  }

  static bool _withPath(String path, bool Function(Pointer<Utf8>) body) {
    if (path.contains('\u0000')) return false;
    final native = path.toNativeUtf8(allocator: calloc);
    try {
      return body(native);
    } finally {
      calloc.free(native);
    }
  }

  /// Bytes the user can still write in the folder [dir], or null when the
  /// system does not tell.
  static Future<int?> freeSpace(String dir) async {
    try {
      if (Platform.isWindows) return _windowsFreeSpace(dir);
      // POSIX output: one line per file system, never wrapped.
      final r = await Process.run('df', ['-Pk', '--', dir], environment: {'LC_ALL': 'C'});
      if (r.exitCode != 0) return null;
      return parseDf(r.stdout as String);
    } on Object {
      return null;
    }
  }

  /// Reads the available space from `df -Pk`. The device or mount name may
  /// hold blanks, so the columns are found from the percentage.
  static int? parseDf(String out) {
    final lines = out.trim().split('\n');
    if (lines.length < 2) return null;
    final m = RegExp(r'\s(\d+)\s+\d+\s+(-?\d+)\s+\d+%\s').firstMatch(lines.last);
    // Some network and virtual file systems report no size at all.
    if (m == null || int.tryParse(m.group(1)!) == 0) return null;
    final kib = int.tryParse(m.group(2)!);
    return kib == null || kib < 0 ? null : kib * 1024;
  }

  static int? _windowsFreeSpace(String dir) {
    final path = dir.toNativeUtf16(allocator: calloc);
    final free = calloc<Uint64>();
    try {
      final r = GetDiskFreeSpaceEx(PCWSTR(path), free, null, null);
      return r.value ? free.value : null;
    } finally {
      calloc.free(path);
      calloc.free(free);
    }
  }
}

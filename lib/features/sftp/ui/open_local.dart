import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/errors/app_exception.dart';
import '../../../core/platform/platform_info.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';

/// Whether files here can be handed to other programs. Android gives an app
/// no way to open what is in another app's own folder.
bool get canOpenLocalFiles => !PlatformInfo.isAndroid;

/// Opens the file or folder at [path] with the program the system has for
/// it, as a double click in the file manager does.
Future<void> openLocal(BuildContext context, String path) async {
  final there = await FileStat.stat(path);
  final type = there.type;
  if (!context.mounted) return;
  if (type == FileSystemEntityType.notFound) {
    return showError(
      context,
      AppException(FailureKind.notFound, '${printable(p.basename(path))} is not there any more.', hint: path),
    );
  }
  if (opensAsProgram(path, folder: type == FileSystemEntityType.directory, mode: there.mode)) {
    final ok = await confirmDialog(
      context,
      title: 'Run ${printable(p.basename(path))}?',
      message:
          'This is a program or a script. Opening it runs it on this computer with your rights. '
          'Continue only if you trust the server it came from.',
      confirmLabel: 'Run',
      destructive: true,
    );
    if (!ok || !context.mounted) return;
  }
  var opened = false;
  try {
    opened = await launchUrl(Uri.file(path), mode: LaunchMode.externalApplication);
  } on Object {
    // Said below.
  }
  if (opened || !context.mounted) return;
  showError(
    context,
    AppException(
      FailureKind.unsupported,
      'This computer has no program to open ${printable(p.basename(path))}.',
      hint: path,
    ),
  );
}

/// Whether opening [path] may run it. A server chooses the names it sends,
/// so `report.pdf.exe` must not start with one click.
///
/// A file without an extension runs when its [mode] says so: macOS opens it
/// in a terminal. There a program can also be a [folder].
bool opensAsProgram(String path, {bool folder = false, int mode = 0}) {
  final extension = p.extension(path).toLowerCase();
  if (folder) return PlatformInfo.isMacOS && _programs.contains(extension);
  return _programs.contains(extension) || (extension.length < 2 && mode & 0x49 != 0);
}

const _programs = {
  // Windows
  '.exe', '.com', '.scr', '.pif', '.bat', '.cmd', '.ps1', '.psm1', '.vbs', '.vbe', '.js', '.jse', '.wsf', '.wsh',
  '.hta', '.msi', '.msp', '.msc', '.cpl', '.reg', '.lnk', '.url', '.scf', '.inf', '.jar', '.jnlp', '.appref-ms',
  '.application', '.appx', '.msix', '.gadget', '.ws', '.sct', '.shb', '.chm', '.xll', '.diagcab', '.appinstaller',
  '.settingcontent-ms', '.library-ms', '.search-ms', '.ahk',
  // Languages whose files many computers run when opened
  '.py', '.pyw', '.pyz', '.pyzw', '.pl', '.rb', '.php', '.tcl',
  // macOS
  '.app', '.command', '.tool', '.terminal', '.workflow', '.action', '.pkg', '.mpkg', '.scpt', '.applescript',
  '.fileloc', '.inetloc', '.webloc',
  // Linux
  '.desktop',
  '.run',
  '.bin',
  '.out',
  '.sh',
  '.bash',
  '.zsh',
  '.csh',
  '.ksh',
  '.fish',
  '.appimage',
  '.deb',
  '.rpm',
  '.flatpakref',
  '.snap',
};

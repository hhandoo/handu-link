import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/theme/app_theme.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/folder_walk.dart';
import 'package:handu_link/features/sftp/ui/file_preview_dialog.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/fonts.dart';

/// Begins to read and never gets further.
class _SlowRead extends LocalFileSource {
  SizeCancellation? cancel;

  @override
  Future<Uint8List> read(String path, {required int limit, SizeCancellation? cancel}) {
    this.cancel = cancel;
    return Completer<Uint8List>().future;
  }
}

void main() {
  setUpAll(loadAppFonts);

  testWidgets('closing the preview stops reading the file', (tester) async {
    final source = _SlowRead();
    late BuildContext page;
    await tester.pumpWidget(
      ShadcnApp(
        theme: AppTheme.build(const AppSettings(), Brightness.dark),
        home: Builder(
          builder: (context) {
            page = context;
            return const SizedBox.expand();
          },
        ),
      ),
    );
    unawaited(showFilePreview(page, source, const FileEntry(name: 'a.txt', path: '/a.txt', isDirectory: false)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(source.cancel!.isCancelled, isFalse);
    await tester.tap(find.widgetWithText(PrimaryButton, 'Close'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(source.cancel!.isCancelled, isTrue);
  });

  test('a cancelled read ends, and an uncancelled one is whole across its parts', () async {
    final dir = await Directory.systemTemp.createTemp('preview-');
    addTearDown(() => dir.delete(recursive: true));
    final bytes = Uint8List.fromList([for (var i = 0; i < (2 << 20) + 5; i++) i % 251]);
    final file = File(p.join(dir.path, 'a'))..writeAsBytesSync(bytes);
    const source = LocalFileSource();
    expect(await source.read(file.path, limit: 3 << 20), bytes);
    expect(await source.read(file.path, limit: (1 << 20) + 1), hasLength((1 << 20) + 1));
    await expectLater(
      source.read(file.path, limit: 3 << 20, cancel: SizeCancellation()..cancel()),
      throwsA(isA<AppException>().having((e) => e.kind, 'kind', FailureKind.cancelled)),
    );
  });
}

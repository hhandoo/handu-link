import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The open editors whose text is not saved, so that the app asks before it
/// closes. Only the names of the files are held here.
class UnsavedEdits {
  final _names = <Object, String>{};

  /// Whether the app is waiting for the answer to "quit anyway?". The lock
  /// screen says so: the question is behind it.
  final asking = ValueNotifier(false);

  bool get isEmpty => _names.isEmpty;
  List<String> get names => _names.values.toList();

  void mark(Object editor, String name) => _names[editor] = name;
  void clear(Object editor) => _names.remove(editor);
}

final unsavedEditsProvider = Provider<UnsavedEdits>((ref) {
  final edits = UnsavedEdits();
  ref.onDispose(edits.asking.dispose);
  return edits;
});

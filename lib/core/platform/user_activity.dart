import 'package:flutter/foundation.dart';

/// Input the framework reports to no one but its receiver: text an on-screen
/// keyboard types into a terminal. The receiver says so here, and the app
/// lock counts it like a key press. Never call it for output or replies the
/// app makes by itself, or the app would not lock while a server talks.
class UserActivity extends ChangeNotifier {
  UserActivity._();
  static final instance = UserActivity._();

  void typed() => notifyListeners();
}

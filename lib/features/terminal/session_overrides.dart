import 'package:flutter/foundation.dart';

import '../../domain/entities/terminal_profile.dart';

/// How one open terminal differs from its terminal profile: null follows
/// the profile. Belongs to the session and is never saved, so neither the
/// connection nor the profile changes.
@immutable
class SessionOverrides {
  const SessionOverrides({
    this.fontFamily,
    this.fontSize,
    this.lineHeight,
    this.themeId,
    this.cursorStyle,
    this.cursorBlink,
    this.scrollback,
  });

  final String? fontFamily;
  final double? fontSize;
  final double? lineHeight;
  final String? themeId;
  final CursorStyle? cursorStyle;
  final bool? cursorBlink;
  final int? scrollback;

  static const none = SessionOverrides();

  SessionOverrides copyWith({
    String? fontFamily,
    double? fontSize,
    double? lineHeight,
    String? themeId,
    CursorStyle? cursorStyle,
    bool? cursorBlink,
    int? scrollback,
  }) => SessionOverrides(
    fontFamily: fontFamily ?? this.fontFamily,
    fontSize: fontSize ?? this.fontSize,
    lineHeight: lineHeight ?? this.lineHeight,
    themeId: themeId ?? this.themeId,
    cursorStyle: cursorStyle ?? this.cursorStyle,
    cursorBlink: cursorBlink ?? this.cursorBlink,
    scrollback: scrollback ?? this.scrollback,
  );

  /// [profile] with what this session changes.
  TerminalProfile applyTo(TerminalProfile profile) => profile.copyWith(
    fontFamily: fontFamily,
    fontSize: fontSize,
    lineHeight: lineHeight,
    themeId: themeId,
    cursorStyle: cursorStyle,
    cursorBlink: cursorBlink,
    scrollback: scrollback,
  );

  @override
  bool operator ==(Object other) =>
      other is SessionOverrides &&
      other.fontFamily == fontFamily &&
      other.fontSize == fontSize &&
      other.lineHeight == lineHeight &&
      other.themeId == themeId &&
      other.cursorStyle == cursorStyle &&
      other.cursorBlink == cursorBlink &&
      other.scrollback == scrollback;

  @override
  int get hashCode => Object.hash(fontFamily, fontSize, lineHeight, themeId, cursorStyle, cursorBlink, scrollback);
}

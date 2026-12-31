import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../app/theme/terminal_themes.dart';
import '../../../domain/entities/terminal_profile.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/widgets/app_select.dart';
import '../../../shared/widgets/common.dart';
import '../session_overrides.dart';
import '../terminal_session.dart';

/// Changes how one open terminal looks, at once and only for as long as it
/// is open. The connection and its terminal profile stay as they are.
Future<void> showSessionSettings(BuildContext context, TerminalSession session) =>
    showAppDialog<void>(context, (_) => _SessionSettings(session: session));

class _SessionSettings extends ConsumerStatefulWidget {
  const _SessionSettings({required this.session});
  final TerminalSession session;

  @override
  ConsumerState<_SessionSettings> createState() => _SessionSettingsState();
}

class _SessionSettingsState extends ConsumerState<_SessionSettings> {
  TerminalSession get s => widget.session;
  late final TextEditingController _font;
  final _fontFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _font = TextEditingController(text: s.overrides.applyTo(_base).fontFamily);
    _fontFocus.addListener(() {
      if (!_fontFocus.hasFocus) _setFont();
    });
  }

  @override
  void dispose() {
    _font.dispose();
    _fontFocus.dispose();
    super.dispose();
  }

  TerminalProfile get _base => ref.read(terminalProfileForProvider(s.origin.terminalProfileId));

  void _set(SessionOverrides Function(SessionOverrides o) change) => setState(() => s.overrides = change(s.overrides));

  void _setFont() {
    final family = _font.text.trim();
    if (!mounted || family == s.overrides.applyTo(_base).fontFamily) return;
    _set((o) => o.copyWith(fontFamily: family));
  }

  void _setScrollback(int lines) {
    s.scrollback = lines;
    _set((o) => o.copyWith(scrollback: lines));
  }

  void _reset() {
    if (s.overrides.scrollback != null) s.scrollback = _base.scrollback;
    setState(() => s.overrides = SessionOverrides.none);
    _font.text = _base.fontFamily;
  }

  @override
  Widget build(BuildContext context) {
    final base = ref.watch(terminalProfileForProvider(s.origin.terminalProfileId));
    final t = s.overrides.applyTo(base);
    final lightThemeId = ref.watch(settingsProvider.select((v) => v.terminalLightThemeId));
    // The scheme on screen, which follows the app's mode until one is chosen.
    final spec = s.overrides.themeId != null
        ? TerminalThemes.byId(t.themeId)
        : TerminalThemes.forProfile(base, lightThemeId: lightThemeId, brightness: Theme.of(context).brightness);
    const sizes = (min: 6.0, max: 48.0);
    return AppDialog(
      title: 'Settings of this terminal',
      subtitle: 'Only until it is closed. "${s.title}" and its terminal profile do not change.',
      icon: LucideIcons.settings2,
      width: 520,
      actions: [
        OutlineButton(
          onPressed: s.overrides == SessionOverrides.none ? null : _reset,
          child: const Text('Reset to profile'),
        ),
        PrimaryButton(
          onPressed: () {
            // A tap here does not take the focus from the field on a phone.
            _setFont();
            Navigator.of(context).pop();
          },
          child: const Text('Done'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SettingRow(
            title: 'Color scheme',
            control: SizedBox(
              width: 200,
              child: AppSelect<String>(
                value: spec.id,
                options: TerminalThemes.all.map((e) => e.id).toList(),
                label: (id) => TerminalThemes.byId(id).name,
                onChanged: (v) => _set((o) => o.copyWith(themeId: v)),
              ),
            ),
          ),
          SettingRow(
            title: 'Font family',
            control: SizedBox(
              width: 200,
              child: TextField(
                controller: _font,
                focusNode: _fontFocus,
                placeholder: Text(TerminalThemes.defaultFontFamily()),
                onSubmitted: (_) => _setFont(),
              ),
            ),
          ),
          SettingRow(
            title: 'Font size',
            control: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconAction(
                  icon: LucideIcons.minus,
                  tooltip: 'Smaller',
                  onPressed: t.fontSize <= sizes.min
                      ? null
                      : () => _set((o) => o.copyWith(fontSize: (t.fontSize - 1).clamp(sizes.min, sizes.max))),
                ),
                SizedBox(
                  width: 36,
                  child: Semantics(
                    liveRegion: true,
                    label: 'Font size ${t.fontSize.round()}',
                    excludeSemantics: true,
                    child: Text('${t.fontSize.round()}', textAlign: TextAlign.center).small(),
                  ),
                ),
                IconAction(
                  icon: LucideIcons.plus,
                  tooltip: 'Larger',
                  onPressed: t.fontSize >= sizes.max
                      ? null
                      : () => _set((o) => o.copyWith(fontSize: (t.fontSize + 1).clamp(sizes.min, sizes.max))),
                ),
              ],
            ),
          ),
          SettingRow(
            title: 'Cursor',
            control: SizedBox(
              width: 140,
              child: AppSelect<CursorStyle>(
                value: t.cursorStyle,
                options: CursorStyle.values,
                label: (v) => v.label,
                onChanged: (v) => _set((o) => o.copyWith(cursorStyle: v)),
              ),
            ),
          ),
          SettingRow(
            title: 'Blinking cursor',
            control: Switch(
              value: t.cursorBlink,
              onChanged: (v) => _set((o) => o.copyWith(cursorBlink: v)),
            ),
          ),
          SettingRow(
            title: 'Scrollback lines',
            description: 'Fewer lines drop the oldest output at once.',
            control: SizedBox(
              width: 140,
              child: AppSelect<int>(
                value: t.scrollback,
                options: ({1000, 5000, 10000, 50000, 100000, 200000, t.scrollback}.toList()..sort()),
                label: (v) => '$v',
                onChanged: (v) {
                  if (v != null) _setScrollback(v);
                },
              ),
            ),
          ),
          const SizedBox(height: Space.xs),
        ],
      ),
    );
  }
}

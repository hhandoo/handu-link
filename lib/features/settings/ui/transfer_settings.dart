import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../shared/widgets/common.dart';
import 'int_field.dart';

/// How transfers run, how they get over a lost connection, and how the
/// copies are checked.
class TransferSettingsCards extends ConsumerWidget {
  const TransferSettingsCards({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final update = ref.read(settingsProvider.notifier).update;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionCard(
          title: 'Transfers',
          child: Column(
            children: [
              SettingRow(
                title: 'Transfers at once',
                description: 'The rest wait in the queue.',
                control: IntField(
                  value: s.transferConcurrency,
                  min: 1,
                  max: 8,
                  onChanged: (v) => update((x) => x.copyWith(transferConcurrency: v)),
                ),
              ),
              SettingRow(
                title: 'Downloads at once',
                description: 'Never more than the number above.',
                control: IntField(
                  value: s.transferMaxDownloads,
                  min: 1,
                  max: 8,
                  onChanged: (v) => update((x) => x.copyWith(transferMaxDownloads: v)),
                ),
              ),
              SettingRow(
                title: 'Uploads at once',
                control: IntField(
                  value: s.transferMaxUploads,
                  min: 1,
                  max: 8,
                  onChanged: (v) => update((x) => x.copyWith(transferMaxUploads: v)),
                ),
              ),
              SettingRow(
                title: 'Check copies with SHA-256',
                description:
                    'Reads every file again after copying and compares the checksums. Slower, and only where the '
                    'server can compute them; sizes are always compared.',
                control: Switch(
                  value: s.transferVerifyChecksum,
                  onChanged: (v) => update((x) => x.copyWith(transferVerifyChecksum: v)),
                ),
              ),
              SettingRow(
                title: 'Keep permissions',
                description: 'Copies get exactly the permissions of their source.',
                control: Switch(
                  value: s.transferPreservePermissions,
                  onChanged: (v) => update((x) => x.copyWith(transferPreservePermissions: v)),
                ),
              ),
              SettingRow(
                title: 'Keep failed transfers',
                description: 'To look at and try again. When off, one that fails is removed with its partial copy.',
                control: Switch(
                  value: s.transferKeepFailed,
                  onChanged: (v) => update((x) => x.copyWith(transferKeepFailed: v)),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: Space.md),
        SectionCard(
          title: 'When the connection is lost',
          child: Column(
            children: [
              SettingRow(
                title: 'Continue when connected again',
                description: 'When off, interrupted transfers wait until you resume them.',
                control: Switch(
                  value: s.transferAutoResume,
                  onChanged: (v) => update((x) => x.copyWith(transferAutoResume: v)),
                ),
              ),
              if (s.transferAutoResume)
                SettingRow(
                  title: 'Reconnect by itself',
                  description: 'For saved connections, with the login saved for them. What has arrived is kept.',
                  control: Switch(
                    value: s.transferAutoReconnect,
                    onChanged: (v) => update((x) => x.copyWith(transferAutoReconnect: v)),
                  ),
                ),
              if (s.transferAutoResume && s.transferAutoReconnect) ...[
                SettingRow(
                  title: 'Tries before giving up',
                  control: IntField(
                    value: s.transferReconnectAttempts,
                    min: 1,
                    max: 100,
                    onChanged: (v) => update((x) => x.copyWith(transferReconnectAttempts: v)),
                  ),
                ),
                SettingRow(
                  title: 'First wait (seconds)',
                  description: 'Each further wait is twice as long, up to a minute.',
                  control: IntField(
                    value: s.transferReconnectDelaySeconds,
                    min: 1,
                    max: 300,
                    onChanged: (v) => update((x) => x.copyWith(transferReconnectDelaySeconds: v)),
                  ),
                ),
              ],
              SettingRow(
                title: 'Continue after a restart',
                description: 'Goes on with what was not finished when the app starts, after it is unlocked.',
                control: Switch(
                  value: s.transferResumeAtStart,
                  onChanged: (v) => update((x) => x.copyWith(transferResumeAtStart: v)),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

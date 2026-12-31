import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../app/providers.dart';
import '../../app/theme/app_theme.dart';
import '../../core/errors/app_exception.dart';
import '../../core/security/validators.dart';
import '../../domain/services/known_hosts.dart';
import '../../shared/dialogs/app_dialogs.dart';
import '../../shared/widgets/common.dart';
import '../../shared/widgets/responsive.dart';
import 'trusted_keys.dart';

final trustedKeysProvider = Provider<TrustedKeys>(
  (ref) => TrustedKeys(ref.watch(knownHostRepositoryProvider), activity: ref.watch(activityRecorderProvider)),
);

/// Adds a host key by hand, or replaces the one of [host]. The key is only
/// trusted after a second step that shows its fingerprint, next to the ones
/// it takes the place of.
class HostKeyDialog extends ConsumerStatefulWidget {
  const HostKeyDialog({super.key, this.host = '', this.port = 22});
  final String host;
  final int port;

  @override
  ConsumerState<HostKeyDialog> createState() => _HostKeyDialogState();
}

class _HostKeyDialogState extends ConsumerState<HostKeyDialog> {
  late final _host = TextEditingController(text: widget.host);
  late final _port = TextEditingController(text: '${widget.port}');
  final _key = TextEditingController();
  String? _error;

  /// Set once the input is good: what the user is asked to confirm.
  ({String host, int port, PastedHostKey key, HostKeyCheck check})? _confirm;
  bool _busy = false;

  @override
  void dispose() {
    for (final c in [_host, _port, _key]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() body) async {
    if (_busy) return;
    _busy = true;
    try {
      await body();
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _error = AppException.from(e).message;
        _confirm = null;
      });
    } finally {
      _busy = false;
    }
  }

  Future<void> _check() => _run(() async {
    var host = _host.text.trim().toLowerCase();
    if (host.startsWith('[') && host.endsWith(']')) host = host.substring(1, host.length - 1);
    final port = int.tryParse(_port.text.trim());
    final problem = Validators.host(host) ?? Validators.port(port ?? 0);
    if (problem != null) throw AppException(FailureKind.validation, problem);
    final key = PastedHostKey.parse(_key.text);
    final check = await ref.read(trustedKeysProvider).check(host, port!, key);
    if (!mounted) return;
    setState(() {
      _error = null;
      _confirm = (host: host, port: port, key: key, check: check);
    });
  });

  Future<void> _trust() => _run(() async {
    final c = _confirm!;
    await ref.read(trustedKeysProvider).trust(c.host, c.port, c.key, replacing: c.check.conflicting);
    if (mounted) Navigator.of(context).pop();
  });

  @override
  Widget build(BuildContext context) => _confirm == null ? _form(context) : _confirmation(context);

  Widget _form(BuildContext context) {
    const mono = TextStyle(fontFamily: monoFont, fontSize: TypeScale.body);
    return AppDialog(
      title: widget.host.isEmpty ? 'Add host key' : 'Replace host key',
      icon: LucideIcons.fingerprint,
      width: 560,
      actions: [
        OutlineButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        PrimaryButton(onPressed: _check, child: const Text('Continue')),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FieldRow(
            flex: const [3, 1],
            children: [
              LabeledField(
                label: 'Host',
                child: TextField(
                  controller: _host,
                  autofocus: widget.host.isEmpty,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: mono,
                  placeholder: const Text('server.example.com'),
                ),
              ),
              LabeledField(
                label: 'Port',
                child: TextField(controller: _port, keyboardType: TextInputType.number, style: mono),
              ),
            ],
          ),
          LabeledField(
            label: 'Public host key',
            help:
                'One line, such as the content of /etc/ssh/ssh_host_ed25519_key.pub on the server. Get it over a way '
                'you trust: from the server\'s console or its administrator, not over the network you want to check.',
            error: _error,
            child: TextField(
              controller: _key,
              autofocus: widget.host.isNotEmpty,
              autocorrect: false,
              enableSuggestions: false,
              minLines: 3,
              maxLines: 5,
              style: mono,
              placeholder: const Text('ssh-ed25519 AAAA…'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _confirmation(BuildContext context) {
    final c = _confirm!;
    final name = KnownHostsMatcher.canonicalName(c.host, c.port);
    final old = c.check.conflicting;
    final others = {
      for (final e in c.check.matching)
        if (!e.revoked && e.keyType != c.key.keyType) e.keyType,
    };
    final replace = old.isNotEmpty;
    return AppDialog(
      title: replace ? 'Replace the trusted key?' : 'Trust this key?',
      subtitle: name,
      icon: replace ? LucideIcons.triangleAlert : LucideIcons.fingerprint,
      iconColor: replace ? AppTheme.destructiveText(context) : null,
      width: 560,
      actions: [
        OutlineButton(onPressed: () => setState(() => _confirm = null), child: const Text('Back')),
        replace
            ? DestructiveButton(onPressed: _trust, child: const Text('Replace key'))
            : PrimaryButton(onPressed: _trust, child: const Text('Trust key')),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (replace) ...[
            const Text(
              'Only replace it if you know why the server has a new key, such as a reinstall. Otherwise someone may '
              'be intercepting the connection.',
            ).small(),
            const SizedBox(height: Space.md),
            for (final e in old) _Fingerprint(label: 'Trusted now (${e.keyType})', value: e.fingerprint),
          ],
          _Fingerprint(label: '${replace ? 'New key' : 'Key'} (${c.key.keyType})', value: c.key.fingerprint),
          Text(
            [
              'Compare the fingerprint with the one shown on the server.',
              if (others.isNotEmpty) 'The ${others.join(' and ')} key trusted for this host stays trusted.',
            ].join(' '),
          ).xSmall().muted(),
        ],
      ),
    );
  }
}

class _Fingerprint extends StatelessWidget {
  const _Fingerprint({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: Space.md),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label).small().medium(),
        const SizedBox(height: Space.xxs),
        SelectableText(
          value,
          style: const TextStyle(fontFamily: monoFont, fontSize: TypeScale.body),
        ),
      ],
    ),
  );
}

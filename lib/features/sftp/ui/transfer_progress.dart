import 'dart:async';
import 'dart:math' as math;

import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';

/// Numbers that keep their width as they change: sizes, rates, percentages.
const transferFigures = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);

/// How a transfer looks: an icon and a colour for its state. The words say
/// the same, so neither has to be told from the other.
({IconData icon, Color color}) transferLook(BuildContext context, TransferTask t) {
  final cs = Theme.of(context).colorScheme;
  final brightness = Theme.of(context).brightness;
  if (TransferOverview.needsUser(t)) {
    return (icon: LucideIcons.triangleAlert, color: StatusColors.text(StatusColors.warning, brightness));
  }
  return switch (t.status) {
    TransferStatus.running => (
      icon: t.isUpload ? LucideIcons.arrowUp : LucideIcons.arrowDown,
      color: AppTheme.accentText(context),
    ),
    TransferStatus.queued => (icon: LucideIcons.clock, color: cs.mutedForeground),
    TransferStatus.paused => (icon: LucideIcons.pause, color: cs.mutedForeground),
    TransferStatus.interrupted => (
      icon: t.isRecovering ? LucideIcons.refreshCw : LucideIcons.unplug,
      color: StatusColors.text(StatusColors.warning, brightness),
    ),
    TransferStatus.completed => (
      icon: LucideIcons.circleCheck,
      color: StatusColors.text(StatusColors.success, brightness),
    ),
    TransferStatus.failed => (icon: LucideIcons.circleAlert, color: AppTheme.destructiveText(context)),
    TransferStatus.cancelled => (icon: LucideIcons.ban, color: cs.mutedForeground),
  };
}

/// How a bar is filled, so that states differ in shape as well as colour.
enum TransferBarStyle {
  /// Moving: solid.
  solid,

  /// Paused: broken into blocks.
  blocks,

  /// Interrupted: slanted stripes.
  stripes,

  /// Failed: solid with a mark where it ended.
  ended,

  /// Waiting: only an outline.
  empty;

  static TransferBarStyle of(TransferTask t) => switch (t.status) {
    TransferStatus.running || TransferStatus.completed => solid,
    TransferStatus.queued => t.transferredBytes > 0 ? blocks : empty,
    TransferStatus.paused => blocks,
    TransferStatus.interrupted => stripes,
    TransferStatus.failed || TransferStatus.cancelled => ended,
  };
}

/// The progress of a transfer. Its state is given by the text beside it, so
/// a screen reader gets only the share.
class TransferBar extends StatelessWidget {
  const TransferBar({super.key, required this.value, required this.style, this.color, this.height = 4});

  TransferBar.of(TransferTask t, {super.key, this.color, this.height = 4})
    : value = t.progress,
      style = TransferBarStyle.of(t);

  final double value;
  final TransferBarStyle style;

  /// Null for the usual colour of [style].
  final Color? color;
  final double height;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fill =
        color ??
        switch (style) {
          TransferBarStyle.solid => cs.primary,
          TransferBarStyle.blocks || TransferBarStyle.empty => cs.mutedForeground,
          TransferBarStyle.stripes => StatusColors.warning,
          TransferBarStyle.ended => StatusColors.danger,
        };
    return Semantics(
      label: 'Progress',
      value: '${(value * 100).floor()}%',
      child: CustomPaint(
        size: Size(double.infinity, height),
        painter: _BarPainter(value: value, style: style, fill: fill, track: cs.border),
      ),
    );
  }
}

class _BarPainter extends CustomPainter {
  const _BarPainter({required this.value, required this.style, required this.fill, required this.track});
  final double value;
  final TransferBarStyle style;
  final Color fill;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = Radius.circular(size.height / 2);
    final whole = RRect.fromRectAndRadius(Offset.zero & size, radius);
    if (style == TransferBarStyle.empty) {
      canvas.drawRRect(
        whole.deflate(0.5),
        Paint()
          ..color = track
          ..style = PaintingStyle.stroke,
      );
      return;
    }
    canvas.drawRRect(whole, Paint()..color = track);
    if (value <= 0) return;
    // Something has arrived, however little: never thinner than the bar.
    final end = math.max(size.height, size.width * value);
    final paint = Paint()..color = fill;
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, end, size.height), radius));
    switch (style) {
      case TransferBarStyle.solid:
      case TransferBarStyle.ended:
      case TransferBarStyle.empty:
        canvas.drawRect(Offset.zero & size, paint);
      case TransferBarStyle.blocks:
        // A last block of a pixel or two would look like a scratch.
        for (var x = 0.0; x == 0 || end - x >= 4; x += 11) {
          canvas.drawRect(Rect.fromLTWH(x, 0, 8, size.height), paint);
        }
      case TransferBarStyle.stripes:
        canvas.drawRect(Offset.zero & size, Paint()..color = fill.withValues(alpha: 0.35));
        final h = size.height;
        for (var x = -h; x < end + h; x += 8) {
          canvas.drawPath(
            Path()
              ..moveTo(x, h)
              ..lineTo(x + h, 0)
              ..lineTo(x + h + 4, 0)
              ..lineTo(x + 4, h)
              ..close(),
            paint,
          );
        }
    }
    canvas.restore();
    if (style == TransferBarStyle.ended && end < size.width - 6) {
      canvas.drawRect(Rect.fromLTWH(end + 2, -2, 2, size.height + 4), paint);
    }
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.value != value || old.style != style || old.fill != fill || old.track != track;
}

/// Builds again every second while [active]: for a countdown, and for a
/// speed that falls while nothing arrives and so nothing is reported.
class EverySecond extends StatefulWidget {
  const EverySecond({super.key, required this.active, required this.builder});
  final bool active;
  final WidgetBuilder builder;

  @override
  State<EverySecond> createState() => _EverySecondState();
}

class _EverySecondState extends State<EverySecond> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _follow();
  }

  @override
  void didUpdateWidget(EverySecond old) {
    super.didUpdateWidget(old);
    _follow();
  }

  void _follow() {
    if (!widget.active) {
      _timer?.cancel();
      _timer = null;
    } else {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

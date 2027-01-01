import 'package:shadcn_flutter/shadcn_flutter.dart';

/// Integer field that commits on submit or focus loss, clamped.
class IntField extends StatefulWidget {
  const IntField({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.width = 90,
  });
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;
  final double width;
  @override
  State<IntField> createState() => _IntFieldState();
}

class _IntFieldState extends State<IntField> {
  late final _c = TextEditingController(text: '${widget.value}');
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _commit();
    });
  }

  @override
  void didUpdateWidget(IntField old) {
    super.didUpdateWidget(old);
    if (!_focus.hasFocus && old.value != widget.value) _c.text = '${widget.value}';
  }

  @override
  void dispose() {
    _c.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _commit() {
    final v = int.tryParse(_c.text.trim());
    final clamped = (v ?? widget.value).clamp(widget.min, widget.max);
    _c.text = '$clamped';
    if (clamped != widget.value) widget.onChanged(clamped);
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: widget.width,
    child: TextField(controller: _c, focusNode: _focus, onSubmitted: (_) => _commit(), textAlign: TextAlign.right),
  );
}

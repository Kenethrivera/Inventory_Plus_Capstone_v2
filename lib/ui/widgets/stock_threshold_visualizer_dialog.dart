import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Opens the interactive "How stock thresholds work" explainer.
///
/// [lowPercent] and [criticalPercent] seed the sliders with the store's
/// current settings; the dialog never changes those settings.
Future<void> showStockThresholdVisualizer(
  BuildContext context, {
  double? lowPercent,
  double? criticalPercent,
}) {
  int seed(double? value, int fallback) {
    if (value == null || !value.isFinite) return fallback;
    return value.round().clamp(1, 100);
  }

  return showDialog<void>(
    context: context,
    builder: (_) => StockThresholdVisualizerDialog(
      initialLowPercent: seed(lowPercent, 30),
      initialCriticalPercent: seed(criticalPercent, 10),
    ),
  );
}

enum _Status { ok, low, critical, out }

class StockThresholdVisualizerDialog extends StatefulWidget {
  const StockThresholdVisualizerDialog({
    super.key,
    this.initialLowPercent = 30,
    this.initialCriticalPercent = 10,
  });

  final int initialLowPercent;
  final int initialCriticalPercent;

  @override
  State<StockThresholdVisualizerDialog> createState() =>
      _StockThresholdVisualizerDialogState();
}

class _StockThresholdVisualizerDialogState
    extends State<StockThresholdVisualizerDialog> {
  static const _bg = Color(0xFFF7F5F2);
  static const _text = Color(0xFF201D1A);
  static const _muted = Color(0xFF6B625C);
  static const _line = Color(0xFFE7E1DB);
  static const _accent = Color(0xFFC83D08);
  static const _okBg = Color(0xFFE3F3E6);
  static const _okFg = Color(0xFF1B6B34);
  static const _okLine = Color(0xFF9CCFA8);
  static const _lowBg = Color(0xFFFCEFD2);
  static const _lowFg = Color(0xFF8A5A00);
  static const _lowLine = Color(0xFFECC56E);
  static const _critBg = Color(0xFFFBE1DC);
  static const _critFg = Color(0xFFA3261B);
  static const _critLine = Color(0xFFEE9A8C);
  static const _outBg = Color(0xFFEBE8E4);
  static const _outFg = Color(0xFF3C3733);

  static const _limits = {
    'sold': (0, 9999),
    'stock': (0, 9999),
    'low': (1, 100),
    'crit': (1, 100),
  };

  late final Map<String, int> _values = {
    'sold': 10,
    'stock': 6,
    'low': widget.initialLowPercent,
    'crit': widget.initialCriticalPercent,
  };
  late final Map<String, TextEditingController> _boxes = {
    for (final entry in _values.entries)
      entry.key: TextEditingController(text: '${entry.value}'),
  };

  @override
  void dispose() {
    for (final box in _boxes.values) {
      box.dispose();
    }
    super.dispose();
  }

  void _set(String key, num raw, {bool fromBox = false}) {
    final (min, max) = _limits[key]!;
    final value = raw.round().clamp(min, max);
    setState(() => _values[key] = value);
    if (!fromBox) _boxes[key]!.text = '$value';
  }

  static String _fmt(double n) {
    final rounded = (n * 100).round() / 100;
    return rounded == rounded.roundToDouble()
        ? rounded.toInt().toString()
        : rounded.toString();
  }

  @override
  Widget build(BuildContext context) {
    final sold = _values['sold']!;
    final stock = _values['stock']!;
    final lowPct = _values['low']!;
    final critPct = _values['crit']!;
    final critLevel = (sold * critPct / 100).ceil();
    final lowLevel = (sold * lowPct / 100).ceil();

    final _Status status;
    final String why;
    if (stock <= 0) {
      status = _Status.out;
      why = 'Stock is 0, so it is out of stock.';
    } else if (sold <= 0) {
      status = _Status.ok;
      why = 'No sales in 7 days, so it always counts as OK.';
    } else if (stock <= critLevel) {
      status = _Status.critical;
      why = '$stock ≤ $critLevel, so it is critical.';
    } else if (stock <= lowLevel) {
      status = _Status.low;
      why = '$stock ≤ $lowLevel but above $critLevel, so it is low.';
    } else {
      status = _Status.ok;
      why = '$stock is above $lowLevel, so it is OK.';
    }

    final scaleMax = [40, lowLevel + 2, stock + 2].reduce(math.max);

    return Dialog(
      backgroundColor: _bg,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 12, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Expanded(
                    child: Text(
                      'How stock thresholds work',
                      style: TextStyle(
                        color: _text,
                        fontSize: 22,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close, color: _muted),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      "A product's low and critical levels are a percentage "
                      'of what it sold in the last 7 days, rounded up. Move '
                      'the sliders to see how the status changes. This is a '
                      'preview only; it does not change your settings.',
                      style: TextStyle(color: _muted, fontSize: 14, height: 1.5),
                    ),
                    const SizedBox(height: 18),
                    _card(
                      Column(
                        children: [
                          _inputRow('Sold in last 7 days', 'sold'),
                          _inputRow('Stock on hand', 'stock'),
                          _inputRow('Low stock %', 'low', percent: true),
                          _inputRow('Critical %', 'crit', percent: true),
                        ],
                      ),
                    ),
                    _card(
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Text(
                                'Status',
                                style: TextStyle(color: _muted, fontSize: 14),
                              ),
                              const SizedBox(width: 12),
                              _statusPill(status),
                            ],
                          ),
                          const SizedBox(height: 16),
                          _bar(
                            sold: sold,
                            stock: stock,
                            lowLevel: lowLevel,
                            critLevel: critLevel,
                            max: scaleMax,
                          ),
                          const SizedBox(height: 4),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text('0', style: _scaleStyle),
                              Text('$scaleMax', style: _scaleStyle),
                            ],
                          ),
                          const SizedBox(height: 12),
                          const Wrap(
                            spacing: 18,
                            runSpacing: 6,
                            children: [
                              _Swatch(_critBg, _critLine, 'Critical zone'),
                              _Swatch(_lowBg, _lowLine, 'Low zone'),
                              _Swatch(_okBg, _okLine, 'OK zone'),
                              _Swatch(_text, _text, 'Your stock'),
                            ],
                          ),
                          const SizedBox(height: 16),
                          if (sold > 0) ...[
                            _step(
                              '1. Critical level = $sold × $critPct% = '
                              '${_fmt(sold * critPct / 100)} → rounded up to ',
                              '$critLevel',
                            ),
                            _step(
                              '2. Low level = $sold × $lowPct% = '
                              '${_fmt(sold * lowPct / 100)} → rounded up to ',
                              '$lowLevel',
                            ),
                            _step('3. ', why),
                            if (critLevel == lowLevel)
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 4),
                                child: Text(
                                  'Both levels round to $critLevel, so this '
                                  'product skips Low and goes straight to '
                                  'Critical.',
                                  style: const TextStyle(
                                    color: _lowFg,
                                    fontSize: 14,
                                  ),
                                ),
                              ),
                          ] else
                            _step('', why),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static const _scaleStyle = TextStyle(color: _muted, fontSize: 12);

  Widget _card(Widget child) => Container(
    margin: const EdgeInsets.only(bottom: 16),
    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _line),
      borderRadius: BorderRadius.circular(14),
    ),
    child: child,
  );

  Widget _inputRow(String label, String key, {bool percent = false}) {
    final (min, max) = _limits[key]!;
    final value = _values[key]!;
    // Typed numbers can go past the slider's end; the slider grows to fit.
    final sliderMax = percent ? 100 : math.max(40, value);
    final labelText = Text(
      label,
      style: const TextStyle(color: _muted, fontSize: 14),
    );
    final slider = SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: _accent,
        inactiveTrackColor: const Color(0xFFE5E1DD),
        thumbColor: _accent,
        overlayColor: _accent.withValues(alpha: .12),
        trackHeight: 6,
      ),
      child: Slider(
        value: value.toDouble(),
        min: min.toDouble(),
        max: sliderMax.toDouble(),
        onChanged: (v) => _set(key, v),
      ),
    );
    final box = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 76,
          child: TextField(
            controller: _boxes[key],
            textAlign: TextAlign.right,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(percent ? 3 : 4),
            ],
            style: const TextStyle(
              color: _text,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
            decoration: InputDecoration(
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: _line),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: _accent, width: 1.5),
              ),
            ),
            onChanged: (text) {
              final parsed = int.tryParse(text);
              if (parsed != null) _set(key, parsed, fromBox: true);
            },
            onEditingComplete: () => _boxes[key]!.text = '${_values[key]}',
            onTapOutside: (_) {
              _boxes[key]!.text = '${_values[key]}';
              FocusManager.instance.primaryFocus?.unfocus();
            },
          ),
        ),
        SizedBox(
          width: 20,
          child: percent
              ? const Text(
                  ' %',
                  style: TextStyle(
                    color: _muted,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                )
              : null,
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: LayoutBuilder(
        builder: (context, limits) => limits.maxWidth < 480
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  labelText,
                  Row(children: [Expanded(child: slider), box]),
                ],
              )
            : Row(
                children: [
                  SizedBox(width: 170, child: labelText),
                  Expanded(child: slider),
                  const SizedBox(width: 12),
                  box,
                ],
              ),
      ),
    );
  }

  Widget _statusPill(_Status status) {
    final (label, bg, fg) = switch (status) {
      _Status.ok => ('OK', _okBg, _okFg),
      _Status.low => ('Low', _lowBg, _lowFg),
      _Status.critical => ('Critical', _critBg, _critFg),
      _Status.out => ('Out of stock', _outBg, _outFg),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(color: fg, fontSize: 15, fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _bar({
    required int sold,
    required int stock,
    required int lowLevel,
    required int critLevel,
    required int max,
  }) {
    double share(num v) => math.min(1.0, v / max);
    return Container(
      height: 40,
      decoration: BoxDecoration(
        color: _okBg,
        border: Border.all(color: _line),
        borderRadius: BorderRadius.circular(8),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: LayoutBuilder(
          builder: (context, limits) {
            final w = limits.maxWidth;
            return Stack(
              children: [
                if (sold > 0) ...[
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: w * share(lowLevel + 0.5),
                    child: const ColoredBox(color: _lowBg),
                  ),
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: w * share(critLevel + 0.5),
                    child: const ColoredBox(color: _critBg),
                  ),
                ],
                Positioned(
                  left: (w * share(stock) - 1.5).clamp(0, w - 3),
                  top: 0,
                  bottom: 0,
                  width: 3,
                  child: const ColoredBox(color: _text),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _step(String text, String bold) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Text.rich(
      TextSpan(
        children: [
          TextSpan(text: text),
          TextSpan(
            text: bold,
            style: const TextStyle(color: _text, fontWeight: FontWeight.w600),
          ),
        ],
      ),
      style: const TextStyle(color: _muted, fontSize: 14, height: 1.4),
    ),
  );

}

class _Swatch extends StatelessWidget {
  const _Swatch(this.fill, this.border, this.label);

  final Color fill;
  final Color border;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(
          color: fill,
          border: Border.all(color: border),
          borderRadius: BorderRadius.circular(3),
        ),
      ),
      const SizedBox(width: 5),
      Text(
        label,
        style: const TextStyle(color: Color(0xFF6B625C), fontSize: 13),
      ),
    ],
  );
}

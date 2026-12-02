import 'package:flutter/material.dart';

/// Rolling history of brightness values and the ON/OFF threshold.
class SignalHistory {
  SignalHistory({required this.maxPoints});

  final int maxPoints;
  final List<double> brightness = [];
  final List<double?> threshold = [];

  void add(double b, double? th) {
    brightness.add(b);
    threshold.add(th);
    if (brightness.length > maxPoints) {
      brightness.removeAt(0);
      threshold.removeAt(0);
    }
  }
}

/// Live plot of what the camera sees: the blinking shows up as a square wave.
class SignalChart extends StatelessWidget {
  const SignalChart({super.key, required this.history});

  final SignalHistory history;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CustomPaint(
      painter: _ChartPainter(
        history,
        line: scheme.primary,
        threshold: scheme.error,
        grid: scheme.outlineVariant,
      ),
      child: const SizedBox.expand(),
    );
  }
}

class _ChartPainter extends CustomPainter {
  _ChartPainter(this.h,
      {required this.line, required this.threshold, required this.grid});

  final SignalHistory h;
  final Color line, threshold, grid;

  @override
  void paint(Canvas canvas, Size size) {
    final b = h.brightness;
    canvas.drawRect(Offset.zero & size, Paint()..color = grid.withAlpha(40));
    if (b.length < 2) return;

    var lo = b.reduce((a, c) => a < c ? a : c);
    var hi = b.reduce((a, c) => a > c ? a : c);
    if (hi - lo < 10) {
      final m = (hi + lo) / 2;
      lo = m - 5;
      hi = m + 5;
    }
    double y(double v) => size.height - 4 - (v - lo) / (hi - lo) * (size.height - 8);
    double x(int i) => i / (h.maxPoints - 1) * size.width;

    final path = Path()..moveTo(x(0), y(b[0]));
    for (var i = 1; i < b.length; i++) {
      path.lineTo(x(i), y(b[i]));
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );

    final th = Paint()
      ..color = threshold
      ..strokeWidth = 1;
    for (var i = 1; i < b.length; i++) {
      final a = h.threshold[i - 1], c = h.threshold[i];
      if (a != null && c != null) {
        canvas.drawLine(Offset(x(i - 1), y(a)), Offset(x(i), y(c)), th);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ChartPainter oldDelegate) => true;
}

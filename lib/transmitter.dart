import 'dart:async';

import 'package:clock/clock.dart';

/// Blinks [bits] (one per [bitMs]) through [setLight].
///
/// Every slot is scheduled against one stopwatch, so slow light calls never add up to drift.
/// Returns false if [cancelled] stopped it early. The light is always left OFF.
Future<bool> blinkBits(
  List<bool> bits,
  int bitMs,
  Future<void> Function(bool on) setLight, {
  bool Function()? cancelled,
  void Function(double progress)? onProgress,
}) async {
  final watch = clock.stopwatch()..start(); // clock.* so tests can fake time
  bool? current;
  var completed = true;
  try {
    for (var i = 0; i < bits.length; i++) {
      if (cancelled?.call() ?? false) {
        completed = false;
        break;
      }
      final wait = i * bitMs - watch.elapsedMilliseconds;
      if (wait > 0) await Future.delayed(Duration(milliseconds: wait));
      if (bits[i] != current) {
        await setLight(bits[i]);
        current = bits[i];
      }
      if (i % 4 == 0) onProgress?.call(i / bits.length);
    }
    if (completed) {
      final tail = bits.length * bitMs - watch.elapsedMilliseconds;
      if (tail > 0) await Future.delayed(Duration(milliseconds: tail));
      onProgress?.call(1);
    }
  } finally {
    try {
      await setLight(false);
    } catch (_) {}
  }
  return completed;
}

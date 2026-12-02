// Run with:  flutter test
// Simulates a phone flashlight (with on/off latency) filmed by a 30 fps camera, and checks
// the decoder gets the message back.

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifi_app/lifi_protocol.dart';

List<String> simulate(List<String> texts, int bitMs,
    {int seed = 0, double fps = 30, double onLat = 50, double offLat = 15, double noise = 3}) {
  final rnd = Random(seed);
  double gauss() =>
      sqrt(-2 * log(1 - rnd.nextDouble())) * cos(2 * pi * rnd.nextDouble());

  final bits = <bool>[...List.filled(5, false)];
  for (final t in texts) {
    bits
      ..addAll(LiFiProtocol.encode(t))
      ..addAll(List.filled(8, false));
  }

  // Actual times the light changed.
  final changes = <(double, bool)>[];
  var cur = false;
  for (var i = 0; i < bits.length; i++) {
    if (bits[i] != cur) {
      changes.add((i * bitMs + rnd.nextDouble() * 20 + (bits[i] ? onLat : offLat), bits[i]));
      cur = bits[i];
    }
  }
  double lightFraction(double a, double z) {
    var on = 0.0, state = false, last = a;
    for (final (t, b) in changes) {
      if (t <= a) {
        state = b;
        continue;
      }
      if (t >= z) break;
      if (state) on += t - last;
      last = t;
      state = b;
    }
    if (state) on += z - last;
    return on / (z - a);
  }

  final got = <String>[];
  final dec = LiFiDecoder(onMessage: got.add);
  final end = bits.length * bitMs.toDouble();
  for (var t = 0.0; t < end; t += 1000 / fps) {
    final frameT = t + (rnd.nextDouble() - 0.5) * 6;
    final b = 40 + 150 * lightFraction(frameT - 20, frameT) + noise * gauss();
    dec.addFrame(frameT + 15 + (rnd.nextDouble() - 0.5) * 20, b);
  }
  return got;
}

void main() {
  test('encode frames the message', () {
    final bits = LiFiProtocol.encode('A');
    // preamble 19 + 3 bytes x 10 + idle 1
    expect(bits.length, 19 + 30 + 1);
    expect(bits.sublist(0, 16).every((b) => b), isTrue);
    expect(bits.sublist(16, 19).any((b) => b), isFalse);
  });

  test('rejects empty and oversized messages', () {
    expect(() => LiFiProtocol.encode(''), throwsArgumentError);
    expect(() => LiFiProtocol.encode('x' * 256), throwsArgumentError);
  });

  for (final bitMs in [150, 200, 300]) {
    test('round trip at $bitMs ms/bit', () {
      for (var seed = 0; seed < 20; seed++) {
        for (final text in ['Hello Li-Fi!', 'नमस्ते नेपाल', 'x', '0123456789 ÿÿÿ']) {
          expect(simulate([text], bitMs, seed: seed), [text], reason: 'seed $seed');
        }
      }
    });
  }

  test('two messages back to back', () {
    expect(simulate(['first', 'दोस्रो'], 200, seed: 3), ['first', 'दोस्रो']);
  });

  test('slow torch, 24 fps camera', () {
    for (var seed = 0; seed < 20; seed++) {
      expect(simulate(['Hello'], 200, seed: seed, fps: 24, onLat: 90, offLat: 10, noise: 6),
          ['Hello']);
    }
  });

  test('noise alone never produces a message', () {
    final got = <String>[];
    final dec = LiFiDecoder(onMessage: got.add);
    final rnd = Random(1);
    for (var t = 0.0; t < 60000; t += 33.3) {
      dec.addFrame(t, 40 + rnd.nextDouble() * 15);
    }
    expect(got, isEmpty);
  });
}

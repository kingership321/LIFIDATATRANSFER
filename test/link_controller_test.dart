// Run with:  flutter test
// Two simulated phones chat through light with faked time: each phone's camera sees the other
// phone's light (with torch latency, frame exposure and noise) plus its own reflection.

import 'dart:math';

import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifi_app/link_controller.dart';
import 'package:lifi_app/link_packet.dart';

class SimPhone {
  SimPhone(this.rnd, this.now, {required int bitMs}) {
    link = LinkController(setLight: _setLight, bitMs: bitMs, random: rnd);
  }

  final Random rnd;
  final double Function() now;
  late final LinkController link;
  late SimPhone other;
  final List<(double, bool)> changes = []; // when the light ACTUALLY changed

  Future<void> _setLight(bool on) async {
    changes.add((now() + rnd.nextDouble() * 20 + (on ? 50 : 15), on));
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

  double gauss() => sqrt(-2 * log(1 - rnd.nextDouble())) * cos(2 * pi * rnd.nextDouble());

  void frame() {
    final t = now();
    final b = 40 +
        150 * other.lightFraction(t - 20, t) +
        120 * lightFraction(t - 20, t) +
        3 * gauss();
    link.addFrame(t + 15 + (rnd.nextDouble() - 0.5) * 20, b);
  }

  List<String> get received => [for (final m in link.messages) if (!m.mine) m.text];
  List<ChatStatus> get sentStatus => [for (final m in link.messages) if (m.mine) m.status];
}

/// Runs a chat for [seconds] of fake time. [script] maps a time in seconds to sends.
(SimPhone, SimPhone) runChat(int seed, Map<double, void Function(SimPhone a, SimPhone b)> script,
    {int bitMs = 200, int seconds = 300}) {
  late SimPhone a, b;
  fakeAsync((async) {
    final start = clock.now();
    double now() => clock.now().difference(start).inMicroseconds / 1000;
    final rnd = Random(seed);
    a = SimPhone(Random(rnd.nextInt(1 << 30)), now, bitMs: bitMs);
    b = SimPhone(Random(rnd.nextInt(1 << 30)), now, bitMs: bitMs);
    a.other = b;
    b.other = a;
    final events = script.entries.toList()..sort((x, y) => x.key.compareTo(y.key));
    var next = 0;
    const frame = Duration(microseconds: 33333);
    while (now() < seconds * 1000) {
      async.elapse(frame);
      while (next < events.length && now() >= events[next].key * 1000) {
        events[next++].value(a, b);
      }
      a.frame();
      b.frame();
    }
    a.link.dispose();
    b.link.dispose();
  });
  return (a, b);
}

void main() {
  test('link packets round trip', () {
    for (final p in [
      const LinkPacket(PacketType.data, 1, 'नमस्ते'),
      const LinkPacket.ack(0),
      const LinkPacket.nak(),
    ]) {
      final q = LinkPacket.parse(p.toBytes())!;
      expect((q.type, q.seq, q.text), (p.type, p.seq, p.text));
    }
    expect(LinkPacket.parse('hello'.codeUnits), isNull); // plain text isn't a link packet
  });

  test('one message is delivered and confirmed', () {
    for (var seed = 0; seed < 5; seed++) {
      final (a, b) = runChat(seed, {1.5: (a, b) => a.link.send('Hello B')}, seconds: 80);
      expect(b.received, ['Hello B'], reason: 'seed $seed');
      expect(a.sentStatus, [ChatStatus.delivered], reason: 'seed $seed');
    }
  });

  test('chat back and forth', () {
    for (var seed = 0; seed < 5; seed++) {
      final (a, b) = runChat(seed, {
        1.5: (a, b) {
          a.link.send('Hi');
          a.link.send('How are you?');
        },
        30: (a, b) => b.link.send('Fine, नमस्ते'),
      });
      expect(b.received, ['Hi', 'How are you?'], reason: 'seed $seed');
      expect(a.received, ['Fine, नमस्ते'], reason: 'seed $seed');
      expect([...a.sentStatus, ...b.sentStatus].every((s) => s == ChatStatus.delivered), isTrue,
          reason: 'seed $seed');
    }
  });

  test('both phones send at the same moment', () {
    for (var seed = 0; seed < 5; seed++) {
      final (a, b) = runChat(seed, {
        1.5: (a, b) {
          a.link.send('from A');
          b.link.send('from B');
        },
      });
      expect(b.received, ['from A'], reason: 'seed $seed');
      expect(a.received, ['from B'], reason: 'seed $seed');
    }
  });
}

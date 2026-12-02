// Li-Fi protocol: turns text into flashlight ON/OFF slots, and camera brightness back into text.
//
// Frame on the light (1 slot = 1 bit duration, chosen by the sender):
//
//   idle OFF | PREAMBLE: 16 x ON, 3 x OFF | LENGTH | payload bytes... | CHECKSUM | OFF
//
// Each byte is sent UART-style: [start = ON][8 data bits, LSB first][stop = OFF].
// The longest ON run inside data is 9 slots, so a 16-slot ON run can only be the preamble.
// The receiver measures the preamble to learn the sender's speed automatically, so only the
// sender has to choose a speed.
//
// tools/lifi_sim.py is a Python mirror of this file with a camera simulation used to test it.

import 'dart:convert';
import 'dart:math' as math;

class LiFiProtocol {
  static const int preambleOn = 16;
  static const int preambleOff = 3;
  static const int maxPayloadBytes = 255;

  /// Fastest / slowest bit durations the receiver will lock on to.
  static const double minBitMs = 40;
  static const double maxBitMs = 600;

  static int checksum(List<int> payload) {
    var s = payload.length;
    for (final b in payload) {
      s = (s + b) & 0xFF;
    }
    return s;
  }

  /// UTF-8 byte length of [text] (Nepali letters take 3 bytes each).
  static int byteLength(String text) => utf8.encode(text).length;

  /// Light level for every slot. `true` = light ON.
  static List<bool> encode(String text) => encodeBytes(utf8.encode(text));

  /// Same as [encode] for raw bytes (used by two-way mode packets).
  static List<bool> encodeBytes(List<int> payload) {
    if (payload.isEmpty) {
      throw ArgumentError('Message is empty');
    }
    if (payload.length > maxPayloadBytes) {
      throw ArgumentError(
          'Message too long: ${payload.length} bytes (max $maxPayloadBytes)');
    }
    final bits = <bool>[
      ...List.filled(preambleOn, true),
      ...List.filled(preambleOff, false),
    ];
    void addByte(int b) {
      bits.add(true); // start bit
      for (var i = 0; i < 8; i++) {
        bits.add(((b >> i) & 1) == 1);
      }
      bits.add(false); // stop bit
    }

    addByte(payload.length);
    payload.forEach(addByte);
    addByte(checksum(payload));
    bits.add(false); // back to idle
    return bits;
  }

  /// How long sending [text] takes at [bitMs] per slot.
  static Duration airTime(String text, int bitMs) =>
      Duration(milliseconds: encode(text).length * bitMs);
}

/// Decides ON/OFF from raw brightness, adapting to room light.
/// Puts the threshold halfway between the brightest and darkest values of the last few seconds,
/// with hysteresis so noise near the middle doesn't flicker.
class LightThreshold {
  LightThreshold({this.windowMs = 5000, this.minContrast = 10});

  final double windowMs;
  final double minContrast;

  final List<double> _t = [];
  final List<double> _b = [];
  bool level = false;
  double mid = 0;

  /// Spread between the 5th and 95th percentile brightness. Using percentiles instead of
  /// min/max means camera noise alone never looks like a signal.
  double contrast = 0;

  bool get hasSignal => contrast >= minContrast;

  void clear() {
    _t.clear();
    _b.clear();
    level = false;
    mid = 0;
    contrast = 0;
  }

  bool feed(double tMs, double brightness) {
    _t.add(tMs);
    _b.add(brightness);
    var drop = 0;
    while (drop < _t.length && _t[drop] < tMs - windowMs) {
      drop++;
    }
    if (drop > 0) {
      _t.removeRange(0, drop);
      _b.removeRange(0, drop);
    }
    final sorted = List<double>.of(_b)..sort();
    final n = sorted.length;
    contrast = sorted[(0.95 * (n - 1)).floor()] - sorted[(0.05 * (n - 1)).floor()];
    if (!hasSignal) {
      level = false;
      return level;
    }
    final lo = sorted.first, hi = sorted.last;
    mid = (lo + hi) / 2;
    final h = 0.15 * (hi - lo);
    level = level ? brightness > mid - h : brightness > mid + h;
    return level;
  }
}

enum DecoderState { idle, preamble, receiving }

/// Turns a stream of camera frames into messages.
class LiFiDecoder {
  LiFiDecoder({this.onMessage, this.onPayload, this.onError});

  /// Called with each correctly received message as text.
  void Function(String text)? onMessage;

  /// Called with each correctly received message as raw bytes.
  void Function(List<int> payload)? onPayload;
  void Function(String reason)? onError;

  final LightThreshold threshold = LightThreshold();

  static const double _historyMs = 12000;
  final List<double> _ht = [];
  final List<double> _hb = [];
  bool _prevLevel = false;

  _S _state = _S.idle;
  double _riseT = 0, _fallT = 0;

  /// Detected sender speed (ms per bit), or null before the first preamble.
  double? bitMs;
  double _skew = 0;

  double _byteStart = 0;
  double _lastByteEnd = 0;
  final List<_Edge> _edges = [];
  final List<int> _bytes = [];
  int? _expected;

  DecoderState get state => switch (_state) {
        _S.idle => DecoderState.idle,
        _S.preOff => DecoderState.preamble,
        _ => DecoderState.receiving,
      };

  int get bytesReceived => _bytes.length;
  int? get bytesExpected => _expected;

  /// Abandon any message in progress.
  void reset() {
    _state = _S.idle;
    _bytes.clear();
    _expected = null;
  }

  /// Forget everything seen so far, including the light levels. Two-way mode calls this after
  /// the phone's own transmission, whose reflection would otherwise skew the threshold.
  void resetAll() {
    threshold.clear();
    _ht.clear();
    _hb.clear();
    _prevLevel = false;
    reset();
  }

  void _error(String reason) {
    reset();
    onError?.call(reason);
  }

  /// Feed one camera frame: time in ms (any monotonic clock) and average brightness (0-255).
  void addFrame(double t, double brightness) {
    final level = threshold.feed(t, brightness);
    final mid = threshold.mid;

    _ht.add(t);
    _hb.add(brightness);
    var drop = 0;
    while (drop < _ht.length && _ht[drop] < t - _historyMs) {
      drop++;
    }
    if (drop > 0) {
      _ht.removeRange(0, drop);
      _hb.removeRange(0, drop);
    }
    if (_ht.length < 2) {
      _prevLevel = level;
      return;
    }

    final rising = level && !_prevLevel;
    final falling = !level && _prevLevel;
    final edge = (rising || falling) ? _crossing(mid, rising) : 0.0;
    final before = _state;

    switch (_state) {
      case _S.idle:
        if (falling) {
          final rs = _runStart(mid, edge);
          if (rs != null) {
            final on = edge - rs;
            if (on >= LiFiProtocol.preambleOn * LiFiProtocol.minBitMs * 0.8 &&
                on <= LiFiProtocol.preambleOn * LiFiProtocol.maxBitMs * 1.2) {
              _riseT = rs;
              _fallT = edge;
              _state = _S.preOff;
            }
          }
        }
      case _S.preOff:
        if (rising) {
          final bit = (edge - _riseT) /
              (LiFiProtocol.preambleOn + LiFiProtocol.preambleOff);
          final onRatio = (_fallT - _riseT) / bit;
          final offRatio = (edge - _fallT) / bit;
          if (bit >= LiFiProtocol.minBitMs &&
              bit <= LiFiProtocol.maxBitMs &&
              onRatio >= 14.5 &&
              onRatio <= 17.5 &&
              offRatio >= 2.0 &&
              offRatio <= 4.0) {
            bitMs = bit;
            // The light usually turns ON slower than it turns OFF (torch latency, camera exposure),
            // which makes ON runs look shorter. Measure that on the preamble and correct for it.
            final skew = LiFiProtocol.preambleOn * bit - (_fallT - _riseT);
            _skew = math.max(-0.6 * bit, math.min(0.6 * bit, skew));
            _bytes.clear();
            _expected = null;
            _startByte(edge);
          } else {
            _state = _S.idle;
          }
        } else if (t - _fallT >
            (LiFiProtocol.preambleOff + 3) * LiFiProtocol.maxBitMs) {
          _state = _S.idle;
        }
      case _S.byte:
      case _S.waitStart:
        break;
    }

    if (_state == _S.byte) {
      final bit = bitMs!;
      if ((rising || falling) && edge > _byteStart) {
        _edges.add(_Edge(edge, rising));
      }
      if (t >= _byteStart + 9.6 * bit) {
        _decodeByte();
        if (_state == _S.waitStart && rising && edge > _byteStart + 9 * bit) {
          _startByte(edge);
        }
      }
    } else if (_state == _S.waitStart && before == _S.waitStart) {
      if (rising) {
        _startByte(edge);
      } else if (t - _lastByteEnd > 12 * bitMs!) {
        _error('Signal lost');
      }
    }

    _prevLevel = level;
  }

  void _startByte(double t) {
    _byteStart = t;
    _edges.clear();
    _state = _S.byte;
  }

  /// Snap each edge since the start bit to the nearest bit boundary, so timing errors
  /// don't add up across the byte.
  void _decodeByte() {
    final bit = bitMs!;
    final levels = List<bool>.filled(10, true); // slot 0 = start bit
    for (final e in _edges) {
      final pos = (e.t - _byteStart + (e.rising ? 0 : _skew)) / bit;
      final idx = math.max(1, math.min(10, pos.round()));
      for (var j = idx; j < 10; j++) {
        levels[j] = e.rising;
      }
    }
    if (levels[9]) {
      _error('Framing error');
      return;
    }
    var value = 0;
    for (var i = 0; i < 8; i++) {
      if (levels[i + 1]) value |= 1 << i;
    }
    _finishByte(value);
  }

  void _finishByte(int value) {
    _bytes.add(value);
    _lastByteEnd = _byteStart + 10 * bitMs!;
    if (_bytes.length == 1) {
      if (value == 0) {
        _error('Bad length');
        return;
      }
      _expected = value + 2; // length + payload + checksum
    }
    if (_bytes.length == _expected) {
      final payload = _bytes.sublist(1, _bytes.length - 1);
      if (LiFiProtocol.checksum(payload) == _bytes.last) {
        reset();
        onPayload?.call(payload);
        onMessage?.call(utf8.decode(payload, allowMalformed: true));
      } else {
        _error('Checksum mismatch');
      }
    } else {
      _state = _S.waitStart;
    }
  }

  /// When brightness last crossed [mid] in the given direction (linear interpolation between frames).
  double _crossing(double mid, bool rising) {
    for (var i = _ht.length - 1; i > 0; i--) {
      final b0 = _hb[i - 1], b1 = _hb[i];
      final hit = rising ? (b0 <= mid && mid < b1) : (b0 >= mid && mid > b1);
      if (hit) {
        return _ht[i - 1] + (mid - b0) / (b1 - b0) * (_ht[i] - _ht[i - 1]);
      }
    }
    return _ht.last;
  }

  /// Start time of the ON run that ends at [fallT].
  double? _runStart(double mid, double fallT) {
    for (var i = _ht.length - 1; i > 0; i--) {
      final b0 = _hb[i - 1], b1 = _hb[i];
      if (_ht[i] <= fallT && b0 < mid && mid <= b1) {
        return _ht[i - 1] + (mid - b0) / (b1 - b0) * (_ht[i] - _ht[i - 1]);
      }
    }
    return null;
  }
}

enum _S { idle, preOff, byte, waitStart }

class _Edge {
  const _Edge(this.t, this.rising);
  final double t;
  final bool rising;
}

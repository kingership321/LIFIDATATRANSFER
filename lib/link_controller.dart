// Two-way mode: a half-duplex "Li-Fi chat" between two phones.
//
// Each phone both blinks (flashlight or screen) and watches the other phone with its camera.
// Only one phone talks at a time:
//   A: DATA(seq, text)  ─────────────▶  B shows the text
//   A  ◀───────────── ACK(seq)          B confirms
// - No ACK in time → A sends again (up to 4 tries, with a random pause so two phones that
//   talked at the same moment don't collide again).
// - B got a damaged packet → B sends NAK → A sends again right away.
// - A resent but B already had it (the ACK was lost) → B recognises the duplicate, doesn't
//   show it twice, and just confirms again.
// - Before sending, a phone stays dark and listens for 0.8 s; if the other phone starts
//   talking in that time it backs off and listens instead.
// - While a phone is blinking it ignores its own camera, then forgets what it saw before
//   (its own reflection would confuse the threshold).
//
// tools/link_sim.py is a Python mirror of this file with a two-phone simulation used to test it.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import 'lifi_protocol.dart';
import 'link_packet.dart';
import 'transmitter.dart';

enum ChatStatus { queued, sending, waiting, resend, delivered, failed }

class ChatMessage {
  ChatMessage(this.text, {required this.mine, this.status = ChatStatus.queued})
      : time = clock.now();

  final String text;
  final bool mine;
  final DateTime time;
  ChatStatus status;
  int attempts = 0;
  int seq = 0;
}

enum TxPhase { idle, listen, send }

class _TxJob {
  _TxJob(this.packet, this.bitMs);
  final LinkPacket packet;
  final int bitMs;
  bool get isData => packet.type == PacketType.data;
}

class LinkController extends ChangeNotifier {
  LinkController({required this.setLight, required this.bitMs, Random? random})
      : _rnd = random ?? Random(),
        _replyBitMs = bitMs {
    decoder = LiFiDecoder(onPayload: _onPayload, onError: _onError);
  }

  static const int preDarkMs = 800; // dark listening pause before every transmission
  static const int turnaroundMs = 400; // pause after hearing a packet before answering
  static const int maxAttempts = 4;
  static const int backoffSlotMs = 1500; // random retry delay is 0-4 slots
  static const int yieldMs = turnaroundMs + preDarkMs + 1500; // after an ACK, let the other go first
  static final int _ctrlBits =
      LiFiProtocol.encodeBytes(const LinkPacket.ack(0).toBytes()).length;

  /// Longest message text (one byte of the packet is the header).
  static const int maxTextBytes = LiFiProtocol.maxPayloadBytes - 1;

  /// Turns this phone's light on or off (camera torch, or the screen).
  final Future<void> Function(bool on) setLight;

  /// Speed for our own messages. Replies use the speed the other phone used.
  int bitMs;

  final Random _rnd;
  late final LiFiDecoder decoder;

  final List<ChatMessage> messages = [];
  final List<ChatMessage> _queue = [];
  ChatMessage? _current;
  int _seq = 0;
  final List<LinkPacket> _replies = [];

  TxPhase txPhase = TxPhase.idle;
  _TxJob? _job;
  bool lightOn = false;
  double txProgress = 0;

  int _replyBitMs;
  ({int seq, String text, DateTime time})? _lastRx;

  Timer? _pumpTimer;
  Timer? _ackTimer;
  Timer? _listenTimer;
  bool _disposed = false;

  /// Short description of what the link is doing, for the UI.
  String get status {
    switch (txPhase) {
      case TxPhase.send:
        return _job?.isData ?? false
            ? 'Sending message… ${(txProgress * 100).round()}%'
            : 'Sending confirmation…';
      case TxPhase.listen:
        return 'Getting ready to send…';
      case TxPhase.idle:
        break;
    }
    switch (decoder.state) {
      case DecoderState.receiving:
        final exp = decoder.bytesExpected;
        return exp == null ? 'Receiving…' : 'Receiving… ${decoder.bytesReceived}/$exp bytes';
      case DecoderState.preamble:
        return 'Locking on…';
      case DecoderState.idle:
        break;
    }
    final cur = _current;
    if (cur != null && cur.status == ChatStatus.waiting) return 'Waiting for confirmation…';
    if (cur != null && cur.status == ChatStatus.resend) {
      return 'No confirmation — retrying (${cur.attempts + 1}/$maxAttempts)…';
    }
    return decoder.threshold.hasSignal ? 'Listening (light seen)' : 'Listening…';
  }

  // ---------------------------------------------------------------- public API

  void send(String text) {
    final m = ChatMessage(text, mine: true);
    messages.add(m);
    _queue.add(m);
    _changed();
    _schedulePump(0);
  }

  /// Try a failed message again.
  void retry(ChatMessage m) {
    if (!m.mine || m.status != ChatStatus.failed) return;
    m.status = ChatStatus.queued;
    m.attempts = 0;
    _queue.add(m);
    _changed();
    _schedulePump(0);
  }

  /// Feed every camera frame here: time in ms (monotonic) and average brightness.
  void addFrame(double tMs, double brightness) {
    if (txPhase == TxPhase.send) return; // our own light would blind the camera
    decoder.addFrame(tMs, brightness);
    if (txPhase == TxPhase.listen &&
        (decoder.threshold.level || decoder.state != DecoderState.idle)) {
      _abortTx();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pumpTimer?.cancel();
    _ackTimer?.cancel();
    _listenTimer?.cancel();
    super.dispose();
  }

  // ---------------------------------------------------------------- sending

  bool get _busy => decoder.state != DecoderState.idle || decoder.threshold.level;

  void _schedulePump(int delayMs) {
    if (_pumpTimer?.isActive ?? false) return;
    _pumpTimer = Timer(Duration(milliseconds: delayMs), _pump);
  }

  void _pump() {
    if (_disposed || txPhase != TxPhase.idle) return;
    final cur = _current;
    final want = _replies.isNotEmpty ||
        (cur != null && cur.status == ChatStatus.resend) ||
        (cur == null && _queue.isNotEmpty);
    if (!want) return;
    if (_busy) {
      _schedulePump(500);
      return;
    }
    if (_replies.isNotEmpty) {
      _tx(_replies.removeAt(0), _replyBitMs);
    } else if (cur != null && cur.status == ChatStatus.resend) {
      _sendData();
    } else if (cur == null && _queue.isNotEmpty) {
      final next = _queue.removeAt(0);
      next.seq = _seq;
      _current = next;
      _sendData();
    }
  }

  void _sendData() {
    final m = _current!;
    m.attempts++;
    m.status = ChatStatus.sending;
    _tx(LinkPacket(PacketType.data, m.seq, m.text), bitMs);
  }

  void _tx(LinkPacket packet, int bit) {
    // Phase 1: stay dark and keep listening. If the other phone starts talking, back off.
    final job = _TxJob(packet, bit);
    _job = job;
    txPhase = TxPhase.listen;
    txProgress = 0;
    _setLight(false);
    _changed();
    _listenTimer = Timer(const Duration(milliseconds: preDarkMs), () => _startSending(job));
  }

  Future<void> _startSending(_TxJob job) async {
    if (_disposed || !identical(_job, job)) return; // aborted
    txPhase = TxPhase.send;
    _changed();
    final bits = LiFiProtocol.encodeBytes(job.packet.toBytes());
    try {
      await blinkBits(bits, job.bitMs, _setLight,
          cancelled: () => _disposed, onProgress: (p) {
        txProgress = p;
        _changed();
      });
    } catch (e) {
      debugPrint('Li-Fi light error: $e');
    }
    if (_disposed) return;
    _afterTx(job);
  }

  void _abortTx() {
    final job = _job;
    _listenTimer?.cancel();
    _job = null;
    txPhase = TxPhase.idle;
    if (job != null) {
      if (!job.isData) {
        _replies.insert(0, job.packet);
      } else if (_current != null) {
        _current!.attempts--;
        _current!.status = ChatStatus.resend;
      }
    }
    _changed();
    _schedulePump(500);
  }

  void _afterTx(_TxJob job) {
    txPhase = TxPhase.idle;
    _job = null;
    lightOn = false;
    decoder.resetAll();
    final cur = _current;
    if (job.isData && cur != null && cur.status == ChatStatus.sending) {
      cur.status = ChatStatus.waiting;
      _armAckTimer(_ctrlBits * job.bitMs + preDarkMs + turnaroundMs + 3000);
      _schedulePump(0);
    } else {
      _schedulePump(yieldMs);
    }
    _changed();
  }

  void _armAckTimer(int ms) {
    _ackTimer?.cancel();
    _ackTimer = Timer(Duration(milliseconds: ms), _onAckTimeout);
  }

  void _onAckTimeout() {
    final cur = _current;
    if (_disposed || cur == null || cur.status != ChatStatus.waiting) return;
    if (decoder.state != DecoderState.idle) {
      _armAckTimer(1000); // something is arriving right now - give it time
      return;
    }
    _retry(backoff: true);
  }

  void _retry({required bool backoff}) {
    _ackTimer?.cancel();
    final m = _current!;
    if (m.attempts >= maxAttempts) {
      m.status = ChatStatus.failed;
      _current = null;
      _seq ^= 1;
      _changed();
      _schedulePump(turnaroundMs);
      return;
    }
    m.status = ChatStatus.resend;
    _changed();
    _schedulePump(turnaroundMs + (backoff ? _rnd.nextInt(5) * backoffSlotMs : 0));
  }

  // ---------------------------------------------------------------- receiving

  void _onPayload(List<int> payload) {
    final detected = decoder.bitMs;
    if (detected != null) _replyBitMs = (detected / 10).round() * 10;

    final p = LinkPacket.parse(payload);
    if (p == null) {
      // Plain text from a phone using the one-way Send screen: show it, nothing to confirm.
      messages.add(ChatMessage(_utf8(payload),
          mine: false, status: ChatStatus.delivered));
      _changed();
      return;
    }
    switch (p.type) {
      case PacketType.data:
        final now = clock.now();
        final last = _lastRx;
        final dup = last != null &&
            last.seq == p.seq &&
            last.text == p.text &&
            now.difference(last.time).inSeconds < 120;
        if (!dup) {
          messages.add(ChatMessage(p.text, mine: false, status: ChatStatus.delivered));
        }
        _lastRx = (seq: p.seq, text: p.text, time: now);
        _replies.removeWhere((r) => r.type == PacketType.nak);
        _replies.add(LinkPacket.ack(p.seq));
        _schedulePump(turnaroundMs);
      case PacketType.ack:
        final m = _current;
        if (m != null &&
            (m.status == ChatStatus.waiting || m.status == ChatStatus.sending) &&
            p.seq == m.seq) {
          m.status = ChatStatus.delivered;
          _current = null;
          _ackTimer?.cancel();
          _seq ^= 1;
          _schedulePump(turnaroundMs);
        }
      case PacketType.nak:
        if (_current?.status == ChatStatus.waiting) _retry(backoff: false);
    }
    _changed();
  }

  void _onError(String reason) {
    if (_current?.status == ChatStatus.waiting) {
      _retry(backoff: false); // probably a damaged confirmation: just send again
    } else if (_replies.isEmpty) {
      _replies.add(const LinkPacket.nak()); // ask the other phone to send again
      _schedulePump(turnaroundMs);
    }
  }

  // ---------------------------------------------------------------- helpers

  Future<void> _setLight(bool on) {
    lightOn = on;
    _changed();
    return setLight(on);
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  static String _utf8(List<int> bytes) =>
      const Utf8Decoder(allowMalformed: true).convert(bytes);
}

import 'dart:convert';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'camera_view.dart';
import 'lifi_protocol.dart';
import 'link_packet.dart';
import 'signal_chart.dart';

class ReceiverPage extends StatefulWidget {
  const ReceiverPage({super.key});

  @override
  State<ReceiverPage> createState() => _ReceiverPageState();
}

class _ReceivedMessage {
  _ReceivedMessage(this.text, this.time);
  final String text;
  final DateTime time;
}

class _ReceiverPageState extends State<ReceiverPage> with WidgetsBindingObserver {
  CameraController? _camera;
  String? _cameraError;
  bool _exposureLocked = false;

  late final LiFiDecoder _decoder;
  final _clock = Stopwatch()..start();
  final _chart = SignalHistory(maxPoints: 150);

  final List<_ReceivedMessage> _messages = [];
  String? _lastError;
  double _fps = 0;
  int _frames = 0;
  int _fpsStart = 0;
  int _lastUiUpdate = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _decoder = LiFiDecoder(
      onPayload: (payload) {
        if (!mounted) return;
        final packet = LinkPacket.parse(payload);
        final String text;
        if (packet == null) {
          text = _decodeText(payload);
        } else if (packet.type == PacketType.data) {
          text = packet.text; // overheard from a two-way chat
        } else {
          return; // two-way confirmations aren't messages
        }
        setState(() {
          _messages.insert(0, _ReceivedMessage(text, DateTime.now()));
          _lastError = null;
        });
      },
      onError: (reason) {
        if (mounted) setState(() => _lastError = reason);
      },
    );
    WakelockPlus.enable();
    _startCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    WakelockPlus.disable();
    _stopCamera();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      _stopCamera();
    } else if (state == AppLifecycleState.resumed && _camera == null) {
      _startCamera();
    }
  }

  Future<void> _startCamera() async {
    try {
      final controller = await openLiFiCamera(CameraLensDirection.back);
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _camera = controller;
        _cameraError = null;
      });
      _fpsStart = _clock.elapsedMilliseconds;
      _frames = 0;
      await controller.startImageStream(_onFrame);

      // Let auto-exposure settle on the room, then lock it so it doesn't fight the blinking light.
      Future.delayed(const Duration(milliseconds: 1200), () => _setExposureLock(true));
    } catch (e) {
      if (mounted) setState(() => _cameraError = '$e');
    }
  }

  Future<void> _stopCamera() async {
    final c = _camera;
    _camera = null;
    if (c == null) return;
    try {
      if (c.value.isStreamingImages) await c.stopImageStream();
    } catch (_) {}
    await c.dispose();
  }

  Future<void> _setExposureLock(bool lock) async {
    final c = _camera;
    if (c == null || !mounted) return;
    try {
      await c.setExposureMode(lock ? ExposureMode.locked : ExposureMode.auto);
      if (mounted) setState(() => _exposureLocked = lock);
    } catch (_) {
      // Some phones don't support locking exposure; decoding still works, just less robustly.
    }
  }

  void _onFrame(CameraImage image) {
    final t = _clock.elapsedMicroseconds / 1000.0;
    final b = frameBrightness(image);
    _decoder.addFrame(t, b);
    _chart.add(b, _decoder.threshold.hasSignal ? _decoder.threshold.mid : null);

    _frames++;
    final now = _clock.elapsedMilliseconds;
    if (now - _fpsStart >= 1000) {
      _fps = _frames * 1000 / (now - _fpsStart);
      _frames = 0;
      _fpsStart = now;
    }
    // Redraw about 15 times a second; decoding itself runs on every frame.
    if (now - _lastUiUpdate > 66 && mounted) {
      _lastUiUpdate = now;
      setState(() {});
    }
  }

  static String _decodeText(List<int> bytes) =>
      const Utf8Decoder(allowMalformed: true).convert(bytes);

  String get _status {
    if (!_decoder.threshold.hasSignal) return 'Point the camera at the sender\'s light';
    switch (_decoder.state) {
      case DecoderState.idle:
        return 'Light detected — waiting for a message';
      case DecoderState.preamble:
        return 'Locking on…';
      case DecoderState.receiving:
        final exp = _decoder.bytesExpected;
        final got = _decoder.bytesReceived;
        return exp == null ? 'Receiving…' : 'Receiving… $got/$exp bytes';
    }
  }

  @override
  Widget build(BuildContext context) {
    final cam = _camera;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Receive'),
        actions: [
          IconButton(
            tooltip: _exposureLocked ? 'Exposure locked (tap to unlock)' : 'Lock exposure',
            icon: Icon(_exposureLocked ? Icons.lock : Icons.lock_open),
            onPressed: () => _setExposureLock(!_exposureLocked),
          ),
          IconButton(
            tooltip: 'Clear',
            icon: const Icon(Icons.delete_outline),
            onPressed: () => setState(() {
              _messages.clear();
              _lastError = null;
              _decoder.reset();
            }),
          ),
        ],
      ),
      body: Column(
        children: [
          AspectRatio(
            aspectRatio: 4 / 3,
            child: Container(
              color: Colors.black,
              child: _cameraError != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('Camera error: $_cameraError',
                            style: const TextStyle(color: Colors.white)),
                      ),
                    )
                  : cam == null || !cam.value.isInitialized
                      ? const Center(child: CircularProgressIndicator())
                      : AimedCameraPreview(controller: cam),
            ),
          ),
          SizedBox(height: 90, child: SignalChart(history: _chart)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(child: Text(_status, style: theme.textTheme.titleSmall)),
                Text(
                  '${_fps.toStringAsFixed(0)} fps'
                  '${_decoder.bitMs != null ? ' · ${_decoder.bitMs!.round()} ms/bit' : ''}',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          if (_lastError != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text('Last attempt failed: $_lastError — send again',
                  style: TextStyle(color: theme.colorScheme.error)),
            ),
          const Divider(),
          Expanded(
            child: _messages.isEmpty
                ? const Center(child: Text('Received messages appear here'))
                : ListView.builder(
                    itemCount: _messages.length,
                    itemBuilder: (_, i) {
                      final m = _messages[i];
                      return ListTile(
                        leading: const Icon(Icons.mark_chat_read_outlined),
                        title: SelectableText(m.text),
                        subtitle: Text(TimeOfDay.fromDateTime(m.time).format(context)),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

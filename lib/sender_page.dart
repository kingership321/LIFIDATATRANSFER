import 'package:flutter/material.dart';
import 'package:torch_light/torch_light.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'lifi_protocol.dart';
import 'transmitter.dart';

enum LightSource { flashlight, screen }

class SenderPage extends StatefulWidget {
  const SenderPage({super.key});

  @override
  State<SenderPage> createState() => _SenderPageState();
}

class _SenderPageState extends State<SenderPage> {
  final _text = TextEditingController(text: 'Hello from Li-Fi!');
  LightSource _source = LightSource.flashlight;
  int _bitMs = 200;
  bool _torchAvailable = true;

  bool _sending = false;
  bool _cancel = false;
  bool _screenOn = false;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
    _checkTorch();
  }

  Future<void> _checkTorch() async {
    var ok = false;
    try {
      ok = await TorchLight.isTorchAvailable();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _torchAvailable = ok;
      if (!ok) _source = LightSource.screen;
    });
  }

  static Future<void> _torchOff() async {
    try {
      await TorchLight.disableTorch();
    } catch (_) {}
  }

  @override
  void dispose() {
    _cancel = true;
    _text.dispose();
    if (_source == LightSource.flashlight) _torchOff();
    WakelockPlus.disable();
    super.dispose();
  }

  Future<void> _setLight(bool on) async {
    if (_source == LightSource.flashlight) {
      on ? await TorchLight.enableTorch() : await TorchLight.disableTorch();
    } else {
      if (mounted) setState(() => _screenOn = on);
    }
  }

  Future<void> _send() async {
    final List<bool> bits;
    try {
      bits = LiFiProtocol.encode(_text.text);
    } on ArgumentError catch (e) {
      _snack(e.message.toString());
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _sending = true;
      _cancel = false;
      _progress = 0;
      _screenOn = false;
    });
    await WakelockPlus.enable();

    try {
      await _setLight(false);
      // Short dark pause so the receiver sees the "OFF" level before the preamble.
      await Future.delayed(const Duration(milliseconds: 800));

      await blinkBits(bits, _bitMs, _setLight,
          cancelled: () => _cancel,
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          });
    } catch (e) {
      _snack('Light error: $e');
    } finally {
      try {
        await _setLight(false);
      } catch (_) {}
      await WakelockPlus.disable();
      if (mounted) {
        setState(() {
          _sending = false;
          _progress = 1;
        });
        if (!_cancel) _snack('Sent!');
      }
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    // Screen mode: the whole screen becomes the light. Tap to stop.
    if (_sending && _source == LightSource.screen) {
      return GestureDetector(
        onTap: () => _cancel = true,
        child: Container(
          color: _screenOn ? Colors.white : Colors.black,
          alignment: Alignment.bottomCenter,
          padding: const EdgeInsets.all(12),
          child: SafeArea(
            child: LinearProgressIndicator(
              value: _progress,
              minHeight: 2,
              color: Colors.grey,
              backgroundColor: Colors.transparent,
            ),
          ),
        ),
      );
    }

    final bytes = LiFiProtocol.byteLength(_text.text);
    final tooLong = bytes > LiFiProtocol.maxPayloadBytes;
    final secs = bytes == 0 || tooLong
        ? 0.0
        : LiFiProtocol.airTime(_text.text, _bitMs).inMilliseconds / 1000;

    return Scaffold(
      appBar: AppBar(title: const Text('Send')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _text,
            enabled: !_sending,
            maxLines: 4,
            minLines: 2,
            decoration: InputDecoration(
              labelText: 'Message',
              border: const OutlineInputBorder(),
              helperText: tooLong
                  ? 'Too long ($bytes / ${LiFiProtocol.maxPayloadBytes} bytes)'
                  : '$bytes bytes · about ${secs.toStringAsFixed(0)} s to send',
            ),
          ),
          const SizedBox(height: 20),
          const Text('Light source'),
          const SizedBox(height: 8),
          SegmentedButton<LightSource>(
            segments: [
              ButtonSegment(
                value: LightSource.flashlight,
                icon: const Icon(Icons.flashlight_on),
                label: const Text('Flashlight'),
                enabled: _torchAvailable,
              ),
              const ButtonSegment(
                value: LightSource.screen,
                icon: Icon(Icons.smartphone),
                label: Text('Screen'),
              ),
            ],
            selected: {_source},
            onSelectionChanged:
                _sending ? null : (s) => setState(() => _source = s.first),
          ),
          if (_source == LightSource.screen)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Turn screen brightness to maximum. Tap the screen to stop.',
                  style: TextStyle(color: Colors.grey)),
            ),
          const SizedBox(height: 20),
          Text('Speed: $_bitMs ms per bit'),
          Slider(
            value: _bitMs.toDouble(),
            min: 100,
            max: 400,
            divisions: 6,
            label: '$_bitMs ms',
            onChanged:
                _sending ? null : (v) => setState(() => _bitMs = v.round()),
          ),
          const Text(
            'Slower = more reliable. 200 ms works well for the flashlight; '
            'try 150 ms or lower with the screen. The receiver detects the speed automatically.',
            style: TextStyle(color: Colors.grey),
          ),
          const SizedBox(height: 24),
          if (_sending) ...[
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => _cancel = true,
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
            ),
          ] else
            FilledButton.icon(
              onPressed: bytes == 0 || tooLong ? null : _send,
              icon: const Icon(Icons.send),
              label: const Text('Send with light'),
            ),
        ],
      ),
    );
  }
}

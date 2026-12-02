import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'camera_view.dart';
import 'lifi_protocol.dart';
import 'link_controller.dart';
import 'signal_chart.dart';

enum LinkMode { flashlight, screen }

/// Two-way mode: both phones run this screen and chat through light.
class LinkPage extends StatefulWidget {
  const LinkPage({super.key});

  @override
  State<LinkPage> createState() => _LinkPageState();
}

class _LinkPageState extends State<LinkPage> {
  LinkMode _mode = LinkMode.flashlight;
  int _bitMs = 200;

  bool _started = false;
  CameraController? _camera;
  LinkController? _link;
  String? _cameraError;
  bool _exposureLocked = false;

  final _clock = Stopwatch()..start();
  final _chart = SignalHistory(maxPoints: 150);
  final _input = TextEditingController();
  final _scroll = ScrollController();
  int _lastUiUpdate = 0;
  int _messageCount = 0;

  @override
  void dispose() {
    _stopSession();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- session

  Future<void> _startSession() async {
    setState(() {
      _started = true;
      _cameraError = null;
    });
    await WakelockPlus.enable();
    try {
      final camera = await openLiFiCamera(
        _mode == LinkMode.flashlight ? CameraLensDirection.back : CameraLensDirection.front,
      );
      if (!mounted || !_started) {
        await camera.dispose();
        return;
      }
      final link = LinkController(setLight: _setLight, bitMs: _bitMs)
        ..addListener(_onLinkChanged);
      setState(() {
        _camera = camera;
        _link = link;
      });
      await camera.startImageStream(_onFrame);
      // Let auto-exposure settle, then lock it so it doesn't fight the blinking light.
      Future.delayed(const Duration(milliseconds: 1200), () => _setExposureLock(true));
    } catch (e) {
      if (mounted) setState(() => _cameraError = '$e');
    }
  }

  Future<void> _stopSession() async {
    final link = _link;
    final camera = _camera;
    _link = null;
    _camera = null;
    _started = false;
    link?.removeListener(_onLinkChanged);
    link?.dispose();
    if (camera != null) {
      try {
        if (camera.value.isStreamingImages) await camera.stopImageStream();
        await camera.setFlashMode(FlashMode.off);
      } catch (_) {}
      await camera.dispose();
    }
    await WakelockPlus.disable();
  }

  Future<void> _setLight(bool on) async {
    if (_mode == LinkMode.flashlight) {
      // The camera is open, so the torch must be driven through the camera itself.
      await _camera?.setFlashMode(on ? FlashMode.torch : FlashMode.off);
    }
    // Screen mode: build() reads _link.lightOn and paints the screen white or black.
  }

  Future<void> _setExposureLock(bool lock) async {
    final c = _camera;
    if (c == null || !mounted) return;
    try {
      await c.setExposureMode(lock ? ExposureMode.locked : ExposureMode.auto);
      if (mounted) setState(() => _exposureLocked = lock);
    } catch (_) {}
  }

  void _onFrame(CameraImage image) {
    final link = _link;
    if (link == null) return;
    final b = frameBrightness(image);
    link.addFrame(_clock.elapsedMicroseconds / 1000.0, b);
    final th = link.decoder.threshold;
    _chart.add(b, th.hasSignal ? th.mid : null);
    final now = _clock.elapsedMilliseconds;
    if (now - _lastUiUpdate > 66 && mounted) {
      _lastUiUpdate = now;
      setState(() {});
    }
  }

  void _onLinkChanged() {
    if (!mounted) return;
    final n = _link?.messages.length ?? 0;
    setState(() {});
    if (n != _messageCount) {
      _messageCount = n;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.animateTo(_scroll.position.maxScrollExtent,
              duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
        }
      });
    }
  }

  void _send() {
    final text = _input.text.trim();
    final link = _link;
    if (text.isEmpty || link == null) return;
    if (LiFiProtocol.byteLength(text) > LinkController.maxTextBytes) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Message too long — keep it short (light is slow!)')));
      return;
    }
    link.send(text);
    _input.clear();
  }

  // ---------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final link = _link;
    if (!_started) return _buildSetup(context);

    // Screen mode while blinking: the whole screen is the light.
    if (_mode == LinkMode.screen && link != null && link.txPhase == TxPhase.send) {
      return Container(
        color: link.lightOn ? Colors.white : Colors.black,
        alignment: Alignment.bottomCenter,
        child: SafeArea(
          child: LinearProgressIndicator(
            value: link.txProgress,
            minHeight: 2,
            color: Colors.grey,
            backgroundColor: Colors.transparent,
          ),
        ),
      );
    }

    final page = _buildSession(context, link);
    // Screen mode: keep the UI dark so it doesn't light up the other phone's camera.
    return _mode == LinkMode.screen
        ? Theme(
            data: ThemeData(
                colorSchemeSeed: Colors.amber, brightness: Brightness.dark, useMaterial3: true),
            child: page,
          )
        : page;
  }

  Widget _buildSetup(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Two-way chat')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Both phones open this screen and choose the same setup.',
              style: theme.textTheme.bodyLarge),
          const SizedBox(height: 16),
          SegmentedButton<LinkMode>(
            segments: const [
              ButtonSegment(
                value: LinkMode.flashlight,
                icon: Icon(Icons.flashlight_on),
                label: Text('Back to back'),
              ),
              ButtonSegment(
                value: LinkMode.screen,
                icon: Icon(Icons.smartphone),
                label: Text('Face to face'),
              ),
            ],
            selected: {_mode},
            onSelectionChanged: (s) => setState(() => _mode = s.first),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                _mode == LinkMode.flashlight
                    ? 'Flashlight + back camera.\n\n'
                        'Hold the phones back to back, 10–30 cm apart, with the cameras lined '
                        'up so each phone sees the other\'s flashlight inside the green box. '
                        'A phone stand or two books help a lot.'
                    : 'Screen + front (selfie) camera.\n\n'
                        'Hold the phones screen to screen, 10–30 cm apart, with brightness at '
                        'maximum. Works on any phone, including iPhones.',
              ),
            ),
          ),
          const SizedBox(height: 20),
          Text('Speed: $_bitMs ms per bit'),
          Slider(
            value: _bitMs.toDouble(),
            min: 100,
            max: 400,
            divisions: 6,
            label: '$_bitMs ms',
            onChanged: (v) => setState(() => _bitMs = v.round()),
          ),
          const Text(
            'Each phone replies at the speed the other one used, so the two settings can differ. '
            'Start with 200 ms.',
            style: TextStyle(color: Colors.grey),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: _startSession,
            icon: const Icon(Icons.play_arrow),
            label: const Text('Start'),
          ),
        ],
      ),
    );
  }

  Widget _buildSession(BuildContext context, LinkController? link) {
    final cam = _camera;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(_mode == LinkMode.flashlight ? 'Chat · back to back' : 'Chat · face to face'),
        actions: [
          IconButton(
            tooltip: _exposureLocked ? 'Exposure locked (tap to unlock)' : 'Lock exposure',
            icon: Icon(_exposureLocked ? Icons.lock : Icons.lock_open),
            onPressed: () => _setExposureLock(!_exposureLocked),
          ),
          IconButton(
            tooltip: 'Stop',
            icon: const Icon(Icons.stop_circle_outlined),
            onPressed: () async {
              await _stopSession();
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      body: Column(
        children: [
          SizedBox(
            height: 110,
            child: Row(
              children: [
                SizedBox(
                  width: 110,
                  child: Container(
                    color: Colors.black,
                    child: _cameraError != null
                        ? const Center(child: Icon(Icons.error, color: Colors.red))
                        : cam == null || !cam.value.isInitialized
                            ? const Center(child: CircularProgressIndicator())
                            : AimedCameraPreview(controller: cam),
                  ),
                ),
                Expanded(child: SignalChart(history: _chart)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Row(
              children: [
                if (link != null && link.txPhase != TxPhase.idle)
                  const Padding(
                    padding: EdgeInsets.only(right: 8),
                    child: Icon(Icons.flashlight_on, size: 18),
                  ),
                Expanded(
                  child: Text(
                    _cameraError != null ? 'Camera error: $_cameraError' : (link?.status ?? 'Starting…'),
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                if (link?.decoder.bitMs != null)
                  Text('${link!.decoder.bitMs!.round()} ms/bit', style: theme.textTheme.bodySmall),
              ],
            ),
          ),
          const Divider(),
          Expanded(
            child: link == null || link.messages.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        'Type a message below. It is sent with light and the other phone '
                        'blinks back a confirmation (✓✓).',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    itemCount: link.messages.length,
                    itemBuilder: (_, i) => _bubble(context, link, link.messages[i]),
                  ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: const InputDecoration(
                        hintText: 'Message',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  IconButton.filled(
                    onPressed: link == null ? null : _send,
                    icon: const Icon(Icons.send),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bubble(BuildContext context, LinkController link, ChatMessage m) {
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, String label) = switch (m.status) {
      ChatStatus.queued => (Icons.schedule, 'Queued'),
      ChatStatus.sending => (Icons.flashlight_on, 'Sending (try ${m.attempts})'),
      ChatStatus.waiting => (Icons.hourglass_top, 'Waiting for ✓'),
      ChatStatus.resend => (Icons.refresh, 'Retrying'),
      ChatStatus.delivered => (Icons.done_all, 'Delivered'),
      ChatStatus.failed => (Icons.error_outline, 'Failed — tap to retry'),
    };
    final time = TimeOfDay.fromDateTime(m.time).format(context);
    return Align(
      alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onTap: m.status == ChatStatus.failed ? () => link.retry(m) : null,
        child: Container(
          constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          decoration: BoxDecoration(
            color: m.mine ? scheme.primaryContainer : scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Align(alignment: Alignment.centerLeft, child: SelectableText(m.text)),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(m.mine ? '$label · $time' : time,
                      style: Theme.of(context).textTheme.labelSmall),
                  if (m.mine) ...[
                    const SizedBox(width: 4),
                    Icon(icon,
                        size: 14,
                        color: m.status == ChatStatus.failed
                            ? scheme.error
                            : m.status == ChatStatus.delivered
                                ? scheme.primary
                                : null),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers.dart';
import '../../services/ai/ai_client.dart';
import '../../services/device_info.dart';
import '../ai/ai_widgets.dart';

/// Chat about the selected device. Shown only while the assistant is on.
class AssistantPage extends ConsumerStatefulWidget {
  const AssistantPage({super.key});

  @override
  ConsumerState<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends ConsumerState<AssistantPage> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final List<AiMessage> _messages = [];
  String _streaming = '';
  bool _busy = false;
  String? _error;
  bool _withDevice = true;
  bool _withLogs = false;
  StreamSubscription<String>? _sub;
  AiClient? _client;

  /// Bumped by every send and stop, so a send whose context fetch finishes
  /// after Stop is dropped.
  int _gen = 0;

  @override
  void dispose() {
    _sub?.cancel();
    _client?.close();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<String> _context() async {
    final parts = <String>[];
    final serial = ref.read(selectedSerialProvider);
    if (serial != null && _withDevice) {
      try {
        final d = await fetchDeviceDetails(ref.read(adbServiceProvider), serial);
        parts.add('Selected device: ${d.manufacturer ?? ''} ${d.model ?? ''} '
            '(serial $serial), Android ${d.androidVersion} (API ${d.apiLevel}), '
            'build ${d.buildId}, screen ${d.overrideSize ?? d.physicalSize} '
            '@ ${d.overrideDensity ?? d.physicalDensity} dpi, battery '
            '${d.batteryLevel}% ${d.batteryStatus ?? ''}.');
      } catch (_) {}
    }
    if (serial != null && _withLogs) {
      final excerpt = logExcerpt(ref.read(logcatControllerProvider), maxChars: 6000);
      if (excerpt.isNotEmpty) parts.add('Recent logcat (warnings and up):\n$excerpt');
    }
    return parts.join('\n\n');
  }

  Future<void> _send() async {
    final q = _input.text.trim();
    if (q.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _messages.add(AiMessage('user', q));
      _busy = true;
      _error = null;
      _streaming = '';
    });
    final gen = ++_gen;
    final ctx = await _context();
    if (!mounted || gen != _gen) return;
    final system = ctx.isEmpty ? AiPrompts.chat : '${AiPrompts.chat}\n\n$ctx';
    _client?.close();
    final client = _client = AiClient(ref.read(aiSettingsProvider));
    _sub = client.chat(system: system, messages: List.of(_messages)).listen(
      (t) {
        setState(() => _streaming += t);
        _toBottom();
      },
      onError: (Object e) => setState(() {
        _error = '$e';
        _finish();
      }),
      onDone: () => setState(_finish),
    );
  }

  void _finish() {
    if (_streaming.isNotEmpty) _messages.add(AiMessage('assistant', _streaming));
    _streaming = '';
    _busy = false;
  }

  void _stop() {
    _gen++;
    _sub?.cancel();
    _sub = null;
    _client?.close(); // aborts the HTTP request, not just our listener
    _client = null;
    setState(_finish);
  }

  void _toBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final s = ref.watch(aiSettingsProvider);
    final items = [
      ..._messages,
      if (_streaming.isNotEmpty) AiMessage('assistant', _streaming),
    ];
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Row(children: [
            Text('${s.provider.label} · ${s.effectiveModel}',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
            const Spacer(),
            FilterChip(
              label: const Text('Device info'),
              selected: _withDevice,
              onSelected: (v) => setState(() => _withDevice = v),
            ),
            const SizedBox(width: 8),
            FilterChip(
              label: const Text('Recent errors'),
              selected: _withLogs,
              onSelected: (v) => setState(() => _withLogs = v),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: 'New chat',
              onPressed: _busy ? null : () => setState(_messages.clear),
              icon: const Icon(Icons.delete_sweep_outlined),
            ),
          ]),
        ),
        Expanded(
          child: items.isEmpty
              ? Center(
                  child: Text(
                    'Ask about the selected device, a crash, or adb.',
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.all(16),
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final m = items[i];
                    final mine = m.role == 'user';
                    return Align(
                      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 720),
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: mine
                              ? scheme.primaryContainer
                              : scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: SelectableText(m.content),
                      ),
                    );
                  },
                ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(_error!, style: TextStyle(color: scheme.error)),
          ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            Expanded(
              // Multi-line fields turn Enter into a newline; take Enter here
              // so it sends, and let Shift+Enter through for a new line.
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.enter): _send,
                  const SingleActivator(LogicalKeyboardKey.numpadEnter): _send,
                },
                child: TextField(
                  key: const ValueKey('assistant.input'),
                  controller: _input,
                  minLines: 1,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    isDense: true,
                    hintText: 'Message (Enter to send, Shift+Enter for a new line)',
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            _busy
                ? IconButton.filledTonal(
                    onPressed: _stop, icon: const Icon(Icons.stop))
                : IconButton.filled(
                    onPressed: _send, icon: const Icon(Icons.send)),
          ]),
        ),
      ],
    );
  }
}

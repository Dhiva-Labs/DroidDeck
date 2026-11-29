import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/log_line.dart';
import '../../providers.dart';
import '../../services/ai/ai_client.dart';
import '../../services/logcat_controller.dart';

/// Streams one model answer into a dialog. [onUseFirstLine] adds a button
/// that hands the answer's first line back (used for shell commands).
Future<void> showAiAnswer(
  BuildContext context,
  WidgetRef ref, {
  required String title,
  required String system,
  required String prompt,
  String? useLabel,
  void Function(String firstLine)? onUseFirstLine,
}) {
  final settings = ref.read(aiSettingsProvider);
  return showDialog<void>(
    context: context,
    builder: (_) => _AiAnswerDialog(
      title: title,
      stream: () => AiClient(settings),
      system: system,
      prompt: prompt,
      useLabel: useLabel,
      onUseFirstLine: onUseFirstLine,
    ),
  );
}

class _AiAnswerDialog extends StatefulWidget {
  final String title;
  final AiClient Function() stream;
  final String system;
  final String prompt;
  final String? useLabel;
  final void Function(String firstLine)? onUseFirstLine;

  const _AiAnswerDialog({
    required this.title,
    required this.stream,
    required this.system,
    required this.prompt,
    this.useLabel,
    this.onUseFirstLine,
  });

  @override
  State<_AiAnswerDialog> createState() => _AiAnswerDialogState();
}

class _AiAnswerDialogState extends State<_AiAnswerDialog> {
  final _buf = StringBuffer();
  late final AiClient _client;
  StreamSubscription<String>? _sub;
  bool _done = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _client = widget.stream();
    _sub = _client
        .chat(
            system: widget.system,
            messages: [AiMessage('user', widget.prompt)])
        .listen(
      (t) => setState(() => _buf.write(t)),
      onError: (Object e) => setState(() {
        _error = '$e';
        _done = true;
      }),
      onDone: () => setState(() => _done = true),
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    _client.close();
    super.dispose();
  }

  String get _firstLine => firstCommandLine(_buf.toString());

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = _buf.toString();
    return AlertDialog(
      title: Row(children: [
        Icon(Icons.auto_awesome, size: 20, color: scheme.primary),
        const SizedBox(width: 10),
        Expanded(child: Text(widget.title)),
        if (!_done)
          const SizedBox(
              width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
      ]),
      content: SizedBox(
        width: 640,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (text.isEmpty && !_done)
                Text('Thinking…', style: TextStyle(color: scheme.onSurfaceVariant)),
              if (text.isNotEmpty) SelectableText(text),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: TextStyle(color: scheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (text.isNotEmpty)
          TextButton.icon(
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Copy'),
          ),
        if (widget.onUseFirstLine != null && _done && _firstLine.isNotEmpty)
          FilledButton.tonalIcon(
            onPressed: () {
              widget.onUseFirstLine!(_firstLine);
              Navigator.pop(context);
            },
            icon: const Icon(Icons.input, size: 16),
            label: Text(widget.useLabel ?? 'Use'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(_done ? 'Close' : 'Stop'),
        ),
      ],
    );
  }
}

/// The command in a model reply: its first non-empty line, skipping code
/// fences (```bash) and stripping inline backticks.
String firstCommandLine(String reply) {
  for (final l in reply.split(RegExp(r'[\r\n]'))) {
    final raw = l.trim();
    if (raw.startsWith('```')) continue;
    final t = raw.replaceAll(RegExp(r'^`+|`+$'), '').trim();
    if (t.isNotEmpty) return t;
  }
  return '';
}

/// Picks the log lines worth sending: warnings and above from the recent
/// view, or the tail of the view if there are none. Capped for small models.
String logExcerpt(LogcatController c, {int scan = 600, int maxChars = 12000}) {
  final n = c.viewLength;
  final start = n > scan ? n - scan : 0;
  final all = <LogLine>[for (var i = start; i < n; i++) c.viewAt(i)];
  var pick = all.where((l) => l.priorityRank >= 3).toList();
  if (pick.isEmpty) pick = all.length > 80 ? all.sublist(all.length - 80) : all;
  final lines = pick.map((l) => l.raw).toList();
  final out = <String>[];
  var size = 0;
  for (final l in lines.reversed) {
    if (size + l.length > maxChars) break;
    out.add(l);
    size += l.length + 1;
  }
  return out.reversed.join('\n');
}

/// Logcat toolbar button; renders nothing while the assistant is off.
class ExplainLogsButton extends ConsumerWidget {
  final LogcatController controller;
  const ExplainLogsButton({super.key, required this.controller});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(aiSettingsProvider.select((s) => s.assistantEnabled));
    if (!on) return const SizedBox.shrink();
    return IconButton(
      key: const ValueKey('logcat.explain'),
      tooltip: 'Explain errors with AI',
      onPressed: controller.viewLength == 0
          ? null
          : () {
              final excerpt = logExcerpt(controller);
              showAiAnswer(
                context,
                ref,
                title: 'Log explanation',
                system: AiPrompts.explainLogs,
                prompt: 'Logcat excerpt:\n\n$excerpt',
              );
            },
      icon: const Icon(Icons.auto_awesome_outlined),
    );
  }
}

/// Shell tab card: describe a task, get one command, insert it (never run).
class ShellAiCard extends ConsumerStatefulWidget {
  const ShellAiCard({super.key});

  @override
  ConsumerState<ShellAiCard> createState() => _ShellAiCardState();
}

class _ShellAiCardState extends ConsumerState<ShellAiCard> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _ask() {
    final q = _ctrl.text.trim();
    if (q.isEmpty) return;
    showAiAnswer(
      context,
      ref,
      title: 'Suggested command',
      system: AiPrompts.shellCommand,
      prompt: q,
      useLabel: 'Insert into shell',
      onUseFirstLine: (cmd) =>
          ref.read(terminalSessionProvider).insert(cmd),
    );
  }

  @override
  Widget build(BuildContext context) {
    final on = ref.watch(aiSettingsProvider.select((s) => s.assistantEnabled));
    if (!on) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(Icons.auto_awesome,
                    size: 16, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 8),
                Text('Command helper',
                    style: Theme.of(context).textTheme.titleSmall),
              ]),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('shell.aiAsk'),
                controller: _ctrl,
                onSubmitted: (_) => _ask(),
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                  hintText: 'e.g. show the 5 biggest apps',
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'The command is typed into the shell for you to review; '
                'it never runs on its own.',
                style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

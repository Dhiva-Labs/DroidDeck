import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers.dart';
import '../../services/agent/mcp_server.dart';
import '../../services/ai/ai_client.dart';
import '../../services/ai_settings.dart';

/// Settings → AI. Everything here starts switched off.
class AiSettingsSection extends ConsumerStatefulWidget {
  const AiSettingsSection({super.key});

  @override
  ConsumerState<AiSettingsSection> createState() => _AiSettingsSectionState();
}

class _AiSettingsSectionState extends ConsumerState<AiSettingsSection> {
  late final TextEditingController _port;
  late final TextEditingController _baseUrl;
  late final TextEditingController _model;
  late final TextEditingController _key;
  bool _showToken = false;
  String? _testResult;
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    final s = ref.read(aiSettingsProvider);
    _port = TextEditingController(text: '${s.bridgePort}');
    _baseUrl = TextEditingController(text: s.baseUrl);
    _model = TextEditingController(text: s.model);
    _key = TextEditingController(text: s.apiKey);
  }

  @override
  void dispose() {
    _port.dispose();
    _baseUrl.dispose();
    _model.dispose();
    _key.dispose();
    super.dispose();
  }

  AiSettings get _s => ref.read(aiSettingsProvider);
  Future<void> _set(AiSettings next) =>
      ref.read(aiSettingsProvider.notifier).update(next);

  Future<void> _saveAssistant() async {
    await _set(_s.copyWith(
      baseUrl: _baseUrl.text.trim(),
      model: _model.text.trim(),
      apiKey: _key.text.trim(),
    ));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Assistant settings saved')));
    }
  }

  Future<void> _test() async {
    await _saveAssistant();
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final client = AiClient(_s);
    try {
      final buf = StringBuffer();
      await for (final t in client.chat(
          system: 'Reply with the single word: ready',
          messages: const [AiMessage('user', 'ping')],
          maxTokens: 2000)) {
        buf.write(t);
      }
      _testResult = 'OK — model replied: ${buf.toString().trim()}';
    } catch (e) {
      _testResult = 'Failed: $e';
    } finally {
      client.close();
    }
    if (mounted) setState(() => _testing = false);
  }

  Future<void> _applyPort() async {
    final p = int.tryParse(_port.text.trim());
    if (p == null || p < 1024 || p > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Port must be 1024–65535')));
      return;
    }
    await _set(_s.copyWith(bridgePort: p));
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(aiSettingsProvider);
    final scheme = Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, color: scheme.onSurfaceVariant);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('AI (optional)', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        Text(
          'Off by default. DroidDeck works fully without AI, and nothing here '
          'runs or connects anywhere until you switch it on.',
          style: muted,
        ),
        const SizedBox(height: 16),
        _bridgeCard(s, scheme, muted),
        const SizedBox(height: 12),
        _assistantCard(s, scheme, muted),
      ],
    );
  }

  // ------------------------------------------------------------ bridge ---

  Widget _bridgeCard(AiSettings s, ColorScheme scheme, TextStyle muted) {
    final server = ref.watch(agentBridgeProvider);
    return Card(
      key: const ValueKey('ai.bridgeCard'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              key: const ValueKey('ai.bridgeEnabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Agent bridge (MCP)'),
              subtitle: const Text(
                  'Let Claude Code, Codex, OpenCode or any MCP client see your '
                  'devices, read logcat live and, if you allow it, control the '
                  'phone. Listens on 127.0.0.1 only and needs the token below.'),
              value: s.bridgeEnabled,
              onChanged: (v) => _set(s.copyWith(bridgeEnabled: v)),
            ),
            if (s.bridgeEnabled) ...[
              const Divider(),
              if (server != null)
                ListenableBuilder(
                  listenable: server,
                  builder: (_, _) => Text(
                    server.error ??
                        (server.running
                            ? 'Listening on ${s.bridgeUrl}'
                                '${server.lastClient != null ? ' · last client: ${server.lastClient}' : ''}'
                            : 'Starting…'),
                    style: TextStyle(
                        fontSize: 12,
                        color: server.error != null ? scheme.error : scheme.primary),
                  ),
                ),
              const SizedBox(height: 12),
              Row(children: [
                SizedBox(
                  width: 110,
                  child: TextField(
                    controller: _port,
                    keyboardType: TextInputType.number,
                    onSubmitted: (_) => _applyPort(),
                    decoration: const InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(),
                        labelText: 'Port'),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(onPressed: _applyPort, child: const Text('Apply')),
                const SizedBox(width: 16),
                Expanded(
                  child: SelectableText(
                    'Token: ${_showToken ? s.bridgeToken : '•' * 16}',
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  ),
                ),
                IconButton(
                  tooltip: _showToken ? 'Hide' : 'Show',
                  onPressed: () => setState(() => _showToken = !_showToken),
                  icon: Icon(_showToken ? Icons.visibility_off : Icons.visibility,
                      size: 18),
                ),
                IconButton(
                  tooltip: 'New token (disconnects current agents)',
                  onPressed: () =>
                      _set(s.copyWith(bridgeToken: AiSettings.newToken())),
                  icon: const Icon(Icons.autorenew, size: 18),
                ),
              ]),
              const SizedBox(height: 8),
              SwitchListTile(
                key: const ValueKey('ai.allowControl'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('Allow device control'),
                subtitle: const Text(
                    'Taps, swipes, typing, keys, opening links, launching and '
                    'force-stopping apps.'),
                value: s.bridgeAllowControl,
                onChanged: (v) => _set(s.copyWith(bridgeAllowControl: v)),
              ),
              SwitchListTile(
                key: const ValueKey('ai.allowShell'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('Allow shell commands'),
                subtitle: const Text(
                    'Any adb shell command, installing and uninstalling apps, '
                    'clearing app data. Only for agents you trust.'),
                value: s.bridgeAllowShell,
                onChanged: (v) => _set(s.copyWith(bridgeAllowShell: v)),
              ),
              Text('Read-only tools (devices, logcat, screenshots, UI tree, '
                  'packages, files, dumpsys) are always available while the '
                  'bridge is on.', style: muted),
              const SizedBox(height: 16),
              Text('Connect an agent', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 8),
              ..._snippets(s).map((e) => _Snippet(
                    label: e.$1,
                    text: e.$2,
                    shown: _showToken
                        ? e.$2
                        : e.$2.replaceAll(s.bridgeToken, '•' * 16),
                  )),
              if (server != null) _activity(server, scheme, muted),
            ],
          ],
        ),
      ),
    );
  }

  List<(String, String)> _snippets(AiSettings s) {
    final url = s.bridgeUrl, t = s.bridgeToken;
    return [
      (
        'Claude Code',
        'claude mcp add --transport http droiddeck $url '
            '--header "Authorization: Bearer $t"'
      ),
      (
        'Codex (~/.codex/config.toml)',
        '[mcp_servers.droiddeck]\nurl = "$url"\n'
            'http_headers = { "Authorization" = "Bearer $t" }'
      ),
      (
        'OpenCode (opencode.json)',
        '{\n  "mcp": {\n    "droiddeck": {\n      "type": "remote",\n'
            '      "url": "$url",\n'
            '      "headers": { "Authorization": "Bearer $t" }\n    }\n  }\n}'
      ),
      (
        'Other MCP clients (JSON)',
        '{\n  "mcpServers": {\n    "droiddeck": {\n      "type": "http",\n'
            '      "url": "$url",\n'
            '      "headers": { "Authorization": "Bearer $t" }\n    }\n  }\n}'
      ),
    ];
  }

  Widget _activity(McpServer server, ColorScheme scheme, TextStyle muted) {
    return ListenableBuilder(
      listenable: server,
      builder: (context, _) {
        final items = server.activity.take(12).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 16),
            Text('Agent activity', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            if (items.isEmpty) Text('Nothing yet.', style: muted),
            for (final a in items)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(children: [
                  Icon(a.ok ? Icons.check : Icons.block,
                      size: 14, color: a.ok ? scheme.primary : scheme.error),
                  const SizedBox(width: 6),
                  Text(
                    '${a.at.hour.toString().padLeft(2, '0')}:'
                    '${a.at.minute.toString().padLeft(2, '0')}:'
                    '${a.at.second.toString().padLeft(2, '0')}',
                    style: muted,
                  ),
                  const SizedBox(width: 8),
                  Text(a.tool, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(a.summary,
                        style: muted, overflow: TextOverflow.ellipsis),
                  ),
                ]),
              ),
          ],
        );
      },
    );
  }

  // --------------------------------------------------------- assistant ---

  Widget _assistantCard(AiSettings s, ColorScheme scheme, TextStyle muted) {
    final needsKey = s.provider != AiProvider.ollama;
    return Card(
      key: const ValueKey('ai.assistantCard'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              key: const ValueKey('ai.assistantEnabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Built-in assistant'),
              subtitle: const Text(
                  'Adds an Assistant tab, "Explain errors" in Logcat and a '
                  'command helper in Shell. Uses a model you choose: a local '
                  'one through Ollama, or your own API key.'),
              value: s.assistantEnabled,
              onChanged: (v) => _set(s.copyWith(assistantEnabled: v)),
            ),
            if (s.assistantEnabled) ...[
              const Divider(),
              const SizedBox(height: 8),
              DropdownButtonFormField<AiProvider>(
                initialValue: s.provider,
                decoration: const InputDecoration(
                    isDense: true, border: OutlineInputBorder(), labelText: 'Provider'),
                items: [
                  for (final p in AiProvider.values)
                    DropdownMenuItem(value: p, child: Text(p.label)),
                ],
                onChanged: (p) {
                  if (p == null || p == s.provider) return;
                  // A key belongs to one provider: never send it to another.
                  _baseUrl.clear();
                  _model.clear();
                  _key.clear();
                  _set(s.copyWith(provider: p, baseUrl: '', model: '', apiKey: ''));
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _baseUrl,
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  labelText: 'Base URL (empty = default)',
                  hintText: s.provider.defaultBaseUrl,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _model,
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  labelText: 'Model',
                  hintText: s.provider.defaultModel.isEmpty
                      ? 'the server\'s model id'
                      : s.provider.defaultModel,
                ),
              ),
              if (needsKey) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _key,
                  obscureText: true,
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    labelText: 'API key',
                    helperText: s.provider == AiProvider.anthropic
                        ? 'Or leave empty and set ANTHROPIC_API_KEY. Stored in '
                            'DroidDeck\'s local settings file.'
                        : 'Optional for local servers. Or set OPENAI_API_KEY.',
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Row(children: [
                FilledButton(onPressed: _saveAssistant, child: const Text('Save')),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _testing ? null : _test,
                  child: Text(_testing ? 'Testing…' : 'Test connection'),
                ),
              ]),
              if (_testResult != null) ...[
                const SizedBox(height: 8),
                Text(_testResult!,
                    style: TextStyle(
                        fontSize: 12,
                        color: _testResult!.startsWith('OK')
                            ? scheme.primary
                            : scheme.error)),
              ],
              const SizedBox(height: 8),
              Text(
                s.provider == AiProvider.ollama
                    ? 'Nothing leaves this computer. Install Ollama and pull a '
                        'model, e.g. ollama pull llama3.2.'
                    : 'Log excerpts and device facts you ask about are sent to '
                        '${s.effectiveBaseUrl}.',
                style: muted,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Snippet extends StatelessWidget {
  final String label;
  final String text;

  /// What's displayed; [text] (with the real token) is what Copy copies.
  final String shown;
  const _Snippet({required this.label, required this.text, required this.shown});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant)),
                  const SizedBox(height: 4),
                  SelectableText(shown,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Copy',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: text));
                ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('$label config copied')));
              },
              icon: const Icon(Icons.copy, size: 16),
            ),
          ],
        ),
      ),
    );
  }
}

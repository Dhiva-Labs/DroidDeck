import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// Which backend the built-in assistant talks to.
enum AiProvider {
  ollama('Ollama (local)', 'http://127.0.0.1:11434', 'llama3.2'),
  anthropic('Claude API', 'https://api.anthropic.com', 'claude-opus-5-5'),
  openai('OpenAI-compatible', 'http://127.0.0.1:1234/v1', '');

  final String label;
  final String defaultBaseUrl;
  final String defaultModel;
  const AiProvider(this.label, this.defaultBaseUrl, this.defaultModel);

  static AiProvider parse(String? s) =>
      AiProvider.values.firstWhere((p) => p.name == s,
          orElse: () => AiProvider.ollama);
}

/// Everything AI-related, all of it off by default.
///
/// Two independent features:
///  * the **agent bridge** — a loopback-only MCP server that lets an external
///    agent (Claude Code, Codex, OpenCode, …) drive the phone, and
///  * the **assistant** — DroidDeck itself calling a model to explain logs,
///    suggest shell commands and chat about the device.
class AiSettings {
  final bool bridgeEnabled;
  final int bridgePort;
  final String bridgeToken;

  /// Taps, swipes, typing, key events, launching and stopping apps.
  final bool bridgeAllowControl;

  /// Arbitrary `adb shell` commands, installs, uninstalls, clearing data.
  final bool bridgeAllowShell;

  final bool assistantEnabled;
  final AiProvider provider;
  final String baseUrl;
  final String model;
  final String apiKey;

  const AiSettings({
    this.bridgeEnabled = false,
    this.bridgePort = defaultPort,
    this.bridgeToken = '',
    this.bridgeAllowControl = false,
    this.bridgeAllowShell = false,
    this.assistantEnabled = false,
    this.provider = AiProvider.ollama,
    this.baseUrl = '',
    this.model = '',
    this.apiKey = '',
  });

  static const defaultPort = 8765;

  String get effectiveBaseUrl =>
      baseUrl.trim().isEmpty ? provider.defaultBaseUrl : baseUrl.trim();
  String get effectiveModel =>
      model.trim().isEmpty ? provider.defaultModel : model.trim();
  String get bridgeUrl => 'http://127.0.0.1:$bridgePort/mcp';

  AiSettings copyWith({
    bool? bridgeEnabled,
    int? bridgePort,
    String? bridgeToken,
    bool? bridgeAllowControl,
    bool? bridgeAllowShell,
    bool? assistantEnabled,
    AiProvider? provider,
    String? baseUrl,
    String? model,
    String? apiKey,
  }) =>
      AiSettings(
        bridgeEnabled: bridgeEnabled ?? this.bridgeEnabled,
        bridgePort: bridgePort ?? this.bridgePort,
        bridgeToken: bridgeToken ?? this.bridgeToken,
        bridgeAllowControl: bridgeAllowControl ?? this.bridgeAllowControl,
        bridgeAllowShell: bridgeAllowShell ?? this.bridgeAllowShell,
        assistantEnabled: assistantEnabled ?? this.assistantEnabled,
        provider: provider ?? this.provider,
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        apiKey: apiKey ?? this.apiKey,
      );

  static const _p = 'ai.';

  static AiSettings load(SharedPreferences prefs) {
    var token = prefs.getString('${_p}bridgeToken') ?? '';
    if (token.isEmpty) {
      token = newToken();
      prefs.setString('${_p}bridgeToken', token);
    }
    return AiSettings(
      bridgeEnabled: prefs.getBool('${_p}bridgeEnabled') ?? false,
      bridgePort: prefs.getInt('${_p}bridgePort') ?? defaultPort,
      bridgeToken: token,
      bridgeAllowControl: prefs.getBool('${_p}bridgeAllowControl') ?? false,
      bridgeAllowShell: prefs.getBool('${_p}bridgeAllowShell') ?? false,
      assistantEnabled: prefs.getBool('${_p}assistantEnabled') ?? false,
      provider: AiProvider.parse(prefs.getString('${_p}provider')),
      baseUrl: prefs.getString('${_p}baseUrl') ?? '',
      model: prefs.getString('${_p}model') ?? '',
      apiKey: prefs.getString('${_p}apiKey') ?? '',
    );
  }

  Future<void> save(SharedPreferences prefs) async {
    await prefs.setBool('${_p}bridgeEnabled', bridgeEnabled);
    await prefs.setInt('${_p}bridgePort', bridgePort);
    await prefs.setString('${_p}bridgeToken', bridgeToken);
    await prefs.setBool('${_p}bridgeAllowControl', bridgeAllowControl);
    await prefs.setBool('${_p}bridgeAllowShell', bridgeAllowShell);
    await prefs.setBool('${_p}assistantEnabled', assistantEnabled);
    await prefs.setString('${_p}provider', provider.name);
    await prefs.setString('${_p}baseUrl', baseUrl);
    await prefs.setString('${_p}model', model);
    await prefs.setString('${_p}apiKey', apiKey);
  }

  /// 32 hex chars from a CSPRNG.
  static String newToken() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
  }
}

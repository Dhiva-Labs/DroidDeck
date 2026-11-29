import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../ai_settings.dart';

class AiMessage {
  final String role; // 'user' | 'assistant'
  final String content;
  const AiMessage(this.role, this.content);
}

class AiException implements Exception {
  final String message;
  AiException(this.message);
  @override
  String toString() => message;
}

/// Streams a chat completion from Ollama, the Claude API or any
/// OpenAI-compatible server, over plain dart:io HTTP — no SDKs.
class AiClient {
  final AiSettings settings;
  final HttpClient _http;

  AiClient(this.settings, {HttpClient? http})
      : _http = http ?? (HttpClient()..connectionTimeout = const Duration(seconds: 10));

  void close() => _http.close(force: true);

  String _join(String path) {
    final base = settings.effectiveBaseUrl.replaceAll(RegExp(r'/+$'), '');
    return '$base$path';
  }

  /// Yields text as it is generated.
  Stream<String> chat({
    required String system,
    required List<AiMessage> messages,
    int maxTokens = 16000,
  }) async* {
    final model = settings.effectiveModel;
    if (model.isEmpty) throw AiException('Set a model in Settings → AI.');
    switch (settings.provider) {
      case AiProvider.ollama:
        yield* _ndjson(
          _join('/api/chat'),
          {
            'model': model,
            'stream': true,
            'messages': [
              {'role': 'system', 'content': system},
              for (final m in messages) {'role': m.role, 'content': m.content},
            ],
          },
          const {},
          (j) {
            if (j['done'] == true && j['done_reason'] == 'length') {
              throw AiException(_cutOff);
            }
            return (j['message'] as Map?)?['content'] as String?;
          },
        );
      case AiProvider.anthropic:
        final key = settings.apiKey.trim().isNotEmpty
            ? settings.apiKey.trim()
            : (Platform.environment['ANTHROPIC_API_KEY'] ?? '');
        if (key.isEmpty) {
          throw AiException('Add a Claude API key in Settings → AI.');
        }
        yield* _sse(
          _join('/v1/messages'),
          {
            'model': model,
            'max_tokens': maxTokens,
            'stream': true,
            'system': system,
            'fallbacks': 'default',
            'messages': [
              for (final m in messages) {'role': m.role, 'content': m.content},
            ],
          },
          {
            'x-api-key': key,
            'anthropic-version': '2026-10-21',
            'anthropic-beta': 'server-side-fallback-2026-07-01',
          },
          (j) {
            if (j['type'] == 'message_delta') {
              final stop = (j['delta'] as Map?)?['stop_reason'];
              if (stop == 'refusal') {
                throw AiException('The model declined this request.');
              }
              if (stop == 'max_tokens') throw AiException(_cutOff);
            }
            final d = j['delta'];
            if (j['type'] == 'content_block_delta' &&
                d is Map &&
                d['type'] == 'text_delta') {
              return d['text'] as String?;
            }
            return null;
          },
        );
      case AiProvider.openai:
        final key = settings.apiKey.trim().isNotEmpty
            ? settings.apiKey.trim()
            : (Platform.environment['OPENAI_API_KEY'] ?? '');
        yield* _sse(
          _join('/chat/completions'),
          // No max_tokens: OpenAI's reasoning models reject it, and other
          // compatible servers apply their own limit.
          {
            'model': model,
            'stream': true,
            'messages': [
              {'role': 'system', 'content': system},
              for (final m in messages) {'role': m.role, 'content': m.content},
            ],
          },
          {if (key.isNotEmpty) 'authorization': 'Bearer $key'},
          (j) {
            final choices = j['choices'];
            if (choices is List && choices.isNotEmpty) {
              final c = choices.first as Map;
              final finish = c['finish_reason'];
              if (finish == 'error') {
                throw AiException('The server reported an error mid-reply.');
              }
              if (finish == 'length') throw AiException(_cutOff);
              return (c['delta'] as Map?)?['content'] as String?;
            }
            return null;
          },
        );
    }
  }

  Future<HttpClientResponse> _post(
      String url, Map<String, Object?> body, Map<String, String> headers) async {
    final uri = Uri.parse(url);
    final req = await _http.postUrl(uri);
    req.headers.contentType = ContentType.json;
    headers.forEach(req.headers.set);
    // A fixed Content-Length rather than chunked encoding: some small local
    // servers can't read chunked request bodies.
    final bytes = utf8.encode(jsonEncode(body));
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close();
    if (res.statusCode >= 400) {
      final text = await utf8.decoder.bind(res).join();
      String msg = text;
      try {
        final j = jsonDecode(text);
        if (j is Map) {
          final e = j['error'];
          msg = e is Map ? '${e['message'] ?? e}' : '${e ?? text}';
        }
      } catch (_) {}
      if (settings.provider == AiProvider.ollama && res.statusCode == 404) {
        msg += '. Download it with: ollama pull ${settings.effectiveModel}';
      }
      throw AiException('${res.statusCode} from ${uri.host}: $msg');
    }
    return res;
  }

  Stream<String> _ndjson(String url, Map<String, Object?> body,
      Map<String, String> headers, String? Function(Map j) pick) async* {
    final res = await _post(url, body, headers).catchError(
        (Object e) => throw _friendly(e, url));
    await for (final line
        in res.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.trim().isEmpty) continue;
      final j = jsonDecode(line);
      if (j is Map && j['error'] != null) throw AiException('${j['error']}');
      final t = j is Map ? pick(j) : null;
      if (t != null && t.isNotEmpty) yield t;
    }
  }

  Stream<String> _sse(String url, Map<String, Object?> body,
      Map<String, String> headers, String? Function(Map j) pick) async* {
    final res = await _post(url, body, headers).catchError(
        (Object e) => throw _friendly(e, url));
    await for (final line
        in res.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.startsWith('error:')) {
        throw AiException(line.substring(6).trim());
      }
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty || data == '[DONE]') continue;
      final j = jsonDecode(data);
      if (j is Map && j['error'] != null) {
        final e = j['error'];
        throw AiException('${e is Map ? (e['message'] ?? e) : e}');
      }
      final t = j is Map ? pick(j) : null;
      if (t != null && t.isNotEmpty) yield t;
    }
  }

  static const _cutOff =
      'The reply was cut off: the model hit its output limit.';

  Object _friendly(Object e, String url) {
    if (e is SocketException) {
      final hint = settings.provider == AiProvider.ollama
          ? ' Is Ollama running? (ollama serve)'
          : '';
      return AiException('Could not reach $url.$hint');
    }
    return e;
  }
}

/// System prompts for the assistant's three jobs. Kept short: local models
/// have small context windows.
class AiPrompts {
  static const base =
      'You are the assistant inside DroidDeck, a Linux desktop app for '
      'Android developers that wraps adb. Be concise and practical. Use '
      'Markdown sparingly.';

  static const explainLogs = '$base The user shares Android logcat lines. '
      'Identify the actual problem (the root exception or failing component, '
      'not the noise), explain it in plain words, and give the most likely '
      'fixes. Quote the key line. If the log shows nothing wrong, say so.';

  static const shellCommand = '$base Turn the user\'s request into ONE '
      'command to run inside `adb shell` on the device (toybox/Android '
      'shell, not the host). Reply with the command alone on the first line, '
      'no code fence, then one short line explaining it. Prefer safe, '
      'read-only commands; warn clearly if the command changes or deletes '
      'anything.';

  static const chat = '$base Answer questions about the connected device and '
      'Android development. Device facts, when present, are provided below.';
}

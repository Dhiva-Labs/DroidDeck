import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// What a tool is allowed to do. Read tools are always on while the bridge
/// runs; the other two tiers each need their own switch in Settings.
enum ToolTier { read, control, shell }

class McpResult {
  final List<Map<String, Object?>> content;
  final bool isError;

  const McpResult(this.content, {this.isError = false});

  factory McpResult.text(String text, {bool isError = false}) =>
      McpResult([{'type': 'text', 'text': text}], isError: isError);

  factory McpResult.json(Object? value) =>
      McpResult.text(const JsonEncoder.withIndent(' ').convert(value));

  factory McpResult.image(Uint8List png, {String? caption}) => McpResult([
        {'type': 'image', 'data': base64Encode(png), 'mimeType': 'image/png'},
        if (caption != null) {'type': 'text', 'text': caption},
      ]);

  Map<String, Object?> toJson() =>
      {'content': content, if (isError) 'isError': true};
}

class McpTool {
  final String name;
  final String description;
  final ToolTier tier;
  final Map<String, Object?> properties;
  final List<String> required;
  final Future<McpResult> Function(Map<String, Object?> args) run;

  const McpTool({
    required this.name,
    required this.description,
    required this.tier,
    required this.run,
    this.properties = const {},
    this.required = const [],
  });

  /// Every tool is listed whatever the switches say: the server can't tell
  /// connected clients the list changed, so a tier switched on later would
  /// otherwise stay invisible until they reconnect. Calls are gated instead.
  Map<String, Object?> toJson() => {
        'name': name,
        'description': switch (tier) {
          ToolTier.read => description,
          ToolTier.control =>
            '$description Needs "Allow device control" in DroidDeck.',
          ToolTier.shell =>
            '$description Needs "Allow shell commands" in DroidDeck.',
        },
        'inputSchema': {
          'type': 'object',
          'properties': properties,
          if (required.isNotEmpty) 'required': required,
        },
        'annotations': {
          'readOnlyHint': tier == ToolTier.read,
          'destructiveHint': tier == ToolTier.shell,
          'openWorldHint': false,
        },
      };
}

/// One line in the bridge's activity log, shown in the app.
class AgentActivity {
  final DateTime at;
  final String tool;
  final String summary;
  final bool ok;

  const AgentActivity(this.at, this.tool, this.summary, this.ok);
}

/// A minimal MCP server (Streamable HTTP transport, JSON responses only)
/// built on dart:io — no dependencies.
///
/// Security model: binds 127.0.0.1 only, requires a bearer token, rejects
/// browser-originated requests whose Origin is not loopback (DNS rebinding),
/// and gates tools by [ToolTier] at call time.
class McpServer extends ChangeNotifier {
  static const supportedVersions = ['2025-11-25', '2025-06-18', '2025-03-26'];
  static const maxLog = 200;

  final List<McpTool> tools;
  final String token;
  final int port;
  final String version;
  bool Function(ToolTier tier) permits;

  McpServer({
    required this.tools,
    required this.token,
    required this.port,
    required this.permits,
    this.version = '0.0.0',
  });

  HttpServer? _http;
  bool _disposed = false;
  String? error;
  int clients = 0;
  String? lastClient;
  final List<AgentActivity> activity = [];

  bool get running => _http != null;

  Future<void> start() async {
    if (_http != null || _disposed) return;
    try {
      _http = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      error = null;
      _http!.listen(_handle, onError: (_) {});
      debugPrint('[DroidDeck] agent bridge listening on 127.0.0.1:$port');
    } catch (e) {
      error = 'could not listen on 127.0.0.1:$port ($e)';
    }
    _notify();
  }

  Future<void> stop() async {
    final h = _http;
    _http = null;
    await h?.close(force: true);
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _log(String tool, String summary, bool ok) {
    activity.insert(0, AgentActivity(DateTime.now(), tool, summary, ok));
    if (activity.length > maxLog) activity.removeLast();
    _notify();
  }

  static bool _loopbackOrigin(String origin) {
    final u = Uri.tryParse(origin);
    if (u == null) return false;
    return u.host == 'localhost' || u.host == '127.0.0.1' || u.host == '[::1]' ||
        u.host == '::1';
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      final origin = req.headers.value('origin');
      if (origin != null && !_loopbackOrigin(origin)) {
        return _plain(res, HttpStatus.forbidden, 'origin not allowed');
      }
      if (req.uri.path != '/mcp') {
        return _plain(res, HttpStatus.notFound, 'DroidDeck agent bridge: use /mcp');
      }
      final auth = req.headers.value('authorization') ?? '';
      if (auth != 'Bearer $token') {
        return _plain(res, HttpStatus.unauthorized, 'missing or wrong bearer token');
      }
      switch (req.method) {
        case 'POST':
          break;
        case 'DELETE':
          return _plain(res, HttpStatus.ok, '');
        default:
          res.headers.set('allow', 'POST, DELETE');
          return _plain(res, HttpStatus.methodNotAllowed, 'POST only');
      }
      final body = await utf8.decoder.bind(req).join();
      final Object? msg;
      try {
        msg = jsonDecode(body);
      } catch (_) {
        return _json(res, _error(null, -32700, 'parse error'));
      }
      if (msg is List) {
        final out = <Object?>[];
        for (final m in msg) {
          final r = await handleMessage(m);
          if (r != null) out.add(r);
        }
        if (out.isEmpty) return _plain(res, HttpStatus.accepted, '');
        return _json(res, out);
      }
      final r = await handleMessage(msg);
      if (r == null) return _plain(res, HttpStatus.accepted, '');
      return _json(res, r);
    } catch (e) {
      try {
        _plain(res, HttpStatus.internalServerError, '$e');
      } catch (_) {}
    }
  }

  void _plain(HttpResponse res, int status, String text) {
    res.statusCode = status;
    res.headers.contentType = ContentType.text;
    res.write(text);
    res.close();
  }

  void _json(HttpResponse res, Object? value) {
    res.statusCode = HttpStatus.ok;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(value));
    res.close();
  }

  static Map<String, Object?> _error(Object? id, int code, String message) => {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      };

  static Map<String, Object?> _ok(Object? id, Object? result) =>
      {'jsonrpc': '2.0', 'id': id, 'result': result};

  /// Handles one JSON-RPC message; null for notifications and responses.
  @visibleForTesting
  Future<Map<String, Object?>?> handleMessage(Object? msg) async {
    if (msg is! Map) return _error(null, -32600, 'invalid request');
    final id = msg['id'];
    final method = msg['method'];
    if (method is! String) return null; // a response from the client
    final isNotification = !msg.containsKey('id');
    final params = msg['params'] is Map
        ? Map<String, Object?>.from(msg['params'] as Map)
        : <String, Object?>{};

    switch (method) {
      case 'initialize':
        final asked = params['protocolVersion'];
        final info = params['clientInfo'];
        clients++;
        lastClient = info is Map ? '${info['name'] ?? 'client'}' : 'client';
        _log('connect', lastClient!, true);
        return _ok(id, {
          'protocolVersion':
              supportedVersions.contains(asked) ? asked : supportedVersions.first,
          'capabilities': {
            'tools': {'listChanged': false},
          },
          'serverInfo': {'name': 'droiddeck', 'version': version},
          'instructions': instructions,
        });
      case 'ping':
        return isNotification ? null : _ok(id, {});
      case 'tools/list':
        return _ok(id, {
          'tools': [for (final t in tools) t.toJson()],
        });
      case 'tools/call':
        return _ok(id, (await callTool(params)).toJson());
      default:
        if (isNotification) return null;
        return _error(id, -32601, 'method not found: $method');
    }
  }

  @visibleForTesting
  Future<McpResult> callTool(Map<String, Object?> params) async {
    final name = params['name'];
    final args = params['arguments'] is Map
        ? Map<String, Object?>.from(params['arguments'] as Map)
        : <String, Object?>{};
    McpTool? tool;
    for (final t in tools) {
      if (t.name == name) tool = t;
    }
    if (tool == null) return McpResult.text('unknown tool: $name', isError: true);
    final summary = _summarize(args);
    if (!permits(tool.tier)) {
      _log(tool.name, 'blocked: $summary', false);
      final what = tool.tier == ToolTier.shell
          ? '"Allow shell commands"'
          : '"Allow device control"';
      return McpResult.text(
          '${tool.name} is turned off. The user can enable $what in '
          'DroidDeck → Settings → AI.',
          isError: true);
    }
    try {
      final r = await tool.run(args);
      _log(tool.name, summary, !r.isError);
      return r;
    } catch (e) {
      _log(tool.name, '$summary — $e', false);
      return McpResult.text('${tool.name} failed: $e', isError: true);
    }
  }

  static String _summarize(Map<String, Object?> args) {
    final s = args.entries
        .where((e) => e.key != 'serial')
        .map((e) => '${e.key}=${e.value}')
        .join(' ');
    return s.length > 120 ? '${s.substring(0, 117)}…' : s;
  }

  static const instructions =
      'DroidDeck drives Android devices over adb on the user\'s Linux desktop. '
      'Most tools take an optional `serial`; without it they act on the device '
      'selected in DroidDeck (or the only one online). For live logs, call '
      'logcat_read repeatedly, passing the returned `cursor` back as `since`, '
      'with `wait_ms` to long-poll for new lines. To interact with the screen, '
      'call ui_tree to find element bounds (or take a screenshot), then tap '
      'the centre of an element. Control and shell tools may be disabled by '
      'the user; if a call says so, ask the user rather than working around it.';
}

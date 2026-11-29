import 'dart:convert';
import 'dart:io';

import 'package:droid_deck/services/adb_service.dart';
import 'package:droid_deck/services/agent/device_tools.dart';
import 'package:droid_deck/services/agent/log_tap.dart';
import 'package:droid_deck/services/agent/mcp_server.dart';
import 'package:droid_deck/services/agent/ui_tree.dart';
import 'package:droid_deck/services/ai/ai_client.dart';
import 'package:droid_deck/services/ai_settings.dart';
import 'package:droid_deck/services/app_manager.dart';
import 'package:droid_deck/services/file_explorer.dart';
import 'package:droid_deck/services/terminal_session.dart';
import 'package:droid_deck/ui/ai/ai_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

McpServer _server({
  bool control = false,
  int port = 0,
  String token = 'secret',
}) {
  final tools = [
    McpTool(
      name: 'echo',
      description: 'echo',
      tier: ToolTier.read,
      run: (a) async => McpResult.text('${a['msg']}'),
    ),
    McpTool(
      name: 'poke',
      description: 'poke',
      tier: ToolTier.control,
      run: (a) async => McpResult.text('poked'),
    ),
    McpTool(
      name: 'boom',
      description: 'boom',
      tier: ToolTier.read,
      run: (a) async => throw AdbException('device went away'),
    ),
  ];
  return McpServer(
    tools: tools,
    token: token,
    port: port,
    permits: (t) => t == ToolTier.read || (t == ToolTier.control && control),
  );
}

void main() {
  group('McpServer JSON-RPC', () {
    test('initialize negotiates a supported version', () async {
      final s = _server();
      final r = await s.handleMessage({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': {
          'protocolVersion': '2025-06-18',
          'clientInfo': {'name': 'claude-code'},
        },
      });
      final result = r!['result'] as Map;
      expect(result['protocolVersion'], '2025-06-18');
      expect((result['serverInfo'] as Map)['name'], 'droiddeck');
      expect(s.lastClient, 'claude-code');

      final r2 = await s.handleMessage({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'initialize',
        'params': {'protocolVersion': '1999-01-01'},
      });
      expect((r2!['result'] as Map)['protocolVersion'],
          McpServer.supportedVersions.first);
    });

    test('notifications get no response', () async {
      final s = _server();
      expect(
          await s.handleMessage(
              {'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
          isNull);
    });

    test('tools/list lists every tool; gated ones name their switch',
        () async {
      final s = _server(); // control off
      final r = await s
          .handleMessage({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'});
      final tools = [
        for (final t in (r!['result'] as Map)['tools'] as List) t as Map,
      ];
      expect(tools.map((t) => t['name']), ['echo', 'poke', 'boom']);
      expect(tools[0]['description'], 'echo');
      expect(tools[1]['description'], contains('Allow device control'));
    });

    test('blocked and failing calls come back as tool errors', () async {
      final s = _server();
      final blocked = await s.callTool({'name': 'poke', 'arguments': {}});
      expect(blocked.isError, isTrue);
      expect(blocked.content.first['text'], contains('Allow device control'));

      final failed = await s.callTool({'name': 'boom'});
      expect(failed.isError, isTrue);
      expect(failed.content.first['text'], contains('device went away'));

      final ok = await s.callTool({
        'name': 'echo',
        'arguments': {'msg': 'hi'},
      });
      expect(ok.isError, isFalse);
      expect(ok.content.first['text'], 'hi');
      expect(s.activity.map((a) => a.ok), [true, false, false]);
    });

    test('unknown method is -32601', () async {
      final r = await _server()
          .handleMessage({'jsonrpc': '2.0', 'id': 9, 'method': 'nope'});
      expect((r!['error'] as Map)['code'], -32601);
    });
  });

  group('McpServer over HTTP', () {
    late McpServer s;
    late int port;
    late HttpClient http;

    setUp(() async {
      // Find a free port.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      port = probe.port;
      await probe.close();
      s = _server(port: port);
      await s.start();
      http = HttpClient();
    });

    tearDown(() async {
      http.close(force: true);
      await s.stop();
    });

    Future<(int, String)> post(Object body,
        {String? token = 'secret', String? origin}) async {
      final req =
          await http.postUrl(Uri.parse('http://127.0.0.1:$port/mcp'));
      req.headers.contentType = ContentType.json;
      if (token != null) req.headers.set('authorization', 'Bearer $token');
      if (origin != null) req.headers.set('origin', origin);
      req.write(jsonEncode(body));
      final res = await req.close();
      return (res.statusCode, await utf8.decoder.bind(res).join());
    }

    test('rejects a missing or wrong token', () async {
      final ping = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'};
      expect((await post(ping, token: null)).$1, 401);
      expect((await post(ping, token: 'nope')).$1, 401);
      expect((await post(ping)).$1, 200);
    });

    test('rejects a non-loopback browser origin', () async {
      final ping = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'};
      expect((await post(ping, origin: 'https://evil.example')).$1, 403);
      expect((await post(ping, origin: 'http://localhost:3000')).$1, 200);
    });

    test('notification is 202, call returns JSON', () async {
      final n = await post(
          {'jsonrpc': '2.0', 'method': 'notifications/initialized'});
      expect(n.$1, 202);
      final c = await post({
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/call',
        'params': {
          'name': 'echo',
          'arguments': {'msg': 'over http'},
        },
      });
      expect(c.$1, 200);
      final j = jsonDecode(c.$2) as Map;
      expect(((j['result'] as Map)['content'] as List).first['text'],
          'over http');
    });
  });

  group('LogTap', () {
    const lines = [
      '11-30 10:00:00.000  100  100 I ActivityManager: Start proc 4242:com.example/u0a1',
      '11-30 10:00:01.000 4242 4242 D Example : hello',
      '11-30 10:00:02.000 4242 4250 E AndroidRuntime: FATAL EXCEPTION: main',
      '11-30 10:00:02.001 4242 4250 E AndroidRuntime: java.lang.NullPointerException',
    ];

    test('cursor follows new lines and filters apply', () async {
      final tap = LogTap(AdbService(), 'emulator-5554');
      for (final l in lines) {
        tap.add(l);
      }
      var r = await tap.read(start: false);
      expect(r.lines, hasLength(4));
      expect(r.cursor, 4);

      r = await tap.read(start: false, since: 4);
      expect(r.lines, isEmpty);

      tap.add('11-30 10:00:03.000 4242 4242 W Example : later');
      r = await tap.read(start: false, since: 4);
      expect(r.lines.single.message, 'later');

      r = await tap.read(start: false, minRank: 4);
      expect(r.lines, hasLength(2));
      r = await tap.read(start: false, pid: 100);
      expect(r.lines.single.tag, 'ActivityManager');
      r = await tap.read(start: false, text: 'nullpointer');
      expect(r.lines, hasLength(1));
      r = await tap.read(start: false, limit: 2);
      expect(r.truncated, isTrue);
      expect(r.lines.last.message, 'later');
    });

    test('lines dropped after the cursor are flagged', () async {
      final tap = LogTap(AdbService(), 's');
      tap.add(lines[0]);
      final c = (await tap.read(start: false)).cursor;
      for (var i = 0; i < LogTap.capacity + 1; i++) {
        tap.add(lines[1]);
      }
      final r = await tap.read(start: false, since: c);
      expect(r.gap, contains('dropped'));
      expect((await tap.read(start: false, since: r.cursor)).gap, isNull);
    });

    test('a failed logcat is an error, not an empty read', () async {
      final tap = LogTap(AdbService(), 'gone')
        ..error = "logcat exited (code 1): error: device 'gone' not found";
      await expectLater(
          tap.read(start: false),
          throwsA(isA<AdbException>()
              .having((e) => e.message, 'message', contains('not found'))));
    });

    test('cursors are shared across devices', () async {
      final reg = LogTapRegistry(AdbService());
      final a = reg.forSerial('a'), b = reg.forSerial('b');
      b.add(lines[0]); // b's history, before the cursor
      a.add(lines[1]);
      final c = (await a.read(start: false)).cursor;
      b.add(lines[2]); // after the cursor
      final r = await b.read(start: false, since: c);
      expect(r.lines.single.raw, lines[2]);
      expect(r.cursor, greaterThan(c));
    });

    test('concurrent first reads start a single logcat', () async {
      final dir = await Directory.systemTemp.createTemp('dd-fake-adb');
      addTearDown(() => dir.delete(recursive: true));
      final starts = File('${dir.path}/starts');
      final adb = File('${dir.path}/adb')
        ..writeAsStringSync('#!/bin/sh\n'
            'echo start >> "${starts.path}"\n'
            'for i in 1 2 3; do echo "11-30 10:00:00.000  1  1 I Fake: tick"; done\n'
            'exec sleep 600\n');
      await Process.run('chmod', ['+x', adb.path]);
      final tap = LogTap(AdbService()..configure(adb.path), 'emulator-5554');
      addTearDown(tap.stop);
      final rs = await Future.wait([tap.read(), tap.read()]);
      expect(rs.every((r) => r.lines.length == 3), isTrue);
      expect(starts.readAsLinesSync(), hasLength(1));
    });
  });

  group('device tools', () {
    test('dumpsys accepts only read-only arguments', () async {
      for (final ok in [
        'battery',
        'activity top',
        'meminfo com.example.app',
        'gfxinfo com.example.app framestats',
        'window displays',
        'package com.android.settings',
      ]) {
        expect(isReadOnlyDumpsys(ok), isTrue, reason: ok);
      }
      for (final bad in [
        'battery set level 1',
        'battery unplug',
        'battery reset',
        'deviceidle force-idle',
        'deviceidle whitelist -com.whatsapp',
        'batterystats --reset',
        'procstats --clear',
        'gfxinfo com.example.app reset',
        'battery; reboot',
        '--checkin',
      ]) {
        expect(isReadOnlyDumpsys(bad), isFalse, reason: bad);
      }
      final adb = AdbService();
      final tool = buildDeviceTools(DeviceToolDeps(
        adb: adb,
        apps: AppManagerService(adb),
        files: FileExplorerService(adb),
        taps: LogTapRegistry(adb),
        selectedSerial: () => null,
      )).firstWhere((t) => t.name == 'dumpsys');
      await expectLater(
          tool.run({'serial': 'x', 'service': 'battery set level 1'}),
          throwsA(isA<AdbException>()
              .having((e) => e.message, 'message', contains('read-only'))));
    });

    test('an unknown or offline serial is refused before adb runs', () async {
      final dir = await Directory.systemTemp.createTemp('dd-fake-adb');
      addTearDown(() => dir.delete(recursive: true));
      final adbPath = '${dir.path}/adb';
      File(adbPath).writeAsStringSync('#!/bin/sh\n'
          'case "\$1" in devices) printf "List of devices attached\\n'
          'emulator-5554\\tdevice product:p model:m device:d\\n'
          'R5CT\\toffline\\n";; *) exit 9;; esac\n');
      await Process.run('chmod', ['+x', adbPath]);
      final adb = AdbService()..configure(adbPath);
      final tool = buildDeviceTools(DeviceToolDeps(
        adb: adb,
        apps: AppManagerService(adb),
        files: FileExplorerService(adb),
        taps: LogTapRegistry(adb),
        selectedSerial: () => null,
      )).firstWhere((t) => t.name == 'logcat_read');
      await expectLater(
          tool.run({'serial': 'bogus'}),
          throwsA(isA<AdbException>()
              .having((e) => e.message, 'message', contains('no device'))));
      await expectLater(
          tool.run({'serial': 'R5CT'}),
          throwsA(isA<AdbException>()
              .having((e) => e.message, 'message', contains('offline'))));
    });

    test('suggested commands never carry an Enter', () {
      expect(promptSafe('pm clear com.x\r# review'), 'pm clear com.x # review');
      expect(promptSafe('a\nb\x03\x1b[2Jc'), 'a b  [2Jc');
      expect(firstCommandLine('```bash\npm list packages -3\n```\nLists apps.'),
          'pm list packages -3');
      expect(firstCommandLine('`df -h /sdcard`\nShows space.'), 'df -h /sdcard');
      expect(firstCommandLine('pm clear com.x\r# lists apps\nmore'),
          'pm clear com.x');
    });
  });

  group('helpers', () {
    test('compactUiTree keeps meaningful nodes with centre points', () {
      const xml = '<?xml version="1.0"?><hierarchy rotation="0">'
          '<node index="0" text="" resource-id="" class="android.widget.FrameLayout" '
          'package="com.example" content-desc="" clickable="false" enabled="true" '
          'bounds="[0,0][1080,2400]">'
          '<node index="1" text="Sign &amp; go" resource-id="com.example:id/login" '
          'class="android.widget.Button" package="com.example" content-desc="" '
          'clickable="true" enabled="true" bounds="[100,200][300,260]" />'
          '</node></hierarchy>';
      final out = compactUiTree(xml);
      expect(out, contains('foreground package: com.example'));
      expect(out, contains('Button "Sign & go" id=login {clickable} @200,230'));
      expect(out, isNot(contains('FrameLayout')));
      expect(compactUiTree(xml, all: true), contains('FrameLayout'));
    });

    test('inputTextArg encodes spaces and quotes', () {
      expect(inputTextArg("it's ok"), "'it'\\''s%sok'");
    });

    test('settings default to everything off', () {
      const s = AiSettings();
      expect(s.bridgeEnabled, isFalse);
      expect(s.assistantEnabled, isFalse);
      expect(s.bridgeAllowControl, isFalse);
      expect(s.bridgeAllowShell, isFalse);
      expect(AiSettings.newToken(), hasLength(32));
    });
  });

  group('AiClient stream parsing', () {
    late HttpServer fake;
    late String base;

    setUp(() async {
      fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://127.0.0.1:${fake.port}';
      fake.listen((req) async {
        // Bodies must carry a length: small local servers can't read
        // chunked request bodies.
        expect(req.contentLength, greaterThan(0));
        final body = await utf8.decoder.bind(req).join();
        final res = req.response;
        switch (req.uri.path) {
          case '/api/chat':
            res.write('{"message":{"content":"Hel"}}\n'
                '{"message":{"content":"lo"},"done":false}\n'
                '{"done":true}\n');
          case '/v1/messages':
            expect(req.headers.value('x-api-key'), 'k');
            res.write('event: message_start\ndata: {"type":"message_start"}\n\n'
                'event: content_block_delta\ndata: {"type":"content_block_delta",'
                '"index":0,"delta":{"type":"text_delta","text":"Hi "}}\n\n'
                'event: content_block_delta\ndata: {"type":"content_block_delta",'
                '"index":0,"delta":{"type":"text_delta","text":"there"}}\n\n'
                'event: message_stop\ndata: {"type":"message_stop"}\n\n');
          case '/err/chat/completions':
            res.write('data: {"choices":[{"delta":{"content":"par"}}]}\n\n'
                'data: {"error":{"message":"Provider disconnected"},'
                '"choices":[{"delta":{"content":""},"finish_reason":"error"}]}\n\n');
          case '/cut/v1/messages':
            res.write('event: content_block_delta\ndata: {"type":"content_block_delta",'
                '"index":0,"delta":{"type":"text_delta","text":"Hal"}}\n\n'
                'event: message_delta\ndata: {"type":"message_delta",'
                '"delta":{"stop_reason":"max_tokens"}}\n\n');
          case '/v1/chat/completions':
            if ((jsonDecode(body) as Map).containsKey('max_tokens')) {
              res.statusCode = 400;
              res.write('{"error":{"message":"max_tokens is not supported"}}');
              break;
            }
            res.write('data: {"choices":[{"delta":{"content":"O"}}]}\n\n'
                'data: {"choices":[{"delta":{"content":"K"}}]}\n\n'
                'data: [DONE]\n\n');
          default:
            res.statusCode = 404;
            res.write('{"error":{"message":"no such model"}}');
        }
        await res.close();
      });
    });

    tearDown(() => fake.close(force: true));

    Future<String> run(AiSettings s) async {
      final c = AiClient(s);
      try {
        return (await c
                .chat(system: 's', messages: const [AiMessage('user', 'q')])
                .toList())
            .join();
      } finally {
        c.close();
      }
    }

    test('ollama ndjson', () async {
      expect(
          await run(AiSettings(
              provider: AiProvider.ollama, baseUrl: base, model: 'm')),
          'Hello');
    });

    test('anthropic sse', () async {
      expect(
          await run(AiSettings(
              provider: AiProvider.anthropic,
              baseUrl: base,
              model: 'm',
              apiKey: 'k')),
          'Hi there');
    });

    test('openai-compatible sse', () async {
      expect(
          await run(AiSettings(
              provider: AiProvider.openai, baseUrl: '$base/v1', model: 'm')),
          'OK');
    });

    test('an error inside a 200 stream surfaces', () async {
      await expectLater(
          run(AiSettings(
              provider: AiProvider.openai, baseUrl: '$base/err', model: 'm')),
          throwsA(isA<AiException>().having(
              (e) => e.message, 'message', contains('Provider disconnected'))));
    });

    test('a cut-off Claude reply is an error', () async {
      await expectLater(
          run(AiSettings(
              provider: AiProvider.anthropic,
              baseUrl: '$base/cut',
              model: 'm',
              apiKey: 'k')),
          throwsA(isA<AiException>()
              .having((e) => e.message, 'message', contains('cut off'))));
    });

    test('http errors surface the server message', () async {
      await expectLater(
          run(AiSettings(
              provider: AiProvider.openai, baseUrl: '$base/nope', model: 'm')),
          throwsA(isA<AiException>()
              .having((e) => e.message, 'message', contains('no such model'))));
    });
  });
}

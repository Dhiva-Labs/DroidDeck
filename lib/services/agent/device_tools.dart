import 'dart:typed_data';

import '../../models/adb_device.dart';
import '../../models/log_line.dart';
import '../adb_service.dart';
import '../app_manager.dart';
import '../device_info.dart';
import '../file_explorer.dart';
import 'log_tap.dart';
import 'mcp_server.dart';
import 'ui_tree.dart';

/// Everything the agent tools need from the rest of the app.
class DeviceToolDeps {
  final AdbService adb;
  final AppManagerService apps;
  final FileExplorerService files;
  final LogTapRegistry taps;

  /// The device selected in DroidDeck's app bar, if any.
  final String? Function() selectedSerial;

  /// Downscales a PNG to at most [maxWidth] pixels wide; identity if null.
  final Future<Uint8List> Function(Uint8List png, int maxWidth)? scalePng;

  const DeviceToolDeps({
    required this.adb,
    required this.apps,
    required this.files,
    required this.taps,
    required this.selectedSerial,
    this.scalePng,
  });
}

const _serialProp = {
  'serial': {
    'type': 'string',
    'description': 'Device serial from list_devices. Defaults to the device '
        'selected in DroidDeck, or the only online device.',
  },
};

Map<String, Object?> _str(String d) => {'type': 'string', 'description': d};
Map<String, Object?> _int(String d) => {'type': 'integer', 'description': d};

/// Android key names agents are likely to use → keycodes.
const keyNames = {
  'HOME': 3,
  'BACK': 4,
  'CALL': 5,
  'ENDCALL': 6,
  'DPAD_UP': 19,
  'DPAD_DOWN': 20,
  'DPAD_LEFT': 21,
  'DPAD_RIGHT': 22,
  'DPAD_CENTER': 23,
  'VOLUME_UP': 24,
  'VOLUME_DOWN': 25,
  'POWER': 26,
  'CAMERA': 27,
  'TAB': 61,
  'SPACE': 62,
  'ENTER': 66,
  'DEL': 67,
  'MENU': 82,
  'SEARCH': 84,
  'MEDIA_PLAY_PAUSE': 85,
  'PAGE_UP': 92,
  'PAGE_DOWN': 93,
  'ESCAPE': 111,
  'FORWARD_DEL': 112,
  'MOVE_HOME': 122,
  'MOVE_END': 123,
  'VOLUME_MUTE': 164,
  'APP_SWITCH': 187,
  'WAKEUP': 224,
  'SLEEP': 223,
};

/// Arguments that only select what `dumpsys` prints. Anything else is
/// refused: services such as battery and deviceidle treat other arguments
/// as commands (`battery set level 1`, `deviceidle force-idle`).
const dumpsysReadOnlyWords = {
  '-a',
  'top',
  'activities',
  'services',
  'processes',
  'recents',
  'broadcasts',
  'providers',
  'intents',
  'displays',
  'windows',
  'lastanr',
  'framestats',
};

/// A service name, then only package names or [dumpsysReadOnlyWords].
bool isReadOnlyDumpsys(String svc) {
  final parts = svc.trim().split(RegExp(r'\s+'));
  if (!RegExp(r'^[A-Za-z0-9_.]+$').hasMatch(parts.first)) return false;
  return parts
      .skip(1)
      .every((p) => dumpsysReadOnlyWords.contains(p) || _pkgName.hasMatch(p));
}

/// Escapes text for `input text`: spaces become %s, then shell-quote.
String inputTextArg(String text) => shQuote(text.replaceAll(' ', '%s'));

final _pkgName = RegExp(r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$');

String _requirePackage(Object? v) {
  final s = '${v ?? ''}'.trim();
  if (!_pkgName.hasMatch(s)) throw AdbException('not a package name: "$s"');
  return s;
}

int _intArg(Map<String, Object?> a, String k, {int? def, int? min, int? max}) {
  final v = a[k];
  int? n;
  if (v is num) n = v.toInt();
  if (v is String) n = int.tryParse(v.trim());
  n ??= def;
  if (n == null) throw AdbException('missing integer argument "$k"');
  if (min != null && n < min) n = min;
  if (max != null && n > max) n = max;
  return n;
}

String _fmtLine(LogLine l) => l.raw;

List<McpTool> buildDeviceTools(DeviceToolDeps d) {
  Future<String> serialOf(Map<String, Object?> a) async {
    final devices = await d.adb.listDevices();
    final s = a['serial'];
    if (s is String && s.trim().isNotEmpty) {
      // Checked up front: for a serial adb doesn't know, commands such as
      // `adb -s X logcat` print "waiting for device" and block forever.
      final want = s.trim();
      final match = devices.where((x) => x.serial == want).toList();
      if (match.isEmpty) {
        throw AdbException('no device "$want" is connected; see list_devices');
      }
      if (match.first.state != DeviceState.device) {
        throw AdbException(
            'device "$want" is ${match.first.stateRaw}, not ready for commands');
      }
      return want;
    }
    final online =
        devices.where((x) => x.state == DeviceState.device).toList();
    final sel = d.selectedSerial();
    if (sel != null && online.any((x) => x.serial == sel)) return sel;
    if (online.length == 1) return online.single.serial;
    if (online.isEmpty) throw AdbException('no device is online');
    throw AdbException('several devices are online; pass `serial` '
        '(${online.map((x) => x.serial).join(', ')})');
  }

  Future<McpResult> sh(String serial, String cmd,
      {Duration timeout = const Duration(seconds: 20)}) async {
    final r = await d.adb.shell(serial, cmd, timeout: timeout);
    final out = [
      if (r.stdout.trim().isNotEmpty) r.stdout.trimRight(),
      if (r.stderr.trim().isNotEmpty) 'stderr: ${r.stderr.trimRight()}',
      if (!r.ok) 'exit code ${r.exitCode}',
    ].join('\n');
    return McpResult.text(out.isEmpty ? 'ok' : out, isError: !r.ok);
  }

  return [
    // ---------------------------------------------------------------- read
    McpTool(
      name: 'list_devices',
      tier: ToolTier.read,
      description: 'List adb devices with their state, model and serial. '
          'Marks the one selected in DroidDeck.',
      run: (_) async {
        final sel = d.selectedSerial();
        final list = await d.adb.listDevices();
        return McpResult.json([
          for (final x in list)
            {
              'serial': x.serial,
              'state': x.stateRaw,
              'name': x.displayName,
              if (x.isEmulator) 'emulator': true,
              if (x.isWireless) 'wireless': true,
              if (x.serial == sel) 'selected': true,
            },
        ]);
      },
    ),
    McpTool(
      name: 'device_info',
      tier: ToolTier.read,
      description: 'Android version, API level, model, battery, screen size '
          'and density, IP addresses, and the foreground activity.',
      properties: _serialProp,
      run: (a) async {
        final s = await serialOf(a);
        final i = await fetchDeviceDetails(d.adb, s);
        final top = await d.adb.shell(
            s,
            "dumpsys activity activities | grep -m1 -E "
            "'topResumedActivity|mResumedActivity'");
        return McpResult.json({
          'serial': s,
          'android': i.androidVersion,
          'api': i.apiLevel,
          'manufacturer': i.manufacturer,
          'model': i.model,
          'build': i.buildId,
          'battery': i.batteryLevel,
          'batteryStatus': i.batteryStatus,
          'power': i.powerSource,
          'screen': i.overrideSize ?? i.physicalSize,
          'density': i.overrideDensity ?? i.physicalDensity,
          'ip': i.ipAddresses,
          'foreground': top.out.isEmpty ? null : top.out,
        });
      },
    ),
    McpTool(
      name: 'logcat_read',
      tier: ToolTier.read,
      description: 'Read the live logcat stream (threadtime format). Returns '
          'lines newer than `since` plus a `cursor`; pass the cursor back as '
          '`since` on the next call to follow the log in real time. Set '
          '`wait_ms` to long-poll until a matching line arrives. The first '
          'call includes about 300 lines of recent history. The reply names '
          'the device it read, and a `note:` line warns when lines may be '
          'missing since the cursor.',
      properties: {
        ..._serialProp,
        'since': _int('Cursor from the previous call; 0 for recent history.'),
        'wait_ms': _int('Wait up to this long (max 30000) for new lines.'),
        'min_priority': {
          'type': 'string',
          'enum': ['V', 'D', 'I', 'W', 'E', 'F'],
          'description': 'Lowest priority to include.',
        },
        'tag': _str('Only lines whose tag contains this (case-insensitive).'),
        'text': _str('Only lines containing this text (case-insensitive).'),
        'package': _str('Only lines from this app\'s running process.'),
        'limit': _int('Most lines to return, newest kept (default 200, max 1000).'),
      },
      run: (a) async {
        final s = await serialOf(a);
        int? pid;
        final pkg = '${a['package'] ?? ''}'.trim();
        if (pkg.isNotEmpty) {
          final p = _requirePackage(pkg);
          final r = await d.adb.shell(s, 'pidof -s $p',
              timeout: const Duration(seconds: 5));
          pid = int.tryParse(r.out);
          if (pid == null) {
            return McpResult.text('$p is not running; launch it first or '
                'drop the package filter.', isError: true);
          }
        }
        final r = await d.taps.forSerial(s).read(
              since: _intArg(a, 'since', def: 0, min: 0),
              wait: Duration(
                  milliseconds: _intArg(a, 'wait_ms', def: 0, min: 0, max: 30000)),
              minRank: LogLine.priorityRanks['${a['min_priority'] ?? 'V'}'] ?? 0,
              tag: '${a['tag'] ?? ''}',
              text: '${a['text'] ?? ''}',
              pid: pid,
              limit: _intArg(a, 'limit', def: 200, min: 1, max: 1000),
            );
        final head = 'serial: $s  cursor: ${r.cursor}  lines: ${r.lines.length}'
            '${r.truncated ? ' (older matches dropped; raise limit or narrow filters)' : ''}';
        return McpResult.text([
          head,
          if (r.gap != null) 'note: ${r.gap}',
          ...r.lines.map(_fmtLine),
        ].join('\n'));
      },
    ),
    McpTool(
      name: 'logcat_crashes',
      tier: ToolTier.read,
      description: 'Recent crashes and ANR traces from the crash buffer '
          '(Java exceptions, native tombstone summaries).',
      properties: {
        ..._serialProp,
        'lines': _int('How many lines (default 200, max 2000).'),
      },
      run: (a) async {
        final s = await serialOf(a);
        final n = _intArg(a, 'lines', def: 200, min: 1, max: 2000);
        final r = await d.adb.run(
            ['logcat', '-d', '-b', 'crash', '-v', 'threadtime', '-t', '$n'],
            serial: s);
        final out = r.stdout.trim();
        return McpResult.text(out.isEmpty ? 'crash buffer is empty' : out,
            isError: !r.ok);
      },
    ),
    McpTool(
      name: 'screenshot',
      tier: ToolTier.read,
      description: 'Capture the screen as a PNG. Downscaled to `max_width` '
          '(default 720) to save tokens; the caption gives the real size so '
          'tap coordinates can be scaled back.',
      properties: {
        ..._serialProp,
        'max_width': _int('Width in pixels (default 720; 0 = full size).'),
      },
      run: (a) async {
        final s = await serialOf(a);
        var png = await d.adb.runBytes(['exec-out', 'screencap', '-p'],
            serial: s, timeout: const Duration(seconds: 30));
        final fullW = _pngWidth(png), fullH = _pngHeight(png);
        final maxW = _intArg(a, 'max_width', def: 720, min: 0, max: 4096);
        final scale = d.scalePng;
        if (maxW > 0 && scale != null && fullW != null && fullW > maxW) {
          png = await scale(png, maxW);
        }
        final w = _pngWidth(png), h = _pngHeight(png);
        return McpResult.image(png,
            caption: 'Device screen is ${fullW}x$fullH px; this image is '
                '${w}x$h. Multiply image coordinates by '
                '${fullW != null && w != null ? (fullW / w).toStringAsFixed(3) : '1'} '
                'before calling tap.');
      },
    ),
    McpTool(
      name: 'ui_tree',
      tier: ToolTier.read,
      description: 'Dump the on-screen UI hierarchy (uiautomator) as a compact '
          'list: text, content description, resource id, class, flags and '
          'bounds with centre point. Cheaper and more exact than a '
          'screenshot for finding what to tap.',
      properties: {
        ..._serialProp,
        'all': {
          'type': 'boolean',
          'description': 'Include layout-only nodes with no text or id.',
        },
      },
      run: (a) async {
        final s = await serialOf(a);
        final r = await d.adb.run(['exec-out', 'uiautomator', 'dump', '/dev/tty'],
            serial: s, timeout: const Duration(seconds: 30));
        final xml = r.stdout;
        if (!xml.contains('<hierarchy')) {
          return McpResult.text('uiautomator dump failed: ${r.error}',
              isError: true);
        }
        return McpResult.text(compactUiTree(xml, all: a['all'] == true));
      },
    ),
    McpTool(
      name: 'list_packages',
      tier: ToolTier.read,
      description: 'Installed packages. Third-party apps only unless '
          '`include_system` is true.',
      properties: {
        ..._serialProp,
        'filter': _str('Only packages containing this text.'),
        'include_system': {'type': 'boolean'},
      },
      run: (a) async {
        final s = await serialOf(a);
        final f = '${a['filter'] ?? ''}'.toLowerCase();
        final list = await d.apps.list(s);
        final out = [
          for (final p in list)
            if ((a['include_system'] == true || !p.system) &&
                (f.isEmpty || p.package.toLowerCase().contains(f)))
              p.package,
        ];
        return McpResult.text(out.isEmpty ? 'no matches' : out.join('\n'));
      },
    ),
    McpTool(
      name: 'list_files',
      tier: ToolTier.read,
      description: 'List a directory on the device (default /sdcard).',
      properties: {
        ..._serialProp,
        'path': _str('Absolute directory path.'),
      },
      run: (a) async {
        final s = await serialOf(a);
        final path = '${a['path'] ?? '/sdcard'}'.trim();
        final list = await d.files.list(s, path.isEmpty ? '/sdcard' : path);
        return McpResult.text(list
            .map((e) =>
                '${e.isDir ? 'd' : '-'} ${e.size ?? ''}\t${e.modified ?? ''}\t${e.name}'
                '${e.linkTarget != null ? ' -> ${e.linkTarget}' : ''}')
            .join('\n'));
      },
    ),
    McpTool(
      name: 'dumpsys',
      tier: ToolTier.read,
      description: 'Run `dumpsys <service>` (e.g. battery, activity top, '
          'meminfo <package>, gfxinfo <package>, window displays). Output is '
          'capped at 60k characters.',
      properties: {
        ..._serialProp,
        'service': _str('Service and arguments, e.g. "meminfo com.example".'),
      },
      required: ['service'],
      run: (a) async {
        final svc = '${a['service'] ?? ''}'.trim();
        if (!isReadOnlyDumpsys(svc)) {
          throw AdbException('dumpsys is read-only here: give a service '
              'name, optionally followed by package names or any of '
              '${dumpsysReadOnlyWords.join(', ')}. Some services treat other '
              'arguments as commands that change the device; use the shell '
              'tool for those.');
        }
        final s = await serialOf(a);
        final r = await d.adb.shell(s, 'dumpsys $svc',
            timeout: const Duration(seconds: 20));
        var out = r.stdout.isNotEmpty ? r.stdout : r.error;
        if (out.length > 60000) out = '${out.substring(0, 60000)}\n…(truncated)';
        return McpResult.text(out, isError: !r.ok);
      },
    ),

    // ------------------------------------------------------------- control
    McpTool(
      name: 'tap',
      tier: ToolTier.control,
      description: 'Tap the screen at device pixel coordinates.',
      properties: {..._serialProp, 'x': _int('X'), 'y': _int('Y')},
      required: ['x', 'y'],
      run: (a) async => sh(await serialOf(a),
          'input tap ${_intArg(a, 'x', min: 0)} ${_intArg(a, 'y', min: 0)}'),
    ),
    McpTool(
      name: 'swipe',
      tier: ToolTier.control,
      description: 'Swipe from (x1,y1) to (x2,y2) over `duration_ms` '
          '(default 300). Use a long duration with equal points to long-press.',
      properties: {
        ..._serialProp,
        'x1': _int('Start X'),
        'y1': _int('Start Y'),
        'x2': _int('End X'),
        'y2': _int('End Y'),
        'duration_ms': _int('Duration (default 300, max 10000).'),
      },
      required: ['x1', 'y1', 'x2', 'y2'],
      run: (a) async => sh(
          await serialOf(a),
          'input swipe ${_intArg(a, 'x1', min: 0)} ${_intArg(a, 'y1', min: 0)} '
          '${_intArg(a, 'x2', min: 0)} ${_intArg(a, 'y2', min: 0)} '
          '${_intArg(a, 'duration_ms', def: 300, min: 1, max: 10000)}'),
    ),
    McpTool(
      name: 'type_text',
      tier: ToolTier.control,
      description: 'Type text into the focused field (ASCII; tap the field '
          'first). Follow with key ENTER to submit.',
      properties: {..._serialProp, 'text': _str('Text to type.')},
      required: ['text'],
      run: (a) async {
        final t = '${a['text'] ?? ''}';
        if (t.isEmpty) throw AdbException('text is empty');
        return sh(await serialOf(a), 'input text ${inputTextArg(t)}');
      },
    ),
    McpTool(
      name: 'key',
      tier: ToolTier.control,
      description: 'Press a key: a name such as HOME, BACK, ENTER, DEL, '
          'APP_SWITCH, POWER, VOLUME_UP, DPAD_DOWN, or a numeric keycode.',
      properties: {..._serialProp, 'key': _str('Key name or keycode.')},
      required: ['key'],
      run: (a) async {
        final k = '${a['key'] ?? ''}'.trim().toUpperCase()
            .replaceFirst('KEYCODE_', '');
        final code = keyNames[k] ?? int.tryParse(k);
        if (code == null) {
          throw AdbException('unknown key "$k"; use a keycode or one of '
              '${keyNames.keys.join(', ')}');
        }
        return sh(await serialOf(a), 'input keyevent $code');
      },
    ),
    McpTool(
      name: 'launch_app',
      tier: ToolTier.control,
      description: 'Launch an app by package name.',
      properties: {..._serialProp, 'package': _str('Package name.')},
      required: ['package'],
      run: (a) async {
        final p = _requirePackage(a['package']);
        await d.apps.launch(await serialOf(a), p);
        return McpResult.text('launched $p');
      },
    ),
    McpTool(
      name: 'stop_app',
      tier: ToolTier.control,
      description: 'Force-stop an app.',
      properties: {..._serialProp, 'package': _str('Package name.')},
      required: ['package'],
      run: (a) async {
        final p = _requirePackage(a['package']);
        await d.apps.forceStop(await serialOf(a), p);
        return McpResult.text('stopped $p');
      },
    ),
    McpTool(
      name: 'open_url',
      tier: ToolTier.control,
      description: 'Open a URL or deep link with an ACTION_VIEW intent.',
      properties: {..._serialProp, 'url': _str('URL or deep link.')},
      required: ['url'],
      run: (a) async {
        final u = '${a['url'] ?? ''}'.trim();
        if (u.isEmpty) throw AdbException('url is empty');
        return sh(await serialOf(a),
            'am start -a android.intent.action.VIEW -d ${shQuote(u)}');
      },
    ),

    // --------------------------------------------------------------- shell
    McpTool(
      name: 'shell',
      tier: ToolTier.shell,
      description: 'Run a command with `adb shell` and return stdout, stderr '
          'and the exit code. Not interactive. Output capped at 60k chars.',
      properties: {
        ..._serialProp,
        'command': _str('Shell command line.'),
        'timeout_s': _int('Timeout in seconds (default 30, max 300).'),
      },
      required: ['command'],
      run: (a) async {
        final c = '${a['command'] ?? ''}'.trim();
        if (c.isEmpty) throw AdbException('command is empty');
        final r = await sh(await serialOf(a), c,
            timeout: Duration(
                seconds: _intArg(a, 'timeout_s', def: 30, min: 1, max: 300)));
        final t = r.content.first['text'] as String;
        return t.length > 60000
            ? McpResult.text('${t.substring(0, 60000)}\n…(truncated)',
                isError: r.isError)
            : r;
      },
    ),
    McpTool(
      name: 'install_apk',
      tier: ToolTier.shell,
      description: 'Install (or reinstall, keeping data) an APK from a path '
          'on this computer.',
      properties: {..._serialProp, 'path': _str('Absolute path to the .apk.')},
      required: ['path'],
      run: (a) async {
        final p = '${a['path'] ?? ''}'.trim();
        final r = await d.adb.run(['install', '-r', '-t', p],
            serial: await serialOf(a), timeout: const Duration(minutes: 5));
        return McpResult.text('${r.stdout}${r.stderr}'.trim(),
            isError: !r.ok || !r.stdout.contains('Success'));
      },
    ),
    McpTool(
      name: 'uninstall_app',
      tier: ToolTier.shell,
      description: 'Uninstall an app and its data.',
      properties: {..._serialProp, 'package': _str('Package name.')},
      required: ['package'],
      run: (a) async {
        final p = _requirePackage(a['package']);
        await d.apps.uninstall(await serialOf(a), p);
        return McpResult.text('uninstalled $p');
      },
    ),
    McpTool(
      name: 'clear_app_data',
      tier: ToolTier.shell,
      description: 'Clear an app\'s data and cache (pm clear).',
      properties: {..._serialProp, 'package': _str('Package name.')},
      required: ['package'],
      run: (a) async {
        final p = _requirePackage(a['package']);
        await d.apps.clearData(await serialOf(a), p);
        return McpResult.text('cleared $p');
      },
    ),
  ];
}

int? _pngWidth(Uint8List b) =>
    b.length >= 24 ? (b[16] << 24 | b[17] << 16 | b[18] << 8 | b[19]) : null;
int? _pngHeight(Uint8List b) =>
    b.length >= 24 ? (b[20] << 24 | b[21] << 16 | b[22] << 8 | b[23]) : null;

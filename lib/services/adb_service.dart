import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/adb_device.dart';

class AdbException implements Exception {
  final String message;
  AdbException(this.message);

  @override
  String toString() => message;
}

class AdbResult {
  final int exitCode;
  final String stdout;
  final String stderr;

  const AdbResult(this.exitCode, this.stdout, this.stderr);

  bool get ok => exitCode == 0;
  String get out => stdout.trim();

  /// Best error text for surfacing to the UI.
  String get error {
    final e = stderr.trim();
    return e.isNotEmpty ? e : stdout.trim();
  }
}

const _utf8Lenient = Utf8Decoder(allowMalformed: true);

/// POSIX single-quote escaping for paths passed through `adb shell`.
String shQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

/// Child-process environment with snap-Flutter poisoning removed.
Map<String, String> sanitizedEnv({Map<String, String> extra = const {}}) {
  final env = Map.of(Platform.environment);
  env.remove('LD_LIBRARY_PATH');
  final path = env['PATH'];
  if (path != null) {
    env['PATH'] =
        path.split(':').where((p) => !p.contains('/snap/')).join(':');
  }
  return {...env, ...extra};
}

/// Runs adb so it dies with DroidDeck, however DroidDeck ends.
///
/// adb ignores SIGPIPE, so an `adb logcat` whose reader is gone keeps
/// streaming from the phone indefinitely, and a process's children are
/// never killed when it exits. This sh wrapper starts adb, then blocks
/// reading the pipe DroidDeck holds on its stdin. That pipe reaches EOF
/// only when DroidDeck closes it ([GuardedProcess.kill]) or when DroidDeck
/// exits, crashes or is killed, since the kernel closes a dead process's
/// pipes. On EOF the wrapper kills adb. A natural exit passes adb's exit
/// code through and stops the watcher. Arguments: `$0` is a label, then
/// the adb path and its arguments.
///
/// Background jobs get /dev/null as stdin in a non-interactive shell
/// unless redirected, hence the copy of stdin on fd 3. SIGTERM is forwarded
/// to adb. A TERM that arrives before adb and the watcher exist is
/// remembered, not obeyed: a wrapper that died then would leave adb
/// unwatched.
const adbWatchdog = r'''
trap 'stop=1' TERM
exec 3<&0
"$@" <&3 3<&- &
child=$!
{ while read -r line; do :; done; kill -s KILL "$child" 2>/dev/null; } <&3 3<&- >/dev/null 2>&1 &
watch=$!
exec 3<&-
trap 'kill -s TERM "$child" 2>/dev/null' TERM
[ -n "${stop-}" ] && kill -s TERM "$child" 2>/dev/null
while :; do
  wait "$child"
  code=$?
  kill -0 "$child" 2>/dev/null || break
done
kill "$watch" 2>/dev/null
exit "$code"
''';

/// A process started under [adbWatchdog].
///
/// Live instances stay strongly referenced, so a caller that keeps only the
/// exit-code future can never have the pipe closed under it by garbage
/// collection, which the watchdog would read as "stop".
class GuardedProcess implements Process {
  static final Set<GuardedProcess> _live = {};

  final Process _inner;
  bool _stdinClosed = false;
  bool _exited = false;

  GuardedProcess(this._inner) {
    _live.add(this);
    _inner.exitCode.whenComplete(() {
      _exited = true;
      _live.remove(this);
      _closeStdin();
    });
  }

  void _closeStdin() {
    if (_stdinClosed) return;
    _stdinClosed = true;
    _inner.stdin.close().catchError((Object _) {});
  }

  /// SIGTERM goes to the wrapper, which forwards it so adb can exit
  /// cleanly; in the Flatpak, flatpak-spawn passes it on to the host adb.
  /// Any other signal is a hard stop: closing stdin makes the watchdog
  /// SIGKILL adb, and the wrapper then exits by itself. The wrapper is
  /// never signalled directly here: killed before it started its watcher,
  /// it would leave adb running with nothing watching.
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (signal == ProcessSignal.sigterm) return _inner.kill(signal);
    final running = !_exited;
    _closeStdin();
    return running;
  }

  @override
  Future<int> get exitCode => _inner.exitCode;
  @override
  Stream<List<int>> get stdout => _inner.stdout;
  @override
  Stream<List<int>> get stderr => _inner.stderr;
  @override
  IOSink get stdin => _inner.stdin;
  @override
  int get pid => _inner.pid;
}

/// The single choke-point for every adb invocation in the app.
/// Nothing else in the codebase is allowed to spawn adb directly.
class AdbService {
  String? _adbPath;

  String? get adbPath => _adbPath;
  bool get available => _adbPath != null;

  void configure(String? path) => _adbPath = path;

  List<String> _scoped(List<String> args, String? serial) =>
      [if (serial != null) ...['-s', serial], ...args];

  String _requirePath() {
    final p = _adbPath;
    if (p == null) throw AdbException('adb is not available');
    return p;
  }

  /// Runs adb to completion, killing it after [timeout].
  Future<AdbResult> run(
    List<String> args, {
    String? serial,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final proc = await _spawn(_scoped(args, serial));
    final outF = proc.stdout.transform(_utf8Lenient).join();
    final errF = proc.stderr.transform(_utf8Lenient).join();
    var timedOut = false;
    final timer = Timer(timeout, () {
      timedOut = true;
      proc.kill(ProcessSignal.sigkill);
    });
    final code = await proc.exitCode;
    timer.cancel();
    final result = AdbResult(code, await outF, await errF);
    if (timedOut) {
      throw AdbException(
          "adb ${args.join(' ')} timed out after ${timeout.inSeconds}s");
    }
    return result;
  }

  /// Starts a long-lived adb process (logcat, push/pull with progress, …).
  /// The caller owns the process and must kill it when done.
  Future<Process> start(List<String> args, {String? serial}) =>
      _spawn(_scoped(args, serial));

  /// Runs adb and returns raw stdout bytes (for `exec-out screencap -p` etc.).
  Future<Uint8List> runBytes(
    List<String> args, {
    String? serial,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final proc = await _spawn(_scoped(args, serial));
    final bytes = BytesBuilder(copy: false);
    final done = proc.stdout.listen(bytes.add).asFuture<void>();
    final errF = proc.stderr.transform(_utf8Lenient).join();
    var timedOut = false;
    final timer = Timer(timeout, () {
      timedOut = true;
      proc.kill(ProcessSignal.sigkill);
    });
    final code = await proc.exitCode;
    timer.cancel();
    await done;
    if (timedOut) {
      throw AdbException("adb ${args.join(' ')} timed out");
    }
    if (code != 0) {
      throw AdbException(
          "adb ${args.join(' ')} failed: ${(await errF).trim()}");
    }
    return bytes.takeBytes();
  }

  /// Every adb process starts here, under [adbWatchdog], so none can
  /// outlive DroidDeck. Without /bin/sh, adb runs bare as it used to.
  Future<Process> _spawn(List<String> adbArgs) async {
    final path = _requirePath();
    if (!_haveSh) {
      return Process.start(path, adbArgs, environment: sanitizedEnv());
    }
    final proc = await Process.start(
        '/bin/sh', ['-c', adbWatchdog, 'droiddeck-adb', path, ...adbArgs],
        environment: sanitizedEnv());
    return GuardedProcess(proc);
  }

  static final bool _haveSh = File('/bin/sh').existsSync();

  /// Runs `adb shell <command>` and returns the result.
  Future<AdbResult> shell(
    String serial,
    String command, {
    Duration timeout = const Duration(seconds: 20),
  }) =>
      run(['shell', command], serial: serial, timeout: timeout);

  Future<List<AdbDevice>> listDevices() async {
    final r = await run(['devices', '-l'], timeout: const Duration(seconds: 10));
    if (!r.ok) throw AdbException('adb devices failed: ${r.error}');
    return AdbDevice.parseList(r.stdout);
  }
}

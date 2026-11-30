import 'dart:convert';
import 'dart:io';

import 'package:droid_deck/services/adb_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fake adb: records its pid, echoes its arguments to stdout and stderr,
/// then exits with `exit N` or stays running like logcat, as a `sleep`
/// whose unique duration ([tag]) lets a test find every surviving copy.
/// `ignore-term` makes it ignore SIGTERM, like a stuck process.
String _fakeAdb(String tag) => '''#!/bin/sh
echo \$\$ > "\$(dirname "\$0")/pid"
echo "out:\$*"; echo "err:\$*" >&2
case "\$1" in exit) exit "\$2";; ignore-term) trap '' TERM;; esac
exec sleep $tag
''';

List<String> _argv(int pid) => File('/proc/$pid/cmdline')
    .readAsStringSync()
    .split('\x00')
    .where((a) => a.isNotEmpty)
    .toList();

/// Every live copy of the fake adb: still a shell script, or exec'd into
/// its uniquely tagged sleep.
List<int> _fakesAlive(String fake, String tag) {
  final out = <int>[];
  for (final e in Directory('/proc').listSync()) {
    final pid = int.tryParse(e.uri.pathSegments.last);
    if (pid == null) continue;
    try {
      final argv = _argv(pid);
      final isFake = (argv.length == 2 && argv[0] == 'sleep' && argv[1] == tag) ||
          (argv.length >= 2 && argv[1] == fake);
      if (isFake && _alive(pid)) out.add(pid);
    } on FileSystemException {
      // Exited while we looked.
    }
  }
  return out;
}

/// The signals [pid] catches, from its `/proc/<pid>/status` (bit n-1 is
/// signal n).
int _caught(int pid) {
  final line = File('/proc/$pid/status')
      .readAsLinesSync()
      .firstWhere((l) => l.startsWith('SigCgt:'));
  return int.parse(line.split(RegExp(r'\s+'))[1], radix: 16);
}

bool _alive(int pid) {
  try {
    // State is the third field; a zombie is already dead.
    return File('/proc/$pid/stat').readAsStringSync().split(' ')[2] != 'Z';
  } on FileSystemException {
    return false;
  }
}

/// Wrapper shells (and their watcher subshells) still running [fake].
List<int> _wrappersFor(String fake) {
  final out = <int>[];
  for (final e in Directory('/proc').listSync()) {
    final pid = int.tryParse(e.uri.pathSegments.last);
    if (pid == null) continue;
    try {
      final argv = _argv(pid);
      if (argv.length > 4 && argv[3] == 'droiddeck-adb' && argv[4] == fake) {
        out.add(pid);
      }
    } on FileSystemException {
      // Exited while we looked.
    }
  }
  return out;
}

Future<void> _until(bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!done() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  late Directory dir;
  late String fake;
  late String tag;
  late AdbService adb;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('dd-watchdog');
    fake = '${dir.path}/adb';
    // A sleep duration no other process uses, e.g. 600.48213.
    tag = '600.${DateTime.now().microsecondsSinceEpoch % 100000}';
    File(fake).writeAsStringSync(_fakeAdb(tag));
    await Process.run('chmod', ['+x', fake]);
    adb = AdbService()..configure(fake);
  });

  tearDown(() async {
    final pidFile = File('${dir.path}/pid');
    if (pidFile.existsSync()) {
      final pid = int.tryParse(pidFile.readAsStringSync().trim());
      if (pid != null) Process.killPid(pid, ProcessSignal.sigkill);
    }
    for (final pid in [..._wrappersFor(fake), ..._fakesAlive(fake, tag)]) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
    await dir.delete(recursive: true);
  });

  Future<int> fakePid() async {
    final f = File('${dir.path}/pid');
    await _until(() => f.existsSync() && f.readAsStringSync().trim().isNotEmpty);
    return int.parse(f.readAsStringSync().trim());
  }

  test('adb runs under the watchdog', () async {
    final p = await adb.start(['logcat']);
    expect(p, isA<GuardedProcess>());
    p.kill(ProcessSignal.sigkill);
    await p.exitCode;
  });

  test('run passes stdout, stderr and the exit code through', () async {
    final r = await adb.run(['exit', '3']);
    expect(r.exitCode, 3);
    expect(r.out, 'out:exit 3');
    expect(r.stderr.trim(), 'err:exit 3');
    await _until(() => _wrappersFor(fake).isEmpty);
    expect(_wrappersFor(fake), isEmpty, reason: 'no watcher may linger');
  });

  test('kill stops adb itself, not just the wrapper', () async {
    final p = await adb.start(['-s', 'emulator-5554', 'logcat']);
    final pid = await fakePid();
    expect(_alive(pid), isTrue);
    p.kill(ProcessSignal.sigkill);
    await p.exitCode;
    await _until(() => !_alive(pid));
    expect(_alive(pid), isFalse);
    await _until(() => _wrappersFor(fake).isEmpty);
    expect(_wrappersFor(fake), isEmpty);
  });

  test('adb dies when DroidDeck goes away (its stdin pipe closes)',
      () async {
    final p = await adb.start(['logcat']);
    final pid = await fakePid();
    // What the watchdog sees when DroidDeck exits or is killed: EOF.
    await p.stdin.close();
    await _until(() => !_alive(pid));
    expect(_alive(pid), isFalse);
    expect(await p.exitCode, isNot(0));
  });

  test('a stop sends adb SIGTERM first, so it can exit cleanly', () async {
    final p = await adb.start(['logcat']);
    final pid = await fakePid();
    p.kill(ProcessSignal.sigterm);
    expect(await p.exitCode, 128 + 15, reason: 'adb ended by the TERM');
    await _until(() => !_alive(pid));
    expect(_alive(pid), isFalse);
  });

  test('an adb that ignores SIGTERM is killed a second later', () async {
    final p = await adb.start(['ignore-term']);
    final pid = await fakePid();
    final sw = Stopwatch()..start();
    p.kill();
    expect(await p.exitCode.timeout(const Duration(seconds: 5)), 128 + 9);
    expect(sw.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 900)),
        reason: 'TERM gets its grace period before the KILL');
    await _until(() => !_alive(pid));
    expect(_alive(pid), isFalse);
  });

  test('adb still stops when the wrapper is killed from outside', () async {
    final p = await adb.start(['logcat']);
    final pid = await fakePid();
    // Not something DroidDeck does, but a user or the OOM killer might.
    // DroidDeck sees the wrapper exit and closes the pipe; the watcher,
    // now outliving the wrapper, still sends adb its TERM.
    Process.killPid(p.pid, ProcessSignal.sigkill);
    await p.exitCode;
    await _until(() => !_alive(pid));
    expect(_alive(pid), isFalse);
    await _until(() => _wrappersFor(fake).isEmpty);
    expect(_wrappersFor(fake), isEmpty, reason: 'the watcher exits too');
  });

  // The cause of #18: a wrapper that traps TERM hands its trap to the child
  // it forks, and a TERM forwarded before the child resets its handlers is
  // swallowed. Neither the wrapper nor adb may catch TERM.
  test('the wrapper never traps SIGTERM', () async {
    final p = await adb.start(['logcat']);
    final pid = await fakePid();
    const term = 1 << (15 - 1);
    expect(_caught(p.pid) & term, 0, reason: 'wrapper catches SIGTERM');
    expect(_caught(pid) & term, 0, reason: 'adb catches SIGTERM');
    p.kill();
    await p.exitCode;
  });

  // A stop that lands while the wrapper is still starting adb and its
  // watcher must not leave adb running, or the wrapper waiting forever.
  // Process.start resolves too late to aim reliably at that sub-millisecond
  // window, so this checks that stops all through startup work; a
  // synchronous driver measured the races themselves (#18). This sweep is
  // what caught the TERM race on a loaded CI runner.
  for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigkill]) {
    test('a $signal at any moment during startup still stops adb', () async {
      final survivors = <int>[];
      for (var us = 0; us <= 3000; us += 50) {
        final p = await adb.start(['logcat']);
        final sw = Stopwatch()..start();
        while (sw.elapsedMicroseconds < us) {}
        p.kill(signal);
        await p.exitCode.timeout(const Duration(seconds: 5));
        // The wrapper exits only after adb has, so any copy alive now is
        // an orphan that will never be stopped.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (_fakesAlive(fake, tag).isNotEmpty) survivors.add(us);
        for (final pid in _fakesAlive(fake, tag)) {
          Process.killPid(pid, ProcessSignal.sigkill);
        }
      }
      expect(survivors, isEmpty, reason: 'adb outlived a stop sent after '
          'these delays (us)');
      expect(_wrappersFor(fake), isEmpty);
    });
  }

  test('a streamed child keeps working until stopped', () async {
    final p = await adb.start(['logcat']);
    final lines = p.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    expect(await lines.first, 'out:logcat');
    final pid = await fakePid();
    expect(_alive(pid), isTrue);
    p.kill(ProcessSignal.sigkill);
    await _until(() => !_alive(pid));
    expect(_alive(pid), isFalse);
  });
}

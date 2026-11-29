import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../../models/log_line.dart';
import '../adb_service.dart';

const _utf8Lenient = Utf8Decoder(allowMalformed: true);

/// A logcat stream kept for agents, separate from the Logcat tab's own
/// stream so an agent's filters never touch what the user is looking at.
///
/// Started lazily on the first read, seeded with the last [seedLines] lines
/// of history, and stopped after [idleTimeout] without a read, so an agent
/// that wanders off costs nothing.
class LogTap {
  static const capacity = 5000;
  static const seedLines = 300;
  static const idleTimeout = Duration(minutes: 3);

  final AdbService _adb;
  final String serial;

  LogTap(this._adb, this.serial);

  final ListQueue<LogLine> _ring = ListQueue();
  int _seq = 0;
  Process? _proc;
  StreamSubscription<String>? _sub;
  Timer? _idle;
  Completer<void>? _arrived;
  String? error;

  bool get running => _proc != null;

  Future<void> _ensureStarted() async {
    _touch();
    if (_proc != null) return;
    error = null;
    final proc = await _adb.start(
        ['logcat', '-v', 'threadtime', '-T', '$seedLines'],
        serial: serial);
    _proc = proc;
    _sub = proc.stdout
        .transform(_utf8Lenient)
        .transform(const LineSplitter())
        .listen(add, onError: (_) {});
    proc.stderr.drain<void>();
    unawaited(proc.exitCode.then((code) {
      if (_proc != proc) return;
      _proc = null;
      error = 'logcat exited (code $code)';
      _wake();
    }));
    // Let the history burst land so the first read isn't empty: wait until
    // no line has arrived for 200 ms, at most 3 s.
    final until = DateTime.now().add(const Duration(seconds: 3));
    var last = -1;
    while (DateTime.now().isBefore(until) && _proc == proc) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_seq > 0 && _seq == last) break;
      last = _seq;
    }
  }

  /// Visible for tests: feeds one raw logcat line into the ring.
  void add(String raw) {
    _ring.add(LogLine.parse(raw, ++_seq));
    if (_ring.length > capacity) _ring.removeFirst();
    _wake();
  }

  void _wake() {
    final c = _arrived;
    _arrived = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  void _touch() {
    _idle?.cancel();
    _idle = Timer(idleTimeout, stop);
  }

  /// Returns lines after cursor [since] that match the filters, waiting up
  /// to [wait] for at least one to arrive. The returned cursor is the
  /// sequence number to pass back as `since` next time.
  Future<({List<LogLine> lines, int cursor, bool truncated})> read({
    int since = 0,
    Duration wait = Duration.zero,
    int minRank = 0,
    String tag = '',
    String text = '',
    int? pid,
    int limit = 200,
    bool start = true,
  }) async {
    if (start) await _ensureStarted();
    final deadline = DateTime.now().add(wait);
    while (true) {
      final matched = <LogLine>[];
      for (final l in _ring) {
        if (l.seq <= since) continue;
        if (_matches(l, minRank, tag.toLowerCase(), text.toLowerCase(), pid)) {
          matched.add(l);
        }
      }
      final remaining = deadline.difference(DateTime.now());
      if (matched.isNotEmpty || remaining <= Duration.zero || !running) {
        final truncated = matched.length > limit;
        final out =
            truncated ? matched.sublist(matched.length - limit) : matched;
        return (lines: out, cursor: _seq, truncated: truncated);
      }
      since = _seq;
      final c = _arrived ??= Completer<void>();
      await c.future.timeout(remaining, onTimeout: () {});
    }
  }

  static bool _matches(
      LogLine l, int minRank, String tag, String text, int? pid) {
    if (l.priorityRank < minRank) return false;
    if (pid != null && l.pid != pid) return false;
    if (tag.isNotEmpty && !(l.tag ?? '').toLowerCase().contains(tag)) {
      return false;
    }
    if (text.isNotEmpty && !l.raw.toLowerCase().contains(text)) return false;
    return true;
  }

  void stop() {
    _idle?.cancel();
    _idle = null;
    _sub?.cancel();
    _sub = null;
    final p = _proc;
    _proc = null;
    p?.kill(ProcessSignal.sigkill);
    _wake();
  }
}

/// One [LogTap] per device serial.
class LogTapRegistry {
  final AdbService _adb;
  final Map<String, LogTap> _taps = {};

  LogTapRegistry(this._adb);

  LogTap forSerial(String serial) =>
      _taps.putIfAbsent(serial, () => LogTap(_adb, serial));

  void dispose() {
    for (final t in _taps.values) {
      t.stop();
    }
    _taps.clear();
  }
}

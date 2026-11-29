import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../../models/log_line.dart';
import '../adb_service.dart';

const _utf8Lenient = Utf8Decoder(allowMalformed: true);

/// Sequence numbers shared by every device's [LogTap], so a cursor from one
/// device's stream means "after this moment" on any other device too,
/// instead of pointing into an unrelated history.
class LogSeq {
  int value = 0;
  int next() => ++value;
}

/// The result of one [LogTap.read].
typedef LogRead = ({
  List<LogLine> lines,
  int cursor,
  bool truncated,
  String? gap,
});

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
  final LogSeq _seq;

  LogTap(this._adb, this.serial, [LogSeq? seq]) : _seq = seq ?? LogSeq();

  final ListQueue<LogLine> _ring = ListQueue();
  Process? _proc;
  StreamSubscription<String>? _sub;
  Timer? _idle;
  Completer<void>? _arrived;
  Future<void>? _starting;
  final _stderr = StringBuffer();

  /// Bumped by [stop] so a start that was in flight gives up its process.
  int _gen = 0;
  int _added = 0;
  bool _everStarted = false;

  /// Highest sequence number dropped from the ring; 0 = none.
  int _evicted = 0;

  /// Sequence number when the stream last restarted after a stop or an
  /// exit; 0 = never restarted.
  int _restartedAt = 0;

  /// Why the last logcat process ended, if it did. Settable for tests.
  String? error;

  bool get running => _proc != null;

  /// Single-flight: concurrent first reads share one logcat process.
  Future<void> _ensureStarted() {
    _touch();
    if (_proc != null) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final gen = _gen;
    error = null;
    _stderr.clear();
    if (_everStarted) {
      // Re-seeding history would repeat lines already in the ring.
      _ring.clear();
      _restartedAt = _seq.value;
    }
    final proc = await _adb.start(
        ['logcat', '-v', 'threadtime', '-T', '$seedLines'],
        serial: serial);
    if (gen != _gen) {
      proc.kill(ProcessSignal.sigkill); // stopped while we were starting
      return;
    }
    _everStarted = true;
    _proc = proc;
    _sub = proc.stdout
        .transform(_utf8Lenient)
        .transform(const LineSplitter())
        .listen(add, onError: (_) {});
    proc.stderr.transform(_utf8Lenient).listen(_stderr.write, onError: (_) {});
    unawaited(proc.exitCode.then((code) {
      if (_proc != proc) return;
      _proc = null;
      final why = _stderr.toString().trim();
      error = 'logcat exited (code $code)${why.isEmpty ? '' : ': $why'}';
      _wake();
    }));
    // Let the history burst land so the first read isn't empty: wait until
    // no line has arrived for 200 ms, at most 3 s.
    final until = DateTime.now().add(const Duration(seconds: 3));
    var last = -1;
    while (DateTime.now().isBefore(until) && _proc == proc) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_added > 0 && _added == last) break;
      last = _added;
    }
  }

  /// Visible for tests: feeds one raw logcat line into the ring.
  void add(String raw) {
    _added++;
    _ring.add(LogLine.parse(raw, _seq.next()));
    if (_ring.length > capacity) _evicted = _ring.removeFirst().seq;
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
  /// to [wait] for at least one to arrive. The returned cursor is the value
  /// to pass back as `since` next time. `gap` explains lines that may be
  /// missing between [since] and this read. Throws [AdbException] when
  /// logcat has failed and nothing matched.
  Future<LogRead> read({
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
    final asked = since;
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
        final err = error;
        if (matched.isEmpty && !running && err != null) {
          throw AdbException(err);
        }
        final truncated = matched.length > limit;
        final out =
            truncated ? matched.sublist(matched.length - limit) : matched;
        return (
          lines: out,
          cursor: _seq.value,
          truncated: truncated,
          gap: _gapSince(asked),
        );
      }
      since = _seq.value;
      final c = _arrived ??= Completer<void>();
      await c.future.timeout(remaining, onTimeout: () {});
    }
  }

  String? _gapSince(int since) {
    if (since <= 0) return null;
    if (_restartedAt > 0 && since < _restartedAt) {
      return 'the logcat stream restarted after this cursor (idle timeout, '
          'device reconnect or logcat exit), so lines in between may be '
          'missing and the re-read history may repeat lines you already saw';
    }
    if (since < _evicted) {
      return 'more than ${LogTap.capacity} lines arrived since this cursor, '
          'so the oldest of them were dropped before this read; read more '
          'often or narrow the filters';
    }
    return null;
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
    _gen++;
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

/// One [LogTap] per device serial, sharing one sequence.
class LogTapRegistry {
  final AdbService _adb;
  final Map<String, LogTap> _taps = {};
  final LogSeq _seq = LogSeq();

  LogTapRegistry(this._adb);

  LogTap forSerial(String serial) =>
      _taps.putIfAbsent(serial, () => LogTap(_adb, serial, _seq));

  void dispose() {
    for (final t in _taps.values) {
      t.stop();
    }
    _taps.clear();
  }
}

import 'dart:io';

import 'package:droid_deck/services/adb_service.dart';
import 'package:droid_deck/services/app_manager.dart';
import 'package:flutter_test/flutter_test.dart';

/// An adb that answers `pm list packages` and `pm path` with what a device
/// (honest or not) would say, and "pulls" by writing to the given target.
const _fakeAdb = r'''
#!/bin/sh
[ "$1" = -s ] && shift 2
case "$1 $2" in
  "shell pm list packages -f") cat "$(dirname "$0")/packages" ;;
  "shell pm list packages -s") ;;
  "shell pm path "*) cat "$(dirname "$0")/paths" ;;
  "pull "*) echo apk > "$3" ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
''';

void main() {
  late Directory tmp;
  late String root;
  late AppManagerService apps;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('droiddeck-test');
    root = '${tmp.path}/apks';
    final adb = File('${tmp.path}/adb')
      ..writeAsStringSync(_fakeAdb.trimLeft());
    Process.runSync('chmod', ['+x', adb.path]);
    apps = AppManagerService(AdbService()..configure(adb.path));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  void device({String packages = '', String paths = ''}) {
    File('${tmp.path}/packages').writeAsStringSync(packages);
    File('${tmp.path}/paths').writeAsStringSync(paths);
  }

  Matcher refuses(String text) => throwsA(isA<AdbException>()
      .having((e) => e.toString(), 'message', contains(text)));

  test('package names follow the Android rule', () {
    for (final ok in ['com.example', 'com.example.app_2', 'a.B']) {
      expect(isValidPackageName(ok), isTrue, reason: ok);
    }
    for (final bad in [
      '', 'android', '..', '../../.config/autostart', 'com.example/..',
      'com..example', '.com.example', 'com.example;reboot', 'com.exa mple',
      'com.2example', 'com.example\n', 'a.${'b' * 260}', //
    ]) {
      expect(isValidPackageName(bad), isFalse, reason: bad);
    }
  });

  test('a package that is not named like one is not listed', () async {
    device(
        packages: 'package:/data/app/a/base.apk=com.example\n'
            'package:/data/app/b/base.apk=../../.config/autostart\n');
    final list = await apps.list('serial');
    expect(list.map((p) => p.package), ['com.example']);
  });

  test('APKs are saved inside the folder of their package', () async {
    device(
        paths: 'package:/data/app/a/base.apk\n'
            'package:/data/app/a/split_config.en.apk\n');
    final dir = await apps.extractApk('serial', 'com.example', root: root);
    expect(dir, '$root/com.example');
    expect(
        Directory(dir).listSync().map((e) => e.path).toSet(),
        {'$dir/base.apk', '$dir/split_config.en.apk'});
  });

  test('an invalid package name is refused before anything is written',
      () async {
    device(paths: 'package:/data/app/a/base.apk\n');
    await expectLater(apps.extractApk('serial', '../escape', root: root),
        refuses('invalid package name'));
    expect(Directory(root).existsSync(), isFalse);
  });

  test('an APK path that is not one is refused, and nothing is pulled',
      () async {
    for (final bad in ['/data/app/..', '/data/app/', '-a', '/data/.bashrc']) {
      device(paths: 'package:/data/app/a/base.apk\npackage:$bad\n');
      await expectLater(apps.extractApk('serial', 'com.example', root: root),
          refuses('invalid APK path'));
      expect(Directory('$root/com.example').listSync(), isEmpty);
    }
  });

  test('a link in place of the folder is not followed', () async {
    device(paths: 'package:/data/app/a/base.apk\n');
    final elsewhere = Directory('${tmp.path}/elsewhere')..createSync();
    Directory(root).createSync();
    Link('$root/com.example').createSync(elsewhere.path);
    await expectLater(apps.extractApk('serial', 'com.example', root: root),
        refuses('link to another folder'));
    expect(elsewhere.listSync(), isEmpty);
  });
}

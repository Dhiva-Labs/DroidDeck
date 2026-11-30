import 'dart:io';

import 'package:droid_deck/providers.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every place that states DroidDeck's version must agree with pubspec.yaml,
/// so a release bump that misses one fails here instead of shipping.
void main() {
  String read(String path) => File(path).readAsStringSync();

  final pubspec = RegExp(r'^version:\s*(\d+\.\d+\.\d+)\+\d+\s*$', multiLine: true)
      .firstMatch(read('pubspec.yaml'))!
      .group(1)!;

  String first(String path, String pattern) {
    final m = RegExp(pattern, multiLine: true).firstMatch(read(path));
    expect(m, isNotNull, reason: 'no version found in $path');
    return m!.group(1)!;
  }

  test('the version MCP clients see', () => expect(appVersion, pubspec));

  test('the snap', () {
    expect(first('snap/snapcraft.yaml', r"^version:\s*'([^']+)'"), pubspec);
  });

  test('the newest Flatpak metainfo release', () {
    expect(
        first('packaging/flatpak/com.dhivalabs.droid_deck.metainfo.xml',
            r'<release version="([^"]+)"'),
        pubspec);
  });

  test('the newest PPA changelog entry', () {
    expect(first('debian/changelog', r'^droiddeck \(([^~)]+)'), pubspec);
  });

  test('the newest released CHANGELOG section', () {
    expect(first('CHANGELOG.md', r'^## (\d+\.\d+\.\d+)'), pubspec);
  });

  test('package names in the install and publishing docs', () {
    final name = RegExp(
        r'(?:droiddeck_|droiddeck-|DroidDeck-|adb-deck_|droiddeck \(|V=)'
        r'(\d+\.\d+\.\d+)');
    for (final doc in ['README.md', 'packaging/SNAP.md', 'packaging/PPA.md']) {
      final found = name.allMatches(read(doc)).map((m) => m.group(1)).toSet();
      expect(found, {pubspec}, reason: doc);
    }
  });
}

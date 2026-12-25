import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('names in brackets in the README are on the screens of the phone', () {
    const root = '../..';
    final source = File('$root/apps/mobile/lib/screens/home_screen.dart')
        .readAsStringSync();
    final appBarTitle = RegExp(r"AppBar\(\s*title: const Text\('[^']+'\)");
    expect(appBarTitle.allMatches(source), hasLength(1));
    final screen = source.replaceFirst(appBarTitle, '');
    final names = RegExp(r'\[([^\]]+)\](?!\()')
        .allMatches(File('$root/README.md').readAsStringSync())
        .map((m) => m[1]!)
        .toSet();
    final missing = names.where((name) => !screen.contains("'$name'"));
    expect(names, containsAll(['backup', 'optimg', 'Delete originals']));
    expect(
      missing,
      isEmpty,
      reason: 'the README has a name that is not on the screens',
    );
  });
}

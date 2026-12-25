import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('the repository paths in CLAUDE.md exist', () {
    const root = '../..';
    final text = File('$root/CLAUDE.md').readAsStringSync();
    final paths = RegExp(r'`([\w.\-/]+)`')
        .allMatches(text)
        .map((m) => m[1]!)
        .where(
          (p) =>
              p.contains('/') ||
              RegExp(r'\.(md|toml|yaml|json|dart)$').hasMatch(p),
        )
        .toSet();
    final missing = paths.where(
      (p) =>
          FileSystemEntity.typeSync('$root/$p') ==
          FileSystemEntityType.notFound,
    );
    expect(paths, isNotEmpty);
    expect(
      missing,
      isEmpty,
      reason: 'CLAUDE.md names a path that does not exist',
    );
  });
}

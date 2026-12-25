import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:optimg_mobile/phone_record.dart';
import 'package:optimg_mobile/photos.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory temp;
  late String path;
  late PhoneRecord record;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('optimg_record_');
    path = '${temp.path}/record.db';
    record = PhoneRecord.open(path);
  });

  tearDown(() async {
    record.close();
    await temp.delete(recursive: true);
  });

  const time = 1798073855380054;

  PhonePhoto photo(String id, [int modifiedAt = time]) => PhonePhoto(
    id: id,
    modifiedAt: DateTime.fromMicrosecondsSinceEpoch(modifiedAt),
    takenAt: DateTime(2026, 12, 23),
    isVideo: false,
  );

  ExportedFile file(String sha256, int size) =>
      ExportedFile(path: '/tmp/$sha256', sha256: sha256, size: size);

  int bytesOf(String id) {
    final db = sqlite3.open(path);
    try {
      return db.select('SELECT bytes FROM photo WHERE id = ?', [
            id,
          ]).single['bytes']
          as int;
    } finally {
      db.close();
    }
  }

  test('a photo is examined again if its modification time differs by one microsecond', () {
    expect(record.isCurrent(photo('a')), isFalse);
    record.setBackedUp(photo('a'), [file('h1', 1)]);
    expect(record.isCurrent(photo('a')), isTrue);
    expect(record.isCurrent(photo('a', time + 1)), isFalse);
    expect(record.isCurrent(photo('a', time - 1)), isFalse);
    expect(record.isCurrent(photo('b')), isFalse);
  });

  test('returns the hashes and the total size of backed-up photos', () {
    record.setBackedUp(photo('a'), [file('h1', 3), file('h2', 5000000000)]);
    record.setOptimized(photo('b'));
    final (:hashes, :bytes) = record.backedUp().values.single;
    expect(hashes, ['h1', 'h2']);
    expect(bytes, 5000000003);
    expect(record.backedUp().keys, ['a']);
  });

  test('the record survives a restart of the app', () {
    record.setBackedUp(photo('a'), [file('h1', 1)]);
    record.setBackedUp(photo('b'), [file('h2', 1)]);
    record.setCopied({'b': photo('b2', time + 7)});
    record.close();

    record = PhoneRecord.open(path);
    expect(record.isCurrent(photo('a')), isTrue);
    expect(record.backedUp().keys, ['a']);
    expect(record.copied(), {'b': 'b2'});
  });

  test('fails and leaves a different file in its place alone', () {
    final other = File('${temp.path}/other')
      ..writeAsStringSync('Not a photo record. ' * 100);
    final before = other.readAsBytesSync();
    expect(() => PhoneRecord.open(other.path), throwsA(isA<SqliteException>()));
    expect(other.readAsBytesSync(), before);
  });

  group('copies', () {
    setUp(() {
      record.setBackedUp(photo('a'), [file('h1', 1), file('h2', 2)]);
      record.setCopied({'a': photo('a2', time + 7)});
    });

    test('are recorded with their own modification time, so the next backup sees no change', () {
      expect(record.stateOf('a2'), PhotoState.optimized);
      expect(record.isCurrent(photo('a2', time + 7)), isTrue);
      expect(record.isCurrent(photo('a2')), isFalse);
    });

    test('the original waits for deletion', () {
      expect(record.stateOf('a'), PhotoState.copied);
      expect(record.isCurrent(photo('a')), isTrue);
      expect(record.copied(), {'a': 'a2'});
      expect(record.backedUp(), isEmpty);
    });

    test('the hashes to ask the PC about before the deletion are kept', () {
      expect(record.hashesOf('a'), ['h1', 'h2']);
      expect(record.hashesOf('missing id'), isEmpty);
    });

    test(
      'a forgotten original no longer waits, and the record of its copy stays',
      () {
        record.forgetAll(['a']);
        expect(record.copied(), isEmpty);
        expect(record.stateOf('a'), isNull);
        expect(record.stateOf('a2'), PhotoState.optimized);
      },
    );

    test('backing up the original again forgets the new id', () {
      record.setBackedUp(photo('a', time + 1), [file('h3', 1)]);
      expect(record.copied(), isEmpty);
      expect(record.backedUp().keys, ['a']);
      expect(record.stateOf('a2'), PhotoState.optimized);

      record.setCopied({'a': photo('a2')});
      expect(record.copied(), {'a': 'a2'});
    });

    test('reporting the same copy again does not touch the record of a copy changed in the meantime', () {
      record.setCopied({'a': photo('a2', time + 99)});
      expect(record.copied(), {'a': 'a2'});
      expect(record.isCurrent(photo('a2', time + 99)), isFalse);
    });

    test('a newly made copy replaces the earlier one', () {
      record.setCopied({'a': photo('a3')});
      expect(record.copied(), {'a': 'a3'});
      expect(record.isCurrent(photo('a3')), isTrue);
    });
  });

  test('an original never confirmed on the PC does not wait for deletion', () {
    record.setCopied({'a': photo('a2')});
    expect(record.copied(), isEmpty);
    expect(record.stateOf('a'), isNull);
  });

  test('an original recorded as optimized does not wait for deletion', () {
    record.setBackedUp(photo('a'), [file('h1', 1)]);
    record.setOptimized(photo('a'));
    record.setOptimized(photo('b'));
    expect(record.hashesOf('a'), ['h1']);
    expect(record.hashesOf('b'), isEmpty);
    record.setCopied(
      {'a': photo('a2'), 'b': photo('b2')},
      unchanged: {'a', 'b'},
    );
    expect(record.copied(), isEmpty);
    for (final id in ['a', 'b']) {
      expect(record.stateOf(id), PhotoState.optimized);
      expect(record.stateOf('${id}2'), isNull);
    }
  });

  test(
    'a photo kept as is still remembers the files confirmed during the backup',
    () {
      record.setBackedUp(photo('a'), [file('h1', 3), file('h2', 4)]);
      record.setOptimized(photo('a', time + 1));
      expect(record.stateOf('a'), PhotoState.optimized);
      expect(record.isCurrent(photo('a', time + 1)), isTrue);
      expect(record.hashesOf('a'), ['h1', 'h2']);
      expect(bytesOf('a'), 7);

      record.setOptimized(photo('a'), files: const []);
      expect(record.hashesOf('a'), isEmpty);
      expect(bytesOf('a'), 0);
    },
  );

  group('many at once', () {
    setUp(() {
      record
        ..setBackedUp(photo('a'), [file('h1', 3)])
        ..setBackedUp(photo('b'), [file('h2', 4)])
        ..setBackedUp(photo('c'), [file('h3', 5)]);
    });

    void failOn(String event, String id) => sqlite3.open(path)
      ..execute('''
        CREATE TRIGGER fail BEFORE $event ON photo
        WHEN ${event == 'DELETE' ? 'OLD' : 'NEW'}.id = '$id'
        BEGIN SELECT RAISE(ABORT, 'fail'); END
      ''')
      ..close();

    test('forgets only what it is given', () {
      record.forgetAll(['a', 'c', 'missing id']);
      expect(record.backedUp().keys, ['b']);
    });

    test('records only what it is given as optimized and still remembers the files', () {
      record.setAllOptimized([photo('a', time + 1), photo('c')]);
      expect(record.backedUp().keys, ['b']);
      expect(record.stateOf('a'), PhotoState.optimized);
      expect(record.isCurrent(photo('a', time + 1)), isTrue);
      expect(record.hashesOf('a'), ['h1']);
    });

    test('changes nothing if forgetting fails', () {
      failOn('DELETE', 'c');
      expect(
        () => record.forgetAll(['a', 'b', 'c']),
        throwsA(isA<SqliteException>()),
      );
      expect(record.backedUp().keys, unorderedEquals(['a', 'b', 'c']));
    });

    test('changes nothing if recording fails', () {
      failOn('UPDATE', 'c');
      expect(
        () => record.setAllOptimized([photo('a'), photo('b'), photo('c')]),
        throwsA(isA<SqliteException>()),
      );
      expect(record.backedUp().keys, unorderedEquals(['a', 'b', 'c']));
    });
  });

  test('only items added unchanged take over the files of the original', () {
    record
      ..setBackedUp(photo('a'), [file('h1', 3), file('h2', 4)])
      ..setBackedUp(photo('b'), [file('h3', 5)])
      ..setBackedUp(photo('b2'), [file('small', 1)])
      ..setCopied(
        {'a': photo('a2', time + 7), 'b': photo('b2')},
        unchanged: {'a'},
      );
    expect(record.copied(), {'a': 'a2', 'b': 'b2'});
    expect(record.stateOf('a2'), PhotoState.optimized);
    expect(record.isCurrent(photo('a2', time + 7)), isTrue);
    expect(record.hashesOf('a2'), ['h1', 'h2']);
    expect(bytesOf('a2'), 7);
    expect(record.stateOf('b2'), PhotoState.optimized);
    expect(record.hashesOf('b2'), isEmpty);
    expect(bytesOf('b2'), 0);
  });

  group('photos to ask the PC about again', () {
    setUp(() {
      record
        ..setBackedUp(photo('a'), [file('h1', 1), file('h2', 1)])
        ..setBackedUp(photo('kept'), [file('h3', 1)])
        ..setOptimized(photo('kept'))
        ..setBackedUp(photo('waiting'), [file('h4', 1)])
        ..setCopied({'waiting': photo('small')});
    });

    test('are backedUp and optimized ones with known files', () {
      expect(record.hashesToCheck(), {
        'a': ['h1', 'h2'],
        'kept': ['h3'],
      });
    });

    test(
      'a photo with missing files keeps its record and is examined again',
      () {
        record.examineAgain(['a', 'kept', 'waiting', 'missing id']);
        expect(record.stateOf('a'), PhotoState.backedUp);
        expect(record.hashesOf('a'), ['h1', 'h2']);
        expect(record.isCurrent(photo('a')), isFalse);
        expect(record.stateOf('kept'), PhotoState.optimized);
        expect(record.hashesOf('kept'), ['h3']);
        expect(record.isCurrent(photo('kept')), isFalse);
        expect(record.isCurrent(photo('kept', 0)), isFalse);
        expect(record.copied(), {'waiting': 'small'});
        expect(record.isCurrent(photo('waiting')), isTrue);
      },
    );

    test('a photo to examine again is not asked about but its files still count as originals', () {
      record.examineAgain(['a']);
      expect(record.hashesToCheck(), {
        'kept': ['h3'],
      });
      expect(record.originalHashes(), {'h1', 'h2', 'h3', 'h4'});
    });

    test('no record changes if it fails midway', () {
      sqlite3.open(path)
        ..execute('''
          CREATE TRIGGER fail BEFORE UPDATE ON photo WHEN NEW.id = 'kept'
          BEGIN SELECT RAISE(ABORT, 'fail'); END
        ''')
        ..close();
      expect(
        () => record.examineAgain(['a', 'kept']),
        throwsA(isA<SqliteException>()),
      );
      expect(record.isCurrent(photo('a')), isTrue);
      expect(record.stateOf('a'), PhotoState.backedUp);
      expect(record.isCurrent(photo('kept')), isTrue);
    });
  });

  test('neither the original nor the copy changes if it fails midway', () {
    record.setBackedUp(photo('a'), [file('h1', 1)]);
    record.setBackedUp(photo('b'), [file('h2', 1)]);
    sqlite3.open(path)
      ..execute('''
        CREATE TRIGGER fail BEFORE INSERT ON photo WHEN NEW.id = 'b2'
        BEGIN SELECT RAISE(ABORT, 'fail'); END
      ''')
      ..close();
    expect(
      () => record.setCopied({'a': photo('a2'), 'b': photo('b2')}),
      throwsA(isA<SqliteException>()),
    );
    expect(record.copied(), isEmpty);
    expect(record.backedUp().keys, unorderedEquals(['a', 'b']));
    expect(record.stateOf('a2'), isNull);
    record.setCopied({'a': photo('a2')});
    expect(record.copied(), {'a': 'a2'});
  });
}

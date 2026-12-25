import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp, root;
  late PhotoStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('optimg_store_');
    root = Directory('${temp.path}/photos');
    store = await PhotoStore.create(root);
    await store.addPhone('p1', 'iPhone');
  });

  tearDown(() async {
    store.close();
    await temp.delete(recursive: true);
  });

  String hashOf(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  FileInfo info(String content, {String name = 'IMG_1.HEIC', int? size}) =>
      FileInfo(
        sha256: hashOf(content),
        name: name,
        size: size ?? utf8.encode(content).length,
        takenAt: DateTime(2026, 12, 23, 10),
      );

  Stream<List<int>> body(String content) => Stream.value(utf8.encode(content));

  Future<void> save(
    String content, {
    String name = 'IMG_1.HEIC',
    String phoneId = 'p1',
  }) => store.save(phoneId, info(content, name: name), body(content));

  Future<FileStatus?> check(String content) async =>
      (await store.check('p1', [hashOf(content)]))[hashOf(content)];

  Future<bool?> verify(String content) async =>
      (await store.verify('p1', [hashOf(content)]))[hashOf(content)];

  Map<String, String> saved() => {
    for (final file in root.listSync(recursive: true).whereType<File>())
      if (file.path.substring(root.path.length + 1).replaceAll(r'\', '/')
          case final path when !path.startsWith('.optimg/'))
        path: file.readAsStringSync(),
  };

  List<FileSystemEntity> receiving() =>
      Directory('${root.path}/.optimg/tmp').listSync();

  File inMonth(String name) => File('${root.path}/iPhone/2026/12/$name');

  Future<bool?> verifyReading(
    String content,
    Stream<List<int>> Function(File real) read,
  ) => IOOverrides.runZoned(
    () => verify(content),
    createFile: (path) {
      final real = Zone.root.run(() => File(path));
      return _ReadFile(real, () => read(real));
    },
  );

  Future<void> expectMissing(Future<void> result) =>
      expectLater(result, throwsA(isA<StoreMissing>()));

  test('where files are stored', () async {
    await save('a');
    expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'a'});
    expect(await check('a'), FileStatus.stored);
    expect(await verify('a'), isTrue);
    expect(receiving(), isEmpty);
  });

  test('the month taken is a folder of two digits', () async {
    await store.save(
      'p1',
      FileInfo(
        sha256: hashOf('a'),
        name: 'x.jpg',
        size: 1,
        takenAt: DateTime(2026, 1, 1, 0, 30),
      ),
      body('a'),
    );
    expect(saved().keys, ['iPhone/2026/01/x.jpg']);
  });

  group('date of the file', () {
    Future<void> saveTakenAt(DateTime takenAt) => store.save(
      'p1',
      FileInfo(sha256: hashOf('a'), name: 'x.jpg', size: 1, takenAt: takenAt),
      body('a'),
    );

    test('is when it was taken', () async {
      final takenAt = DateTime(2019, 7, 4, 21, 30, 58);
      await saveTakenAt(takenAt);
      final file = File('${root.path}/iPhone/2019/07/x.jpg');
      expect(file.lastModifiedSync(), takenAt);
    });

    for (final takenAt in [
      DateTime(1979, 12, 31, 23, 59, 59),
      DateTime(1970),
      DateTime(1969, 12, 31, 23, 59, 59, 500),
      DateTime(1955, 11, 5, 6, 15),
      DateTime(1600, 2, 29),
      DateTime(1),
      DateTime(9999, 12, 31),
    ]) {
      test('stores and verifies a photo taken at $takenAt', () async {
        await saveTakenAt(takenAt);
        expect(saved().values, ['a']);
        expect(receiving(), isEmpty);
        expect(await check('a'), FileStatus.stored);
        expect(await verify('a'), isTrue);

        store.close();
        store = await PhotoStore.open(root);
        expect(await check('a'), FileStatus.stored);
        expect(saved().values, ['a']);
      });
    }

    test('stores the file even if the date cannot be set', () async {
      var refused = 0;
      await IOOverrides.runZoned(
        () => save('a'),
        createFile: (path) {
          final real = Zone.root.run(() => File(path));
          return path.contains('/.optimg/tmp/')
              ? _DatelessFile(real, () => refused++)
              : real;
        },
      );
      expect(refused, 1);
      expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'a'});
      expect(receiving(), isEmpty);
      expect(await verify('a'), isTrue);
    });
  });

  test('rejects a different hash and leaves nothing behind', () async {
    await expectLater(
      store.save('p1', info('a'), body('b')),
      throwsA(isA<HashMismatch>()),
    );
    expect(saved(), isEmpty);
    expect(receiving(), isEmpty);
    expect(await check('a'), FileStatus.missing);
  });

  test('rejects a size that differs from the announced one even if the hash is right', () async {
    for (final size in [0, 2]) {
      await expectLater(
        store.save('p1', info('a', size: size), body('a')),
        throwsA(isA<HashMismatch>()),
      );
    }
    expect(saved(), isEmpty);
    expect(receiving(), isEmpty);
  });

  test('stops receiving beyond the announced size', () async {
    var sent = 0;
    Stream<List<int>> endless() async* {
      while (sent < 1000) {
        sent++;
        yield [0];
      }
    }

    await expectLater(
      store.save('p1', info('abc'), endless()),
      throwsA(isA<HashMismatch>()),
    );
    expect(sent, lessThan(10));
    expect(saved(), isEmpty);
    expect(receiving(), isEmpty);
  });

  test(
    'passes on the stream error of a cut transfer and leaves nothing behind',
    () async {
      Stream<List<int>> broken() async* {
        yield utf8.encode('a');
        throw const SocketException('cut off');
      }

      await expectLater(
        store.save('p1', info('ab'), broken()),
        throwsA(isA<SocketException>()),
      );
      expect(saved(), isEmpty);
      expect(receiving(), isEmpty);
      expect(await check('ab'), FileStatus.missing);
    },
  );

  test('numbers a file with the same name and other content, leaving the first one alone', () async {
    await save('a');
    await save('b');
    await save('c', name: 'img_1.heic');
    expect(saved(), {
      'iPhone/2026/12/IMG_1.HEIC': 'a',
      'iPhone/2026/12/IMG_1 (2).HEIC': 'b',
      'iPhone/2026/12/img_1 (3).heic': 'c',
    });
  });

  test(
    'composed and decomposed Hangul names do not overwrite each other',
    () async {
      await save('a', name: '\uac00.jpg');
      await save('b', name: '\u1100\u1161.jpg');
      expect(saved().values.toSet(), {'a', 'b'});
      expect(await verify('a'), isTrue);
      expect(await verify('b'), isTrue);
    },
  );

  group('whether the index can be written', () {
    test('really writes and leaves the records alone', () async {
      await save('a');
      final index = File('${root.path}/.optimg/index.db');
      final before = await index.readAsBytes();
      expect(await store.canWrite(), isTrue);
      expect(await index.readAsBytes(), isNot(before));
      expect(await check('a'), FileStatus.stored);
    });

    test('is false if the file was replaced', () async {
      final copied = await Process.run('cp', [
        '-R',
        root.path,
        '${root.path}2',
      ]);
      expect(copied.exitCode, 0);
      await root.rename('${temp.path}/unplugged');
      await Directory('${root.path}2').rename(root.path);
      expect(await store.canWrite(), isFalse);
    }, testOn: '!windows');

    test('looks after an earlier write has ended', () async {
      for (var i = 0; i < 2000; i++) {
        File('${root.path}/$i').createSync();
      }
      final adding = store.addPhone('p2', 'iPad');
      await PhotoStore.existsAt(root);
      await PhotoStore.existsAt(root);
      final db = sqlite3.open('${root.path}/.optimg/index.db');
      addTearDown(db.close);
      bool added() =>
          db.select("SELECT 1 FROM phone WHERE id = 'p2'").isNotEmpty;
      expect(added(), isFalse);
      await store.canWrite();
      expect(added(), isTrue);
      await adding;
    });
  });

  test('does not overwrite a file the user put there either', () async {
    await inMonth('img_1.heic').create(recursive: true);
    await inMonth('img_1.heic').writeAsString('user');
    await save('a');
    expect(saved(), {
      'iPhone/2026/12/img_1.heic': 'user',
      'iPhone/2026/12/IMG_1 (2).HEIC': 'a',
    });
  });

  test(
    'storing the same content again keeps one file, and the sender can finish',
    () async {
      await save('a');
      final again = StreamController<List<int>>();
      final result = store.save(
        'p1',
        info('a', name: 'other.HEIC'),
        again.stream,
      );
      again.add(utf8.encode('a'));
      await again.close().timeout(const Duration(seconds: 5));
      await result;
      expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'a'});
    },
  );

  test(
    'names and contents are not mixed up when storing at the same time',
    () async {
      await Future.wait([
        for (var i = 0; i < 10; i++) save('$i'),
        for (var i = 0; i < 5; i++) save('same content', name: 'same.jpg'),
      ]);
      final files = saved();
      expect(files, hasLength(11));
      expect(files.values.toSet(), {
        for (var i = 0; i < 10; i++) '$i',
        'same content',
      });
      for (final content in files.values) {
        expect(await verify(content), isTrue);
      }
      expect(receiving(), isEmpty);
    },
  );

  test('nothing is overwritten when the same folder is opened twice', () async {
    final other = await PhotoStore.open(root);
    addTearDown(other.close);
    for (var i = 0; i < 10; i++) {
      await Future.wait([
        store.save('p1', info('a$i'), body('a$i')),
        other.save('p1', info('b$i'), body('b$i')),
      ]);
    }
    expect(saved().values.toSet(), {
      for (var i = 0; i < 10; i++) ...['a$i', 'b$i'],
    });
  });

  test('phones with the same name get separate folders, and a phone added again keeps its own', () async {
    await store.addPhone('p2', 'iPhone');
    await store.addPhone('p3', 'IPHONE');
    await store.addPhone('p1', 'changed name');
    await save('a');
    await save('a', phoneId: 'p2');
    await save('a', phoneId: 'p3');
    expect(saved().keys, {
      'iPhone/2026/12/IMG_1.HEIC',
      'iPhone (2)/2026/12/IMG_1.HEIC',
      'IPHONE (3)/2026/12/IMG_1.HEIC',
    });
  });

  test('phones added at the same time get separate folders', () async {
    await Future.wait([
      for (var i = 0; i < 5; i++) store.addPhone('new$i', 'new phone'),
    ]);
    for (var i = 0; i < 5; i++) {
      await save('a', phoneId: 'new$i');
    }
    expect(saved(), hasLength(5));
  });

  test('each phone has its own records', () async {
    await store.addPhone('p2', 'iPhone');
    await save('a', phoneId: 'p2');
    expect(await check('a'), FileStatus.missing);
    expect(await verify('a'), isFalse);
  });

  group('dangerous names', () {
    const expected = {
      '../x.jpg': '.._x.jpg',
      r'..\x.jpg': '.._x.jpg',
      '/etc/x.jpg': '_etc_x.jpg',
      'a:b.HEIC': 'a_b.HEIC',
      'a\u0000\n<>"|?*.jpg': 'a________.jpg',
      'CON.jpg': '_CON.jpg',
      'con': '_con',
      'Com1.tar.gz': '_Com1.tar.gz',
      'NUL .jpg': '_NUL .jpg',
      'CONTACT.jpg': 'CONTACT.jpg',
      '._IMG_1.jpg': '_._IMG_1.jpg',
      '': '_',
      '.': '_',
      '..': '_',
      '   ': '_',
      'x.jpg.': 'x.jpg',
      'x.jpg . ': 'x.jpg',
    };

    expected.forEach((name, want) {
      test('file ${jsonEncode(name)}', () async {
        await save('a', name: name);
        expect(saved(), {'iPhone/2026/12/$want': 'a'});
        expect(await verify('a'), isTrue);
      });

      test('phone ${jsonEncode(name)}', () async {
        await store.addPhone('p2', name);
        await save('a', phoneId: 'p2');
        expect(saved(), {'$want/2026/12/IMG_1.HEIC': 'a'});
      });
    });

    test(
      'a phone named .optimg does not get mixed up with the index folder',
      () async {
        await store.addPhone('p2', '.OPTIMG');
        await save('a', phoneId: 'p2');
        expect(saved().keys, ['.OPTIMG (2)/2026/12/IMG_1.HEIC']);
      },
    );

    test(
      'shortens a name that is too long but keeps the extension and number',
      () async {
        final name = '${'가' * 200}.HEIC';
        await save('a', name: name);
        await save('b', name: name);
        final names = saved().keys.map((path) => path.split('/').last).toList()
          ..sort((a, b) => a.length - b.length);
        expect(names.first, matches(RegExp(r'^가+\.HEIC$')));
        expect(names.last, matches(RegExp(r'^가+ \(2\)\.HEIC$')));
        expect(
          names.map((name) => utf8.encode(name).length),
          everyElement(lessThanOrEqualTo(255)),
        );
      },
    );

    test(
      'stores a name with a long part that looks like an extension',
      () async {
        await save('a', name: 'x.${'y' * 400}');
        expect(await verify('a'), isTrue);
      },
    );
  });

  test('verify is false after damage', () async {
    await save('abc');
    await inMonth('IMG_1.HEIC').writeAsString('abd');
    expect(await verify('abc'), isFalse);
  });

  test('after deletion check is missing and verify is false', () async {
    await save('a');
    await inMonth('IMG_1.HEIC').delete();
    expect(await check('a'), FileStatus.missing);
    expect(await verify('a'), isFalse);
  });

  for (final name in ['IMG_1.HEIC', 'img_1.heic']) {
    test(
      'tells apart a deleted file and another of the same size that takes its place as $name',
      () async {
        await save('aaa');
        await inMonth('IMG_1.HEIC').delete();
        await save('bbb', name: name);
        expect(await check('aaa'), FileStatus.missing);
        expect(await check('bbb'), FileStatus.stored);

        await save('aaa');
        expect(saved(), {
          'iPhone/2026/12/$name': 'bbb',
          'iPhone/2026/12/IMG_1 (2).HEIC': 'aaa',
        });
        expect(await verify('aaa'), isTrue);
        expect(await verify('bbb'), isTrue);
      },
    );
  }

  test('damage of the same size is repaired by receiving the original again after verify', () async {
    await save('abc');
    await inMonth('IMG_1.HEIC').writeAsString('abd');
    expect(await verify('abc'), isFalse);
    expect(await check('abc'), FileStatus.missing);
    await save('abc');
    expect(saved(), {
      'iPhone/2026/12/IMG_1.HEIC': 'abd',
      'iPhone/2026/12/IMG_1 (2).HEIC': 'abc',
    });
    expect(await check('abc'), FileStatus.stored);
    expect(await verify('abc'), isTrue);
  });

  group('while verify reads', () {
    test('a read error is passed on and the record kept', () async {
      await save('abc');
      Stream<List<int>> broken(File real) async* {
        yield utf8.encode('a');
        throw FileSystemException(
          'read failed',
          real.path,
          const OSError('', 5),
        );
      }

      await expectLater(
        verifyReading('abc', broken),
        throwsA(isA<FileSystemException>()),
      );
      expect(await check('abc'), FileStatus.stored);
      expect(await verify('abc'), isTrue);
    });

    test('a missing storage folder is StoreMissing, and the records are there when it is back', () async {
      await save('abc');
      final away = Directory('${temp.path}/unplugged');
      final reads = <Stream<List<int>> Function(File)>[
        (real) => Stream.fromFuture(real.readAsBytes()),
        (real) => body('a'),
      ];
      for (final read in reads) {
        await expectLater(
          verifyReading('abc', (real) {
            root.renameSync(away.path);
            return read(real);
          }),
          throwsA(isA<StoreMissing>()),
        );
        expect(root.existsSync(), isFalse);
        away.renameSync(root.path);
        expect(await check('abc'), FileStatus.stored);
        expect(await verify('abc'), isTrue);
      }
    }, testOn: '!windows');

    Stream<List<int>> Function(File) savedMeanwhile() {
      final outside = Zone.current;
      return (real) async* {
        final List<int> old;
        try {
          old = await real.readAsBytes();
        } finally {
          await outside.run(() => save('abc'));
        }
        yield old;
      };
    }

    test('the new record is not deleted if the file is stored again under another name', () async {
      await save('abc');
      await inMonth('IMG_1.HEIC').writeAsString('ab');
      expect(await verifyReading('abc', savedMeanwhile()), isFalse);
      expect(saved(), hasLength(2));
      expect(await check('abc'), FileStatus.stored);
    });

    test('the new record is not deleted if a missing file is stored again under the same name', () async {
      await save('abc');
      await inMonth('IMG_1.HEIC').delete();
      expect(await verifyReading('abc', savedMeanwhile()), isFalse);
      expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'abc'});
      expect(await check('abc'), FileStatus.stored);
    });
  });

  test('records a deleted file again when it is received again', () async {
    await save('a');
    await inMonth('IMG_1.HEIC').delete();
    await save('a');
    expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'a'});
    expect(await verify('a'), isTrue);
  });

  test('leaves a file of a different size alone and records the one received again', () async {
    await save('abc');
    await inMonth('IMG_1.HEIC').writeAsString('ab');
    expect(await check('abc'), FileStatus.missing);
    await save('abc');
    expect(saved(), {
      'iPhone/2026/12/IMG_1.HEIC': 'ab',
      'iPhone/2026/12/IMG_1 (2).HEIC': 'abc',
    });
    expect(await check('abc'), FileStatus.stored);
    expect(await verify('abc'), isTrue);
  });

  test('a file moved but not recorded is only received once more', () async {
    final index = sqlite3.open('${root.path}/.optimg/index.db');
    addTearDown(index.close);
    index.execute('''
      CREATE TRIGGER stop BEFORE INSERT ON file
      BEGIN SELECT RAISE(ABORT, 'off'); END''');
    await expectLater(save('a'), throwsA(isA<SqliteException>()));
    expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'a'});
    expect(await check('a'), FileStatus.missing);

    index.execute('DROP TRIGGER stop');
    await save('a');
    expect(saved(), {
      'iPhone/2026/12/IMG_1.HEIC': 'a',
      'iPhone/2026/12/IMG_1 (2).HEIC': 'a',
    });
    expect(await verify('a'), isTrue);
  });

  test(
    'a registered copy is optimizedCopy even if the file is stored',
    () async {
      await save('a');
      await store.registerCopies('p1', [hashOf('a'), hashOf('b')]);
      await store.registerCopies('p1', [hashOf('b')]);
      expect(await check('a'), FileStatus.optimizedCopy);
      expect(await check('b'), FileStatus.optimizedCopy);
      expect(await check('c'), FileStatus.missing);
    },
  );

  test('a phone that was never added is an ArgumentError', () async {
    await expectLater(store.check('x', []), throwsArgumentError);
    await expectLater(store.verify('x', []), throwsArgumentError);
    await expectLater(store.registerCopies('x', []), throwsArgumentError);
    await expectLater(save('a', phoneId: 'x'), throwsArgumentError);
    expect(saved(), isEmpty);
  });

  group('missing folder', () {
    test('open throws StoreMissing and does not make the folder', () async {
      final missing = Directory('${temp.path}/none');
      await expectLater(PhotoStore.open(missing), throwsA(isA<StoreMissing>()));
      expect(missing.existsSync(), isFalse);

      final plain = await Directory('${temp.path}/plain').create();
      await expectLater(PhotoStore.open(plain), throwsA(isA<StoreMissing>()));
      expect(plain.listSync(), isEmpty);
    });

    test('a folder that cannot even be looked up counts as missing and works again when it is back', () async {
      await save('a');
      Future<void> chmod(String mode) =>
          Process.run('chmod', [mode, root.path]);
      addTearDown(() => chmod('700'));
      await chmod('000');
      await expectMissing(save('b'));
      await expectMissing(check('a'));
      await expectMissing(PhotoStore.open(root));
      expect(await PhotoStore.existsAt(root), isFalse);

      await chmod('700');
      expect(await PhotoStore.existsAt(root), isTrue);
      expect(await check('a'), FileStatus.stored);
    }, testOn: '!windows');

    group('while running', () {
      test('everything is refused and nothing made again if the storage folder disappears', () async {
        await save('a');
        await root.rename('${temp.path}/unplugged');
        await expectMissing(store.check('p1', [hashOf('a')]));
        await expectMissing(save('b'));
        await expectMissing(store.verify('p1', [hashOf('a')]));
        await expectMissing(store.registerCopies('p1', [hashOf('a')]));
        await expectMissing(store.addPhone('p2', 'iPhone'));
        expect(root.existsSync(), isFalse);
      });

      test('everything is refused if only .optimg disappears', () async {
        await save('a');
        await Directory('${root.path}/.optimg').rename('${temp.path}/gone');
        await expectMissing(store.check('p1', [hashOf('a')]));
        await expectMissing(save('b'));
        await expectMissing(store.verify('p1', [hashOf('a')]));
        expect(Directory('${root.path}/.optimg').existsSync(), isFalse);
      });

      test(
        'also refuses and makes nothing again if it disappears while receiving',
        () async {
          Stream<List<int>> unplugged() async* {
            yield utf8.encode('a');
            await root.rename('${temp.path}/unplugged');
            yield utf8.encode('b');
          }

          await expectMissing(store.save('p1', info('ab'), unplugged()));
          expect(root.existsSync(), isFalse);
        },
      );
    }, testOn: '!windows');

    group('when the drive is unplugged while running', () {
      late String drive;

      void plug() {
        final result = Process.runSync('subst', [drive, root.path]);
        expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      }

      void unplug() {
        Process.runSync('subst', [drive, '/D']);
        expect(Directory('$drive\\').existsSync(), isFalse);
      }

      setUp(() async {
        await save('abc');
        store.close();
        drive =
            [
              for (final letter in 'ZYXWVUTSRQPONMLKJIHGFED'.split(''))
                '$letter:',
            ].firstWhere(
              (drive) =>
                  !Directory('$drive\\').existsSync() &&
                  Process.runSync('subst', [drive, root.path]).exitCode == 0,
            );
        addTearDown(() => Process.runSync('subst', [drive, '/D']));
        store = await PhotoStore.open(Directory('$drive\\'));
      });

      Future<void> expectIntact() async {
        plug();
        expect(saved(), {'iPhone/2026/12/IMG_1.HEIC': 'abc'});
        expect(await check('abc'), FileStatus.stored);
        expect(await verify('abc'), isTrue);
      }

      test(
        'refuses everything and continues when it is plugged in again',
        () async {
          unplug();
          await expectMissing(store.check('p1', [hashOf('abc')]));
          await expectMissing(save('b'));
          await expectMissing(store.verify('p1', [hashOf('abc')]));
          await expectMissing(store.registerCopies('p1', [hashOf('abc')]));
          await expectMissing(store.addPhone('p2', 'iPhone'));
          await expectMissing(PhotoStore.open(Directory('$drive\\')));
          await expectIntact();
          await save('b');
          expect(await verify('b'), isTrue);
        },
      );

      test('refuses the file being received', () async {
        Stream<List<int>> unplugged() async* {
          yield utf8.encode('a');
          unplug();
          yield utf8.encode('b');
        }

        await expectMissing(store.save('p1', info('ab'), unplugged()));
        await expectIntact();
        expect(await check('ab'), FileStatus.missing);
      });

      test('keeps the record of the file verify was reading', () async {
        final reads = <Stream<List<int>> Function(File)>[
          (real) => Stream.fromFuture(real.readAsBytes()),
          (real) => body('a'),
        ];
        for (final read in reads) {
          await expectMissing(
            verifyReading('abc', (real) {
              unplug();
              return read(real);
            }),
          );
          await expectIntact();
        }
      });
    }, testOn: 'windows');
  });

  test(
    'opens with a temporary file it cannot delete and deletes it next time',
    () async {
      final held = await File('${root.path}/.optimg/tmp/held')
          .writeAsString('being scanned');
      await File('${root.path}/.optimg/tmp/left')
          .writeAsString('partly received file');
      final void Function() release;
      if (Platform.isWindows) {
        release = held.openSync().closeSync;
      } else {
        Process.runSync('chflags', ['uchg', held.path]);
        release = () => Process.runSync('chflags', ['nouchg', held.path]);
      }
      var released = false;
      addTearDown(() {
        if (!released) release();
      });

      store.close();
      store = await PhotoStore.open(root);
      expect(receiving().map((file) => file.uri.pathSegments.last), ['held']);
      await save('a');
      expect(await verify('a'), isTrue);

      release();
      released = true;
      store.close();
      store = await PhotoStore.open(root);
      expect(receiving(), isEmpty);
    },
    testOn: 'windows || mac-os',
  );

  test('does not hold on to a damaged index it cannot open', () async {
    final other = Directory('${temp.path}/damaged');
    (await PhotoStore.create(other)).close();
    final index = File('${other.path}/.optimg/index.db');
    await index.writeAsString('Not an SQLite file. ' * 100);
    await expectLater(PhotoStore.open(other), throwsA(isA<SqliteException>()));

    final open = await Process.run('lsof', ['-p', '$pid']);
    expect(open.stdout, contains('photos/.optimg/index.db'));
    expect(open.stdout, isNot(contains('damaged/.optimg/index.db')));
  }, testOn: '!windows');

  test(
    'open deletes only files in .optimg/tmp/ and keeps the records',
    () async {
      await save('a');
      await File('${root.path}/.optimg/tmp/left')
          .writeAsString('partly received file');
      final mine = await File('${root.path}/mine.txt').writeAsString('user');
      store.close();
      store = await PhotoStore.open(root);
      expect(receiving(), isEmpty);
      expect(mine.existsSync(), isTrue);
      expect(await verify('a'), isTrue);
    },
  );

  test('create in a folder already in use keeps the records', () async {
    await save('a');
    store.close();
    store = await PhotoStore.create(root);
    expect(await check('a'), FileStatus.stored);
  });

  test('the records move with the storage folder', () async {
    await save('a');
    store.close();
    root = await root.rename('${temp.path}/moved');
    store = await PhotoStore.open(root);
    expect(await verify('a'), isTrue);
  });

  test('only the error of a full disk becomes DiskFull', () {
    Exception convert(int code, {required bool windows}) => storageError(
      FileSystemException('', '', OSError('', code)),
      windows: windows,
    );

    expect(convert(112, windows: true), isA<DiskFull>());
    expect(convert(39, windows: true), isA<DiskFull>());
    expect(convert(28, windows: true), isA<FileSystemException>());
    expect(convert(28, windows: false), isA<DiskFull>());
    expect(convert(39, windows: false), isA<FileSystemException>());
    expect(convert(112, windows: false), isA<FileSystemException>());
    expect(
      storageError(const FileSystemException(), windows: false),
      isA<FileSystemException>(),
    );
  });
}

class _ReadFile implements File {
  _ReadFile(this._real, this._read);

  final File _real;
  final Stream<List<int>> Function() _read;

  @override
  Stream<List<int>> openRead([int? start, int? end]) => _read();

  @override
  Future<bool> exists() => _real.exists();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DatelessFile implements File {
  _DatelessFile(this._real, this._onRefuse);

  final File _real;
  final void Function() _onRefuse;

  @override
  Future<dynamic> setLastModified(DateTime time) async {
    _onRefuse();
    throw FileSystemException(
      'could not set the date',
      path,
      const OSError('', 87),
    );
  }

  @override
  String get path => _real.path;

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      _real.create(recursive: recursive, exclusive: exclusive);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _real.open(mode: mode);

  @override
  Future<File> rename(String newPath) => _real.rename(newPath);

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _real.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

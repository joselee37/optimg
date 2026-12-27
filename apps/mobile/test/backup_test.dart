import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:optimg_mobile/backup.dart';
import 'package:optimg_mobile/phone_record.dart';
import 'package:optimg_mobile/photos.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;

import 'fakes.dart';

const _photo = PhotoFileKind.photo;
const _video = PhotoFileKind.video;
const _editedPhoto = PhotoFileKind.editedPhoto;
const _editedVideo = PhotoFileKind.editedVideo;

void main() {
  late Directory shared;
  late ServerIdentity identity;

  late Directory temp, root;
  late _Store store;
  late PhotoServer server;
  late PairedPc pc;
  late int port;
  late PcClient client;
  late _Photos photos;
  late PhoneRecord record;

  setUpAll(() async {
    shared = await Directory.systemTemp.createTemp('optimg_identity_');
    identity = await ServerIdentity.load(shared);
  });

  tearDownAll(() => shared.delete(recursive: true));

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('optimg_backup_');
    root = Directory('${temp.path}/pc');
    photos = _Photos(Directory('${temp.path}/phone'));
    store = _Store(await PhotoStore.create(root), photos.calls);
    server = PhotoServer(store: store, identity: identity, pcName: 'PC');
    port = await server.start(port: 0);
    await store.addPhone('p1', 'iPhone');
    pc = PairedPc(
      pcId: identity.pcId,
      pcName: 'PC',
      certSha256: identity.certSha256,
      token: identity.addPhone('p1', 'iPhone'),
    );
    client = PcClient(
      pc: pc,
      host: '127.0.0.1',
      port: port,
      silenceLimit: const Duration(seconds: 3),
    );
    record = PhoneRecord.open('${temp.path}/record.db');
  });

  tearDown(() async {
    client.close();
    await server.stop();
    store.close();
    record.close();
    await temp.delete(recursive: true);
  });

  List<File> exported() {
    final folder = Directory('${temp.path}/phone/exported');
    return folder.existsSync() ? folder.listSync().cast() : [];
  }

  Future<BackupResult> backUp({
    void Function(int done, int total)? onProgress,
    void Function(int sent, int size)? onSending,
  }) async {
    photos.calls.clear();
    try {
      return await Backup(photos, client, record).run(
        onProgress: (done, total) {
          expect(exported(), isEmpty);
          onProgress?.call(done, total);
        },
        onSending: onSending,
      );
    } finally {
      expect(exported(), isEmpty);
    }
  }

  void expectResult(
    BackupResult result, {
    int saved = 0,
    int alreadyThere = 0,
    Map<String, SkipReason> skipped = const {},
  }) {
    expect(
      (result.saved, result.alreadyThere),
      (saved, alreadyThere),
      reason: 'saved photos and photos already there',
    );
    expect({for (final s in result.skipped) s.id: s.reason}, skipped);
  }

  Map<String, String> onPc() => {
    for (final file in root.listSync(recursive: true).whereType<File>())
      if (!file.path.contains('/.optimg/'))
        file.path.substring(root.path.length + 1): file.readAsStringSync(),
  };

  Iterable<String> sent() =>
      photos.calls.where((call) => call.startsWith('save'));

  List<String> hashesOf(String id) => [
    for (final content in photos.item(id).files.values)
      '${sha256.convert(utf8.encode(content))}',
  ];

  test('tells how much of each file was sent', () async {
    photos
      ..put('a', {_photo: 'A' * 300000})
      ..put('b', {_photo: 'B'});
    final sending = <(int, int)>[];
    await backUp(onSending: (sent, size) => sending.add((sent, size)));
    final first = [
      for (final (sent, size) in sending)
        if (size == 300000) sent,
    ];
    expect(first.length, greaterThan(2));
    expect(first, [...first]..sort());
    expect(first.last, 300000);
    expect(sending.last, (1, 1));
  });

  test(
    'saves everything the first time and exports nothing the second time',
    () async {
      photos
        ..put('a', {_photo: 'A'})
        ..put('b', {_photo: 'B'});
      expectResult(await backUp(), saved: 2);
      expect(onPc(), {
        'iPhone/2026/12/a photo': 'A',
        'iPhone/2026/12/b photo': 'B',
      });
      expect(record.backedUp().keys, unorderedEquals(['a', 'b']));

      expectResult(await backUp());
      expect(photos.calls, ['requestFullAccess', 'lastAdded', 'check', 'list']);
    },
  );

  test('does not start without access to all photos', () async {
    photos
      ..put('a', {_photo: 'A'})
      ..fullAccess = false;
    await expectLater(backUp(), throwsA(isA<PhotoAccessMissing>()));
    expect(photos.calls, ['requestFullAccess']);
    expect(onPc(), isEmpty);
    expect(record.stateOf('a'), isNull);
  });

  test(
    'finishes one photo before exporting the next, in the order of the list',
    () async {
      photos
        ..put('b', {_photo: 'B', _video: 'BV'})
        ..put('a', {_photo: 'A'});
      await backUp();
      expect(photos.calls, [
        'requestFullAccess',
        'lastAdded',
        'list',
        'files b',
        'export b photo',
        'export b video',
        'check',
        'save b photo',
        'save b video',
        'files a',
        'export a photo',
        'check',
        'save a photo',
      ]);
    },
  );

  test('the total in the progress is the number of photos to examine and never changes', () async {
    photos.put('old', {_photo: 'old'});
    await backUp();
    photos
      ..put('a', {_photo: 'A'})
      ..put('b', {_photo: 'B'})
      ..put('c', {_photo: 'old'})
      ..failures['files b'] = PhotoUnavailable();
    final progress = <(int, int)>[];
    final result = await backUp(
      onProgress: (done, total) => progress.add((done, total)),
    );
    expectResult(
      result,
      saved: 1,
      alreadyThere: 1,
      skipped: {'b': SkipReason.unavailable},
    );
    expect(progress, [(0, 3), (1, 3), (2, 3), (3, 3)]);
  });

  test(
    'an edited Live Photo is backedUp only after all four files are stored',
    () async {
      photos.put('a', {
        _photo: 'A',
        _video: 'AV',
        _editedPhoto: 'AE',
        _editedVideo: 'AEV',
      });
      store.onSave = (info) {
        if (info.name == 'a photo edited.mov')
          throw Exception('only one file fails');
      };
      expectResult(await backUp(), skipped: {'a': SkipReason.pcError});
      expect(onPc(), hasLength(3));
      expect(record.stateOf('a'), isNull);

      store.onSave = null;
      expectResult(await backUp(), saved: 1);
      expect(sent(), ['save a photo edited.mov']);
      expect(onPc().values, unorderedEquals(['A', 'AV', 'AE', 'AEV']));
      final (:hashes, :bytes) = record.backedUp()['a']!;
      expect(hashes, hashesOf('a'));
      expect(bytes, 8);
    },
  );

  test('saves both the original and the edited version of a video', () async {
    photos
      ..put('a', {_video: 'A'}, isVideo: true)
      ..put('b', {_video: 'B', _editedVideo: 'BE'}, isVideo: true);
    expectResult(await backUp(), saved: 2);
    expect(onPc().values, unorderedEquals(['A', 'B', 'BE']));
    expect(record.backedUp().keys, unorderedEquals(['a', 'b']));
  });

  test('sends files with the same content only once', () async {
    photos.put('a', {_photo: 'A', _editedPhoto: 'A'});
    expectResult(await backUp(), saved: 1);
    expect(sent(), ['save a photo']);
    expect(record.stateOf('a'), PhotoState.backedUp);
  });

  test(
    'does not resend files the PC has, even if the record on the phone is lost',
    () async {
      photos
        ..put('a', {_photo: 'A', _video: 'AV'})
        ..put('b', {_photo: 'B'});
      await backUp();
      record
        ..forgetAll(['a'])
        ..forgetAll(['b']);
      expectResult(await backUp(), alreadyThere: 2);
      expect(sent(), isEmpty);
      expect(record.backedUp().keys, unorderedEquals(['a', 'b']));
    },
  );

  test(
    'the year and month folders follow the local time of the phone',
    () async {
      photos
        ..put('a', {_photo: 'A'}, takenAt: DateTime(2026, 1, 1, 0, 30))
        ..put('b', {_photo: 'B'}, takenAt: DateTime(2026, 1, 31, 23, 30));
      await backUp();
      expect(onPc(), {
        'iPhone/2026/01/a photo': 'A',
        'iPhone/2026/01/b photo': 'B',
      });
    },
  );

  group('names of edited files', () {
    test('show which original they belong to, even with several edited photos in a month', () async {
      photos
        ..put('a', {_photo: 'A', _editedPhoto: 'AE'})
        ..put('b', {
          _photo: 'B',
          _video: 'BV',
          _editedPhoto: 'BE',
          _editedVideo: 'BEV',
        })
        ..put('c', {_video: 'C', _editedVideo: 'CE'}, isVideo: true)
        ..names.addAll({
          'a photo': 'IMG_0001.HEIC',
          'b photo': 'IMG_0002.HEIC',
          'b video': 'IMG_0002.MOV',
          'c video': 'IMG_0003.MOV',
        });
      expectResult(await backUp(), saved: 3);
      expect(onPc(), {
        'iPhone/2026/12/IMG_0001.HEIC': 'A',
        'iPhone/2026/12/IMG_0001 edited.heic': 'AE',
        'iPhone/2026/12/IMG_0002.HEIC': 'B',
        'iPhone/2026/12/IMG_0002.MOV': 'BV',
        'iPhone/2026/12/IMG_0002 edited.heic': 'BE',
        'iPhone/2026/12/IMG_0002 edited.mov': 'BEV',
        'iPhone/2026/12/IMG_0003.MOV': 'C',
        'iPhone/2026/12/IMG_0003 edited.mov': 'CE',
      });
    });

    for (final (original, edited) in [
      ('IMG_0001', 'IMG_0001 edited.heic'),
      ('12.24 Zoë 写真.HEIC', '12.24 Zoë 写真 edited.heic'),
    ]) {
      test('$original becomes $edited', () async {
        photos
          ..put('a', {_photo: 'A', _editedPhoto: 'AE'})
          ..names['a photo'] = original;
        await backUp();
        expect(onPc(), {
          'iPhone/2026/12/$original': 'A',
          'iPhone/2026/12/$edited': 'AE',
        });
      });
    }

    test('does not resend photos backed up under the earlier name', () async {
      photos
        ..put('a', {_photo: 'A', _editedPhoto: 'AE'})
        ..names['a photo'] = 'IMG_0001.HEIC';
      for (final (content, name) in [
        ('A', 'IMG_0001.HEIC'),
        ('AE', 'FullSizeRender.heic'),
      ]) {
        final bytes = utf8.encode(content);
        await client.send(
          FileInfo(
            sha256: '${sha256.convert(bytes)}',
            name: name,
            size: bytes.length,
            takenAt: photos.photo('a').takenAt,
          ),
          () => Stream.value(bytes),
        );
      }
      final before = onPc();
      expect(before, hasLength(2));
      expectResult(await backUp(), alreadyThere: 1);
      expect(sent(), isEmpty);
      expect(onPc(), before);
      expect(record.backedUp().keys, ['a']);
    });
  });

  test(
    'examines a photo again next time if it changed during the backup',
    () async {
      photos.put('a', {_photo: 'A'});
      store.onSave = (_) => photos.change('a', {_editedPhoto: 'AE'});
      await backUp();
      store.onSave = null;
      expect(record.isCurrent(photos.photo('a')), isFalse);
      expectResult(await backUp(), saved: 1);
      expect(onPc().values, unorderedEquals(['A', 'AE']));
      expect(record.isCurrent(photos.photo('a')), isTrue);
    },
  );

  group('smaller copies', () {
    Future<void> registerCopy(String id) => client.registerCopies(hashesOf(id));

    test('are not saved as originals', () async {
      photos.put('a', {_photo: 'small'});
      await registerCopy('a');
      expectResult(await backUp(), alreadyThere: 1);
      expect(onPc(), isEmpty);
      expect(record.stateOf('a'), PhotoState.optimized);
      expect(record.hashesOf('a'), isEmpty);
    });

    test(
      'an edited one has only its edited file saved and stays optimized',
      () async {
        photos.put('a', {_photo: 'small'});
        await registerCopy('a');
        await backUp();
        photos.change('a', {_editedPhoto: 'edited'});
        expectResult(await backUp(), saved: 1);
        expect(onPc().values, ['edited']);
        expect(record.stateOf('a'), PhotoState.optimized);
        expect(record.hashesOf('a'), isEmpty);
        expect(record.isCurrent(photos.photo('a')), isTrue);
      },
    );

    test(
      'a photo kept as is stays optimized if only its time changes',
      () async {
        photos.put('a', {_photo: 'A'});
        await backUp();
        record.setOptimized(photos.photo('a'));
        photos.change('a');
        expectResult(await backUp(), alreadyThere: 1);
        expect(record.stateOf('a'), PhotoState.optimized);
        expect(record.isCurrent(photos.photo('a')), isTrue);
      },
    );

    test('an optimized photo with unknown files stays optimized and remembers them if the PC has them all', () async {
      photos.put('a', {_photo: 'A'});
      await backUp();
      record.setOptimized(photos.photo('a'), files: const []);
      photos.change('a');
      expectResult(await backUp(), alreadyThere: 1);
      expect(record.stateOf('a'), PhotoState.optimized);
      expect(record.hashesOf('a'), hashesOf('a'));
    });

    test(
      'a photo kept as is becomes backedUp again when it is edited',
      () async {
        photos.put('a', {_photo: 'A'});
        await backUp();
        record.setOptimized(photos.photo('a'));
        photos.change('a', {_editedPhoto: 'AE'});
        expectResult(await backUp(), saved: 1);
        expect(record.stateOf('a'), PhotoState.backedUp);
        expect(record.hashesOf('a'), hashesOf('a'));
      },
    );
  });

  group('originals waiting for deletion', () {
    setUp(() async {
      photos
        ..put('a', {_photo: 'A'})
        ..put('a2', {_photo: 'small'});
      await client.registerCopies(hashesOf('a2'));
      await backUp();
      record.setCopied({'a': photos.photo('a2')});
    });

    test('keep waiting if they have not changed', () async {
      expectResult(await backUp());
      expect(record.copied(), {'a': 'a2'});
    });

    for (final (name, files, saved) in [
      ('when edited, the edited file is saved', {_editedPhoto: 'AE'}, 1),
      ('when only the modification time changes', <PhotoFileKind, String>{}, 0),
    ]) {
      test(
        '$name, the record stays, and it becomes backedUp once forgotten',
        () async {
          final hashes = record.hashesOf('a');
          photos.change('a', files);
          expectResult(await backUp(), saved: saved, alreadyThere: 1 - saved);
          expect(onPc().values, unorderedEquals(['A', ...files.values]));
          expect(record.copied(), {'a': 'a2'});
          expect(record.hashesOf('a'), hashes);
          expect(record.isCurrent(photos.photo('a')), isFalse);

          record.forgetAll(['a']);
          expectResult(await backUp(), alreadyThere: 1);
          expect(sent(), isEmpty);
          expect(record.stateOf('a'), PhotoState.backedUp);
          expect(record.hashesOf('a'), hashesOf('a'));
        },
      );
    }
  });

  group('the record of a copy stays while its original waits for deletion', () {
    setUp(() async {
      photos
        ..put('a', {_photo: 'A'})
        ..put('k', {_photo: 'K'});
      await backUp();
      photos
        ..put('a2', {_photo: 'small'})
        ..put('k2', {_photo: 'K'});
      await client.registerCopies(hashesOf('a2'));
      record.setCopied(
        {'a': photos.photo('a2'), 'k': photos.photo('k2')},
        unchanged: {'k'},
      );
    });

    void expectKept(PhonePhoto a2, PhonePhoto k2) {
      expect(record.copied(), {'a': 'a2', 'k': 'k2'});
      for (final copy in [a2, k2]) {
        expect(record.isCurrent(copy), isTrue);
        expect(record.stateOf(copy.id), PhotoState.optimized);
      }
      expect(record.hashesOf('a2'), isEmpty);
      expect(record.hashesOf('k2'), [hashesOf('k').first]);
    }

    test('when edited, only the edited file is saved, and recorded once the pair is gone', () async {
      final a2 = photos.photo('a2'), k2 = photos.photo('k2');
      photos
        ..change('a2', {_editedPhoto: 'AE'})
        ..change('k2', {_editedPhoto: 'KE'});
      expectResult(await backUp(), saved: 2);
      expect(onPc().values, unorderedEquals(['A', 'K', 'AE', 'KE']));
      expectKept(a2, k2);
      expectResult(await backUp(), alreadyThere: 2);
      expectKept(a2, k2);

      record
        ..forgetAll(['a'])
        ..forgetAll(['k']);
      await photos.delete(['a', 'k']);
      expectResult(await backUp(), alreadyThere: 2);
      expect(sent(), isEmpty);
      expect(record.isCurrent(photos.photo('a2')), isTrue);
      expect(record.isCurrent(photos.photo('k2')), isTrue);
      expect(record.stateOf('a2'), PhotoState.optimized);
      expect(record.hashesOf('k2'), hashesOf('k2'));
      expectResult(await backUp());
    });

    test(
      'sends a file missing on the PC from the copy that was added unchanged',
      () async {
        File('${root.path}/iPhone/2026/12/k photo').deleteSync();
        expectResult(await backUp(), saved: 1);
        expect(onPc().values, unorderedEquals(['A', 'K']));
        expectKept(photos.photo('a2'), photos.photo('k2'));
      },
    );
  });

  group('skips only one photo', () {
    setUp(() {
      photos
        ..put('a', {_photo: 'A', _editedPhoto: 'AE'})
        ..put('b', {_photo: 'B'});
    });

    Future<Object?> expectSkipped(SkipReason reason) async {
      final result = await backUp();
      expectResult(result, saved: 1, skipped: {'a': reason});
      expect(record.stateOf('a'), isNull);
      expect(record.stateOf('b'), PhotoState.backedUp);
      return result.skipped.single.error;
    }

    final status500 = isA<UnexpectedStatus>().having(
      (e) => e.statusCode,
      'statusCode',
      500,
    );

    for (final (name, error, reason) in [
      (
        'photo not downloaded from iCloud',
        PhotoUnavailable(),
        SkipReason.unavailable,
      ),
      (
        'photo not exported because the phone is full',
        PlatformException(code: 'NSCocoaErrorDomain 640'),
        SkipReason.phoneFull,
      ),
      (
        'photo not readable for an unknown reason',
        PlatformException(code: 'PHPhotosErrorDomain -1'),
        SkipReason.unreadable,
      ),
    ]) {
      test(name, () async {
        photos.failures['export a editedPhoto'] = error;
        expect(await expectSkipped(reason), same(error));
        expect(onPc().values, ['B']);
      });
    }

    test('photo whose temporary file disappeared before sending', () async {
      store.onCheck = () {
        store.onCheck = null;
        exported().first.deleteSync();
      };
      expect(
        await expectSkipped(SkipReason.unreadable),
        isA<FileSystemException>(),
      );
    });

    test('photo whose content still differs after sending it again', () async {
      store.onCheck = () {
        store.onCheck = null;
        for (final file in exported()) {
          file.writeAsStringSync('?' * file.lengthSync());
        }
      };
      expect(
        await expectSkipped(SkipReason.contentMismatch),
        isA<HashMismatch>(),
      );
      expect(sent(), ['save a photo', 'save a photo', 'save b photo']);
      expect(onPc().values, ['B']);
    });

    test('photo that causes an unknown error on the PC while saving', () async {
      store.onSave = (info) {
        if (info.name == 'a photo edited.heic') throw Exception();
      };
      expect(await expectSkipped(SkipReason.pcError), status500);
    });

    test(
      'photo that causes an unknown error on the PC while checking',
      () async {
        store.onCheck = () {
          store.onCheck = null;
          throw Exception();
        };
        expect(await expectSkipped(SkipReason.pcError), status500);
      },
    );

    test('photo with a file of unknown status on the PC', () async {
      client.close();
      client = _NoStatus(
        hashesOf('a').last,
        pc: pc,
        host: '127.0.0.1',
        port: port,
      );
      await expectSkipped(SkipReason.pcError);
    });

    test('photo without any file to read', () async {
      photos.item('a').files.clear();
      await expectSkipped(SkipReason.unreadable);
    });
  });

  test('is not skipped if sending it again works', () async {
    photos.put('a', {_photo: 'A'});
    store.onSave = (_) {
      store.onSave = null;
      throw HashMismatch();
    };
    expectResult(await backUp(), saved: 1);
    expect(sent(), hasLength(2));
  });

  group('photos with files missing on the PC', () {
    setUp(() async {
      photos
        ..put('a', {_photo: 'A', _video: 'AV'})
        ..put('b', {_photo: 'B'})
        ..put('kept', {_photo: 'K'})
        ..put('waiting', {_photo: 'W'})
        ..put('movie', {_video: 'M'}, isVideo: true);
      await backUp();
      photos
        ..put('copy', {_photo: 'small'})
        ..put('movie2', {_video: 'M'}, isVideo: true);
      await client.registerCopies(hashesOf('copy'));
      record
        ..setOptimized(photos.photo('kept'))
        ..setCopied(
          {'waiting': photos.photo('copy'), 'movie': photos.photo('movie2')},
          unchanged: {'movie'},
        )
        ..forgetAll(['movie']);
      await photos.delete(['movie']);
    });

    void expectOthersKept() {
      for (final id in ['kept', 'movie2', 'copy']) {
        expect(record.stateOf(id), PhotoState.optimized);
        expect(record.isCurrent(photos.photo(id)), isTrue);
      }
      expect(record.hashesOf('kept'), hashesOf('kept'));
      expect(record.hashesOf('movie2'), hashesOf('movie2'));
      expect(record.hashesOf('copy'), isEmpty);
      expect(record.copied(), {'waiting': 'copy'});
    }

    test(
      'a new storage folder gets every photo that is not a smaller copy',
      () async {
        store.real.close();
        root = Directory('${temp.path}/new');
        store.real = await PhotoStore.create(root);
        await store.addPhone('p1', 'iPhone');
        expectResult(await backUp(), saved: 4);
        expect(onPc().values, unorderedEquals(['A', 'AV', 'B', 'K', 'M']));
        expect(record.backedUp().keys, unorderedEquals(['a', 'b']));
        expectOthersKept();

        expectResult(await backUp());
        expect(photos.calls, [
          'requestFullAccess',
          'lastAdded',
          'check',
          'list',
        ]);
      },
    );

    test('after deleting one file, only that photo is examined and only that file sent', () async {
      File('${root.path}/iPhone/2026/12/a video').deleteSync();
      expectResult(await backUp(), saved: 1);
      expect(photos.calls, [
        'requestFullAccess',
        'lastAdded',
        'check',
        'list',
        'files a',
        'export a photo',
        'export a video',
        'check',
        'save a video',
      ]);
      expect(record.backedUp().keys, unorderedEquals(['a', 'b']));
      expectOthersKept();
    });

    test('no record is deleted if the PC cannot be asked', () async {
      File('${root.path}/iPhone/2026/12/a video').deleteSync();
      File('${root.path}/iPhone/2026/12/kept photo').deleteSync();
      await server.stop();
      await expectLater(backUp(), throwsA(isA<PcUnreachable>()));
      expect(record.backedUp().keys, unorderedEquals(['a', 'b']));
      expectOthersKept();
    });
  });

  group('when the PC answers with unknown errors', () {
    setUp(() {
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        photos.put(id, {_photo: id});
      }
    });

    test('stops at the third in a row, not counting photos unreadable on the phone', () async {
      photos.failures['files b'] = PhotoUnavailable();
      store.onSave = (_) => throw Exception();
      await expectLater(backUp(), throwsA(isA<UnexpectedStatus>()));
      expect(photos.calls, contains('files d'));
      expect(photos.calls, isNot(contains('files e')));
    });

    test('starts counting again after a photo that worked', () async {
      store.onSave = (info) {
        if (info.name != 'c photo') throw Exception();
      };
      expectResult(
        await backUp(),
        saved: 1,
        skipped: {
          for (final id in ['a', 'b', 'd', 'e']) id: SkipReason.pcError,
        },
      );
    });
  });

  group('stops and reports', () {
    setUp(() {
      photos
        ..put('a', {_photo: 'A'})
        ..put('b', {_photo: 'B', _video: 'BV'})
        ..put('c', {_photo: 'C'});
    });

    Future<void> expectStop<T>(FutureOr<void> Function() breakIt) async {
      photos.beforeFiles = (id) => id == 'b' ? breakIt() : null;
      await expectLater(backUp(), throwsA(isA<T>()));
      expect(photos.calls, isNot(contains('files c')));
    }

    void expectOnlyFirstDone() {
      expect(record.stateOf('a'), PhotoState.backedUp);
      expect(record.stateOf('b'), isNull);
    }

    test('the disk of the PC is full', () async {
      await expectStop<DiskFull>(() {
        store.onSave = (info) {
          if (info.name == 'b video') throw DiskFull();
        };
      });
      expectOnlyFirstDone();

      store.onSave = null;
      photos.beforeFiles = null;
      expectResult(await backUp(), saved: 2);
      expect(photos.calls, isNot(contains('files a')));
    });

    test('the PC is off', () async {
      await expectStop<PcUnreachable>(server.stop);
      expectOnlyFirstDone();
    });

    test('the storage folder on the PC is missing', () async {
      await expectStop<PcStoreMissing>(
        () => root.rename('${temp.path}/unplugged'),
      );
      expectOnlyFirstDone();
    });

    test('the PC does not know this phone', () async {
      await expectStop<PcNotTrusted>(() {
        identity.addPhone('p1', 'iPhone');
      });
      expectOnlyFirstDone();
    });

    test('the record on the phone cannot be written', () async {
      await expectStop<SqliteException>(() {
        sqlite3.open('${temp.path}/record.db')
          ..execute('''
            CREATE TRIGGER fail BEFORE INSERT ON photo
            BEGIN SELECT RAISE(ABORT, 'fail'); END
          ''')
          ..close();
      });
      expectOnlyFirstDone();
    });
  });
}

class _Photos extends FakePhotos {
  _Photos(super.folder);

  FutureOr<void> Function(String id)? beforeFiles;

  @override
  Future<List<PhotoFile>> files(String id) async {
    await beforeFiles?.call(id);
    return super.files(id);
  }
}

class _NoStatus extends PcClient {
  _NoStatus(
    this._hash, {
    required super.pc,
    required super.host,
    required super.port,
  });

  final String _hash;

  @override
  Future<Map<String, FileStatus>> check(List<String> hashes) async =>
      (await super.check(hashes))..remove(_hash);
}

class _Store implements PhotoStore {
  _Store(this.real, this._calls);

  PhotoStore real;
  final List<String> _calls;
  void Function()? onCheck;
  void Function(FileInfo info)? onSave;

  @override
  Future<void> addPhone(String phoneId, String phoneName) =>
      real.addPhone(phoneId, phoneName);

  @override
  Future<Map<String, FileStatus>> check(
    String phoneId,
    List<String> hashes,
  ) async {
    _calls.add('check');
    onCheck?.call();
    return real.check(phoneId, hashes);
  }

  @override
  Future<void> save(
    String phoneId,
    FileInfo info,
    Stream<List<int>> body,
  ) async {
    _calls.add('save ${info.name}');
    onSave?.call(info);
    return real.save(phoneId, info, body);
  }

  @override
  Future<Map<String, bool>> verify(String phoneId, List<String> hashes) =>
      real.verify(phoneId, hashes);

  @override
  Future<void> registerCopies(String phoneId, List<String> hashes) =>
      real.registerCopies(phoneId, hashes);

  @override
  Future<bool> canWrite() => real.canWrite();

  @override
  void close() => real.close();
}

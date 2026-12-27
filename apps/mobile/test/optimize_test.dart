import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:optimg_mobile/backup.dart';
import 'package:optimg_mobile/optimize.dart';
import 'package:optimg_mobile/phone_record.dart';
import 'package:optimg_mobile/photos.dart';

import 'fakes.dart';

const _photo = PhotoFileKind.photo;
const _video = PhotoFileKind.video;
const _editedPhoto = PhotoFileKind.editedPhoto;
const _gb = 1000000000;

const _seeds = int.fromEnvironment('SEEDS', defaultValue: 40);

String _hashOf(String content) => '${sha256.convert(utf8.encode(content))}';

void main() {
  late Directory shared;
  late ServerIdentity identity;

  late Directory temp, root;
  late PhotoStore store;
  late PhotoServer server;
  late _Pc pc;
  late FakePhotos photos;
  late PhoneRecord record;

  setUpAll(() async {
    shared = await Directory.systemTemp.createTemp('optimg_identity_');
    identity = await ServerIdentity.load(shared);
  });

  tearDownAll(() => shared.delete(recursive: true));

  Future<void> open() async {
    temp = await Directory.systemTemp.createTemp('optimg_optimize_');
    root = Directory('${temp.path}/pc');
    photos = FakePhotos(Directory('${temp.path}/phone'));
    store = await PhotoStore.create(root);
    server = PhotoServer(store: store, identity: identity, pcName: 'PC');
    final port = await server.start(port: 0);
    await store.addPhone('p1', 'iPhone');
    pc = _Pc(
      photos.calls,
      pc: PairedPc(
        pcId: identity.pcId,
        pcName: 'PC',
        certSha256: identity.certSha256,
        token: identity.addPhone('p1', 'iPhone'),
      ),
      host: '127.0.0.1',
      port: port,
    );
    record = PhoneRecord.open('${temp.path}/record.db');
  }

  Future<void> close() async {
    pc.close();
    await server.stop();
    store.close();
    record.close();
    await temp.delete(recursive: true);
  }

  setUp(open);
  tearDown(close);

  final asked = <String>[];
  final progress = <(OptimizeStep, int, int)>[];

  Future<OptimizeResult> optimize({
    LiveVideo liveVideo = LiveVideo.shrink,
    bool start = true,
    bool partial = true,
    bool withoutVideos = true,
    int? batchSize,
  }) {
    asked.clear();
    progress.clear();
    photos.calls.clear();
    final optimize = batchSize == null
        ? Optimize(photos, pc, record)
        : Optimize(photos, pc, record, batchSize: batchSize);
    return optimize.run(
      liveVideo: liveVideo,
      confirmStart: (count) async {
        asked.add('start ${count.photos} ${count.videos} ${count.bursts}');
        return start;
      },
      confirmPartial: (ready, total) async {
        asked.add('partial $ready $total');
        return partial;
      },
      confirmWithoutVideos: (videos) async {
        asked.add('videos $videos');
        return withoutVideos;
      },
      onProgress: (step, done, total) => progress.add((step, done, total)),
    );
  }

  Future<BackupResult> backUp() => Backup(photos, pc, record).run();

  Future<OptimizeCount> count() => Optimize(photos, pc, record).count();

  void expectReplaced(
    OptimizeResult result, {
    int count = 0,
    int keptAsIs = 0,
    int notVerified = 0,
    int failed = 0,
  }) {
    expect(result, isA<Replaced>());
    result as Replaced;
    expect(
      (result.count, result.keptAsIs, result.notVerified, result.failed),
      (count, keptAsIs, notVerified, failed),
      reason:
          '(deleted originals, kept as is, not confirmed on the PC, failed)',
    );
  }

  Iterable<String> callsTo(String name) =>
      photos.calls.where((call) => call.split(' ').first == name);

  List<String> order() => [for (final item in photos.items) item.origin];

  List<String> ids() => [for (final item in photos.items) item.photo.id];

  FakeItem copyOf(String origin) =>
      photos.items.lastWhere((item) => item.origin == origin);

  List<File> onPc() => [
    for (final file in root.listSync(recursive: true).whereType<File>())
      if (!file.path.contains('/.optimg/')) file,
  ];

  File fileOnPc(String content) =>
      onPc().firstWhere((file) => file.readAsStringSync() == content);

  void corrupt(File file) => file.writeAsStringSync('?' * file.lengthSync());

  void putPhotos(List<String> names, {Set<String> kept = const {}}) {
    for (final name in names) {
      photos.put(name, {_photo: name.toUpperCase()});
    }
    photos.unshrinkable.addAll(kept);
  }

  void putVideo(String name) =>
      photos.put(name, {_video: name.toUpperCase()}, isVideo: true);

  Future<void> expectNothingLeft() async {
    final before = onPc().length;
    final result = await backUp();
    expect((result.saved, result.skipped.length), (0, 0));
    expect(onPc(), hasLength(before));
    final left = await count();
    expect((left.photos, left.videos), (0, 0));
    expect(record.copied(), isEmpty);
  }

  group('settle', () {
    Future<void> dieInAdd({int? batchSize}) async {
      final died = photos.dying = Completer();
      await Future.any([optimize(batchSize: batchSize), died.future]);
      expect(died.isCompleted, isTrue);
    }

    test('is false and reads nothing without access to all photos', () async {
      photos.fullAccess = false;
      expect(await settle(photos, record), isFalse);
      expect(photos.calls, ['requestFullAccess']);
    });

    test('links new items to their originals if the app was closed while adding, and has the next backup examine them', () async {
      putPhotos(['a', 'k'], kept: {'k'});
      await backUp();
      await dieInAdd();
      expect(record.copied(), isEmpty);

      photos.calls.clear();
      expect(await settle(photos, record), isTrue);
      expect(photos.calls, ['requestFullAccess', 'lastAdded', 'list']);
      final a = copyOf('a').photo, k = copyOf('k').photo;
      expect(record.copied(), {'a': a.id, 'k': k.id});
      expect(record.isCurrent(a), isFalse);
      expect(record.isCurrent(k), isFalse);

      expect((await backUp()).alreadyThere, 2);
      expect(record.isCurrent(a), isFalse);
      expectReplaced(await optimize(), count: 2);
      expect((await backUp()).alreadyThere, 2);
      expect(record.isCurrent(a), isTrue);
      expect(record.stateOf(a.id), PhotoState.optimized);
      expect(record.hashesOf(k.id), [_hashOf('K')]);
    });

    test(
      'also backs up a new item the user edited while the app was closed',
      () async {
        putPhotos(['a']);
        await backUp();
        await dieInAdd();
        photos.change(copyOf('a').photo.id, {_editedPhoto: 'edited'});
        await settle(photos, record);
        expect((await backUp()).saved, 1);
        expect(fileOnPc('edited').existsSync(), isTrue);
      },
    );

    test('does not try again to delete an original the user restored from Recently Deleted', () async {
      putPhotos(['a']);
      await backUp();
      expectReplaced(await optimize(), count: 1);
      photos.items.add(photos.deleted.single);
      await backUp();
      expect(await settle(photos, record), isTrue);
      expect(record.copied(), isEmpty);
      expect(record.stateOf('a'), PhotoState.backedUp);
      expect(record.isCurrent(photos.items.first.photo), isTrue);
    });

    test('does not add an item twice if it stops right after adding and a backup follows', () async {
      putPhotos(['a', 'k', 'b'], kept: {'k'});
      await backUp();
      var added = false;
      photos.onCall = (call) {
        if (call == 'list' && added) throw StateError('stopped');
        if (call.startsWith('add')) added = true;
      };
      await expectLater(optimize(), throwsStateError);
      photos.onCall = null;
      await backUp();
      expect(record.copied().keys, unorderedEquals(['a', 'k', 'b']));
      expectReplaced(await optimize(), count: 3);
      expect(order(), ['a', 'k', 'b']);
      await backUp();
      await expectNothingLeft();
    });

    test('does not delete a copy edited after a stop right after adding, even once it is backed up', () async {
      putPhotos(['a', 'b']);
      await backUp();
      var added = false;
      photos.onCall = (call) {
        if (call == 'list' && added) throw StateError('stopped');
        if (call.startsWith('add')) added = true;
      };
      await expectLater(optimize(), throwsStateError);
      photos
        ..onCall = null
        ..change(copyOf('a').photo.id, {_editedPhoto: 'AE'});
      corrupt(fileOnPc('A'));
      await backUp();
      expectReplaced(await optimize(), count: 1, notVerified: 1);
      expect(callsTo('delete'), ['delete b']);
    });

    Future<String> editedCopyAndRestoredOriginal() async {
      putPhotos(['z', 'a'], kept: {'a'});
      await backUp();
      expectReplaced(await optimize(), count: 2, keptAsIs: 1);
      final copy = copyOf('a').photo.id;
      photos.change(copy, {_editedPhoto: 'AE'});
      await backUp();
      photos.items.add(
        photos.deleted.singleWhere((item) => item.photo.id == 'a'),
      );
      await backUp();
      return copy;
    }

    test('does not link an edited copy to a restored original again, even if the PC lost its file', () async {
      final copy = await editedCopyAndRestoredOriginal();
      fileOnPc('AE').deleteSync();
      photos.failures['files $copy'] = PhotoUnavailable();
      expect((await backUp()).skipped, hasLength(1));
      await backUp();
      expect(record.copied(), isEmpty);
      expect(await optimize(start: false), isA<Cancelled>());

      photos.failures.clear();
      expect((await backUp()).saved, 1);
      expect(await count(), (photos: 2, videos: 0, bursts: 0));
    });

    test(
      'does not link a copy again that [optimg] could not confirm on the PC',
      () async {
        await editedCopyAndRestoredOriginal();
        corrupt(fileOnPc('AE'));
        photos.failures['makeCopy a'] = PhotoUnavailable();
        expectReplaced(await optimize(), notVerified: 1, failed: 1);
        expect(await settle(photos, record), isTrue);
        expect(record.copied(), isEmpty);
        expect((await backUp()).saved, 1);
      },
    );

    test('does not link a new item that is not in the list', () async {
      putPhotos(['a']);
      await backUp();
      await dieInAdd();
      photos.onCall = (call) {
        if (call == 'list') photos.items.removeLast();
      };
      await settle(photos, record);
      expect(record.copied(), isEmpty);
      expect(record.stateOf('a'), PhotoState.backedUp);
    });

    test('run calls it first too, so no item is added twice', () async {
      putPhotos(['a', 'b', 'c']);
      await backUp();
      await dieInAdd(batchSize: 2);
      expectReplaced(await optimize(), count: 2);
      expect(callsTo('add'), isEmpty);
      expect(order(), ['c', 'a', 'b']);
      expectReplaced(await optimize(), count: 1);
      expect(order(), ['a', 'b', 'c']);
    });
  });

  test('does nothing without access to all photos', () async {
    putPhotos(['a']);
    await backUp();
    photos.fullAccess = false;
    expect(await optimize(), isA<NoAccess>());
    expect(photos.calls, ['requestFullAccess']);
    expect(asked, isEmpty);
  });

  group('targets', () {
    test('are photos and videos unchanged since the backup, with bursts counted separately', () async {
      putPhotos(['a', 'changed']);
      putVideo('v');
      photos
        ..put('b1', {_photo: 'B1'}, burstId: 'burst')
        ..put('b2', {_photo: 'B2'}, burstId: 'burst');
      await backUp();
      photos.change('changed');
      putPhotos(['new']);
      expect(await count(), (photos: 1, videos: 1, bursts: 2));

      expectReplaced(await optimize(), count: 2, keptAsIs: 1);
      expect(asked, ['start 1 1 2']);
      expect(callsTo('makeCopy'), ['makeCopy a']);
      expect(callsTo('add'), ['add a,v']);
      expect(callsTo('delete'), ['delete a,v']);
      expect(ids().take(4), ['changed', 'b1', 'b2', 'new']);
    });

    test('no smaller copy is made if the start is declined', () async {
      putPhotos(['a', 'b']);
      putVideo('v');
      await backUp();
      expect(await optimize(start: false), isA<Cancelled>());
      expect(asked, ['start 2 1 0']);
      expect(callsTo('verify'), isEmpty);
      expect(callsTo('makeCopy'), isEmpty);
      expect(await count(), (photos: 2, videos: 1, bursts: 0));
    });

    test(
      'ends without asking if there is nothing to do, even without space',
      () async {
        photos
          ..put('b1', {_photo: 'B1'}, burstId: 'burst')
          ..free = 0;
        await backUp();
        expectReplaced(await optimize());
        expect(asked, isEmpty);
        expect(photos.calls, isNot(contains(startsWith('delete'))));
      },
    );
  });

  test('verifies and shrinks each item, then registers, adds, checks and deletes all at once', () async {
    putPhotos(['a', 'b']);
    putVideo('v');
    await backUp();
    expectReplaced(await optimize(), count: 3, keptAsIs: 1);
    expect(
      photos.calls.where((c) => c != 'list' && c != 'freeBytes'),
      [
        'requestFullAccess',
        'lastAdded',
        'verify A',
        'makeCopy a',
        'verify B',
        'makeCopy b',
        'verify V',
        'registerCopies',
        'add a,b,v',
        'check',
        'delete a,b,v',
        'existing a,b,v',
        'discardCopies',
      ].map(
        (c) => switch (c) {
          'verify A' => 'verify ${_hashOf('A')}',
          'verify B' => 'verify ${_hashOf('B')}',
          'verify V' => 'verify ${_hashOf('V')}',
          _ => c,
        },
      ),
    );
    final check = photos.calls.indexOf('check');
    expect(photos.calls[check - 1], 'list');
    expect(photos.calls[check + 1], 'list');
    expect(progress, [
      (OptimizeStep.making, 0, 3),
      (OptimizeStep.making, 1, 3),
      (OptimizeStep.making, 2, 3),
      (OptimizeStep.making, 3, 3),
      (OptimizeStep.adding, 3, 3),
    ]);
    await expectNothingLeft();
  });

  test(
    '1,200 photos are added in three batches of up to 500 and deleted at once',
    () async {
      final names = [for (var i = 0; i < 1200; i++) 'p$i'];
      putPhotos(names);
      await backUp();
      expectReplaced(await optimize(), count: 1200);
      expect(callsTo('add').map((call) => call.split(',').length), [
        500,
        500,
        200,
      ]);
      expect(callsTo('delete'), hasLength(1));
      expect(
        photos.calls.lastIndexWhere((call) => call.startsWith('add')),
        lessThan(photos.calls.indexWhere((call) => call.startsWith('delete'))),
      );
      expect(progress.where((p) => p.$1 == OptimizeStep.adding), [
        (OptimizeStep.adding, 500, 1200),
        (OptimizeStep.adding, 1000, 1200),
        (OptimizeStep.adding, 1200, 1200),
      ]);
      expect(order(), names);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  group('order', () {
    test('stays the same with videos and photos that do not shrink, and nothing before the first shrunk photo is touched', () async {
      putPhotos(['k1'], kept: {'k1', 'k2'});
      putVideo('v1');
      putPhotos(['a', 'k2']);
      putVideo('v2');
      putPhotos(['b']);
      final before = order();
      await backUp();
      expectReplaced(await optimize(), count: 4, keptAsIs: 4);
      expect(callsTo('add'), ['add a,k2,v2,b']);
      expect(order(), before);
      expect(ids().take(2), ['k1', 'v1']);
      expect(record.hashesOf(copyOf('v2').photo.id), [_hashOf('V2')]);
      expect(record.hashesOf(copyOf('a').photo.id), isEmpty);
      await expectNothingLeft();
    });

    test('nothing is added or deleted if no photo gets smaller', () async {
      putPhotos(['k1', 'k2'], kept: {'k1', 'k2'});
      putVideo('v');
      await backUp();
      expectReplaced(await optimize(), keptAsIs: 3);
      expect(callsTo('add'), isEmpty);
      expect(callsTo('delete'), isEmpty);
      expect(ids(), ['k1', 'k2', 'v']);
      await expectNothingLeft();
    });

    test('an earlier item that changes during the check is not recorded but left to the next backup', () async {
      putPhotos(['k', 'a'], kept: {'k'});
      await backUp();
      photos.onCall = (call) {
        if (call == 'makeCopy a') photos.change('k', {_editedPhoto: 'KE'});
      };
      expectReplaced(await optimize(), count: 1);
      expect(record.stateOf('k'), PhotoState.backedUp);
      expect(record.isCurrent(photos.photo('k')), isFalse);
      photos.onCall = null;
      expect((await backUp()).saved, 1);
    });

    test(
      'stays the same if it stops while adding and finishes in a second run',
      () async {
        putPhotos(['k0', 'a', 'b', 'k1', 'c', 'k2'], kept: {'k0', 'k1', 'k2'});
        putVideo('v');
        final before = order();
        await backUp();
        photos.onCall = (call) {
          if (call == 'add k1,c') {
            throw PlatformException(code: 'PHPhotosErrorDomain 3305');
          }
        };
        await expectLater(
          optimize(batchSize: 2),
          throwsA(isA<PlatformException>()),
        );
        photos.onCall = null;

        expectReplaced(await optimize(batchSize: 2), count: 2);
        expect(asked, isEmpty);
        expect(order(), ['k0', 'k1', 'c', 'k2', 'v', 'a', 'b']);
        await backUp();
        expectReplaced(await optimize(batchSize: 2), count: 4, keptAsIs: 3);
        expect(callsTo('add'), ['add k1,c', 'add k2,v']);
        expect(order(), before);
        await expectNothingLeft();
      },
    );

    test('photos taken in the meantime stay at the end', () async {
      putPhotos(['a', 'b']);
      await backUp();
      photos.onCall = (call) {
        if (call == 'makeCopy b') putPhotos(['new'], kept: {'new'});
      };
      await optimize();
      photos.onCall = null;
      expect(order(), ['new', 'a', 'b']);
      await backUp();
      expectReplaced(await optimize(), count: 1, keptAsIs: 1);
      expect(order(), ['a', 'b', 'new']);
    });
  });

  group('items not confirmed on the PC', () {
    for (final (name, breakIt) in [
      ('damaged', corrupt),
      ('missing', (File file) => file.deleteSync()),
    ]) {
      test(
        'a $name item is left alone and backed up again next time',
        () async {
          putPhotos(['a']);
          photos.put('b', {_photo: 'B', _editedPhoto: 'BE'});
          putVideo('v');
          await backUp();
          breakIt(fileOnPc('BE'));
          breakIt(fileOnPc('V'));
          expectReplaced(await optimize(), count: 1, notVerified: 2);
          expect(callsTo('makeCopy'), ['makeCopy a']);
          expect(callsTo('add'), ['add a']);
          expect(callsTo('delete'), ['delete a']);
          expect(record.isCurrent(photos.photo('b')), isFalse);
          expect(record.isCurrent(photos.photo('v')), isFalse);

          final result = await backUp();
          expect(result.saved, 2);
          expect(fileOnPc('BE').existsSync(), isTrue);
          expect(await count(), (photos: 1, videos: 1, bursts: 0));
        },
      );
    }

    test('an item without recorded files is not deleted', () async {
      putPhotos(['a']);
      record.setBackedUp(photos.photo('a'), const []);
      expectReplaced(await optimize(), notVerified: 1);
      expect(callsTo('add'), isEmpty);
      expect(ids(), ['a']);
    });

    test('only that item is left out if the PC answers one item with an unknown error', () async {
      putPhotos(['a', 'b', 'c', 'd', 'e']);
      await backUp();
      final broken = {for (final id in 'ABDE'.split('')) _hashOf(id)};
      pc.onCall = (call, hashes) {
        if (call == 'verify' && broken.contains(hashes.first)) {
          throw UnexpectedStatus(500);
        }
      };
      expectReplaced(await optimize(), count: 1, failed: 4);
      expect(callsTo('add'), ['add c']);
      expect(record.stateOf('a'), PhotoState.backedUp);
    });

    test('stops at three in a row', () async {
      putPhotos(['a', 'b', 'c', 'd']);
      await backUp();
      pc.onCall = (call, _) {
        if (call == 'verify') throw UnexpectedStatus(500);
      };
      await expectLater(optimize(), throwsA(isA<UnexpectedStatus>()));
      expect(callsTo('verify'), hasLength(3));
      expect(callsTo('add'), isEmpty);
    });
  });

  group('stops and deletes nothing if the PC disconnects', () {
    for (final (step, error, matcher) in [
      ('verify', PcUnreachable(), isA<PcUnreachable>()),
      ('verify', PcStoreMissing(), isA<PcStoreMissing>()),
      ('registerCopies', PcUnreachable(), isA<PcUnreachable>()),
      ('registerCopies', UnexpectedStatus(500), isA<UnexpectedStatus>()),
      ('registerCopies', DiskFull(), isA<DiskFull>()),
      ('check', PcUnreachable(), isA<PcUnreachable>()),
      ('check', UnexpectedStatus(500), isA<UnexpectedStatus>()),
      ('check', PcNotTrusted(), isA<PcNotTrusted>()),
    ]) {
      test('${error.runtimeType} during $step', () async {
        putPhotos(['k', 'a', 'b'], kept: {'k'});
        await backUp();
        pc.onCall = (call, _) => call == step ? throw error : null;
        await expectLater(optimize(), throwsA(matcher));
        expect(callsTo('add'), hasLength(step == 'check' ? 1 : 0));
        expect(callsTo('delete'), isEmpty);
        expect(callsTo('discardCopies'), isEmpty);
        expect(record.copied().keys, step == 'check' ? ['a', 'b'] : isEmpty);

        pc.onCall = null;
        expectReplaced(
          await optimize(),
          count: 2,
          keptAsIs: step == 'check' ? 0 : 1,
        );
        expect(asked, step == 'check' ? isEmpty : ['start 3 0 0']);
        expect(order(), ['k', 'a', 'b']);
        await expectNothingLeft();
      });
    }

    test('the storage folder disappears right before the deletion', () async {
      putPhotos(['a']);
      await backUp();
      pc.onCall = (call, _) {
        if (call == 'check') root.renameSync('${temp.path}/unplugged');
      };
      await expectLater(optimize(), throwsA(isA<PcStoreMissing>()));
      expect(callsTo('delete'), isEmpty);
      expect(ids(), hasLength(2));
    });
  });

  group('Live Photo', () {
    for (final (choice, videoOnPhone) in [
      (LiveVideo.shrink, 'small a video'),
      (LiveVideo.drop, null),
      (LiveVideo.keep, 'AV'),
    ]) {
      test(
        'the original is deleted and not backed up again with the video choice ${choice.name}',
        () async {
          photos.put('a', {_photo: 'A', _video: 'AV'});
          await backUp();
          expectReplaced(await optimize(liveVideo: choice), count: 1);
          final copy = photos.items.single;
          expect(copy.files[_photo], 'small a');
          expect(copy.files[_video], videoOnPhone);
          final status = await pc.check([
            _hashOf('small a'),
            _hashOf('AV'),
            _hashOf('small a video'),
          ]);
          expect(status.values, [
            FileStatus.optimizedCopy,
            FileStatus.stored,
            choice == LiveVideo.shrink
                ? FileStatus.optimizedCopy
                : FileStatus.missing,
          ]);
          await expectNothingLeft();

          photos.change(copy.photo.id);
          await expectNothingLeft();
        },
      );
    }
  });

  group('photos that could not be shrunk', () {
    for (final (name, error) in [
      ('changed in the meantime', PhotoUnavailable()),
      ('unknown error', PlatformException(code: 'NSOSStatusErrorDomain -50')),
    ]) {
      test('are left alone and counted: $name', () async {
        putPhotos(['a', 'b', 'c']);
        await backUp();
        photos.failures['makeCopy b'] = error;
        expectReplaced(await optimize(), count: 2, failed: 1);
        expect(asked, ['start 3 0 0']);
        expect(callsTo('add'), ['add a,c']);
        expect(ids().first, 'b');
        expect(record.stateOf('b'), PhotoState.backedUp);
      });
    }
  });

  test(
    'a smaller copy equal to an original the PC lost is not registered either',
    () async {
      putPhotos(['a']);
      photos.put('v', {_video: 'small a'}, isVideo: true);
      await backUp();
      fileOnPc('small a').deleteSync();
      photos.failures['files v'] = PhotoUnavailable();
      await backUp();
      var registered = <String>['?'];
      pc.onCall = (call, hashes) {
        if (call == 'registerCopies') registered = hashes;
      };
      await optimize();
      expect(registered, isEmpty);
    },
  );

  group('items that could not be added', () {
    test('the batch is halved and added again, leaving out only items that fail alone', () async {
      putPhotos(['a', 'b', 'c', 'd', 'e'], kept: {'d'});
      await backUp();
      photos.rejected.add('c');
      expectReplaced(await optimize(), count: 4, keptAsIs: 1, failed: 1);
      expect(callsTo('add'), [
        'add a,b,c,d,e',
        'add a,b',
        'add c,d,e',
        'add c',
        'add d,e',
      ]);
      expect(order(), ['c', 'a', 'b', 'd', 'e']);
      expect(record.stateOf('c'), PhotoState.backedUp);
      expect(await count(), (photos: 1, videos: 0, bursts: 0));
    });

    test(
      'the first half is recorded even if it stops while adding the halves',
      () async {
        putPhotos(['a', 'b', 'c', 'd']);
        await backUp();
        photos.rejected.add('d');
        photos.failures['add c,d'] = PlatformException(
          code: 'PHPhotosErrorDomain 3305',
        );
        await expectLater(optimize(), throwsA(isA<PlatformException>()));
        expect(record.copied().keys, ['a', 'b']);
      },
    );

    for (final code in [
      'PHPhotosErrorDomain 3305',
      'NSCocoaErrorDomain 640',
      'NSPOSIXErrorDomain 28',
      'PHPhotosErrorDomain 3311',
    ]) {
      test(
        '$code stops without halving, and what was added waits for deletion',
        () async {
          putPhotos(['a', 'b', 'c', 'd']);
          await backUp();
          photos.failures['add c,d'] = PlatformException(code: code);
          await expectLater(
            optimize(batchSize: 2),
            throwsA(
              isA<PlatformException>().having((e) => e.code, 'code', code),
            ),
          );
          expect(callsTo('add'), ['add a,b', 'add c,d']);
          expect(callsTo('delete'), isEmpty);
          expect(callsTo('discardCopies'), isEmpty);
          expect(record.copied().keys, ['a', 'b']);
        },
      );
    }

    test(
      'an item changed right before adding is left alone and counted',
      () async {
        putPhotos(['a', 'b', 'k'], kept: {'k'});
        await backUp();
        photos.onCall = (call) {
          if (call.startsWith('add')) {
            photos
              ..change('b')
              ..change('k');
          }
        };
        expectReplaced(await optimize(), count: 1, failed: 2);
        expect(callsTo('delete'), ['delete a']);
        expect(record.stateOf('k'), PhotoState.backedUp);
        expect(order(), ['b', 'k', 'a']);
      },
    );

    for (final (name, refuse) in [
      ('iOS cannot add it again', () => photos.notAddable),
      ('iOS refuses it even alone', () => photos.rejected),
    ]) {
      test(
        'an item with nothing to shrink stays in place and is done: $name',
        () async {
          putPhotos(['a']);
          putVideo('x');
          putPhotos(['b']);
          await backUp();
          refuse().add('x');
          expectReplaced(await optimize(), count: 2, keptAsIs: 1);
          expect(record.stateOf('x'), PhotoState.optimized);
          expect(record.hashesOf('x'), [_hashOf('X')]);
          expect(order(), ['x', 'a', 'b']);
          await expectNothingLeft();

          putVideo('v');
          await backUp();
          expectReplaced(await optimize(), keptAsIs: 1);
          expect(callsTo('add'), isEmpty);
        },
      );
    }

    test('if everything is refused nothing is done, and the next run finishes in order', () async {
      putPhotos(['a', 'k', 'b'], kept: {'k'});
      await backUp();
      photos.rejected.addAll(['a', 'k', 'b']);
      expectReplaced(await optimize(), failed: 3);
      expect(record.stateOf('k'), PhotoState.backedUp);
      photos.rejected.clear();
      expectReplaced(await optimize(), count: 3, keptAsIs: 1);
      expect(order(), ['a', 'k', 'b']);
      await expectNothingLeft();
    });

    test('the next run finishes in order even if everything is refused from the middle on', () async {
      putPhotos(['a', 'k', 'b'], kept: {'k'});
      await backUp();
      photos.rejected.addAll(['k', 'b']);
      expectReplaced(await optimize(), count: 1, failed: 2);
      photos.rejected.clear();
      expectReplaced(await optimize(), count: 2, keptAsIs: 1);
      expect(order(), ['a', 'k', 'b']);
      await expectNothingLeft();
    });

    test('a last item refused every time moves nothing else and is done once a new photo follows', () async {
      putPhotos(['a']);
      putVideo('x');
      await backUp();
      photos.rejected.add('x');
      expectReplaced(await optimize(), count: 1, failed: 1);
      final left = ids();
      for (var i = 0; i < 3; i++) {
        await backUp();
        expectReplaced(await optimize(), failed: 1);
        expect(callsTo('add'), ['add x']);
        expect(callsTo('delete'), isEmpty);
        expect(ids(), left);
      }

      putPhotos(['new']);
      await backUp();
      expectReplaced(await optimize(), count: 1, keptAsIs: 1);
      expect(order(), ['x', 'a', 'new']);
      await expectNothingLeft();
    });

    test('a refused item is not done if what was added after it is not in the list', () async {
      putPhotos(['a']);
      putVideo('x');
      putPhotos(['b']);
      await backUp();
      photos.rejected.add('x');
      photos.onCall = (call) {
        if (call == 'list' && callsTo('add').lastOrNull == 'add b') {
          photos.items.removeWhere((item) => item.copyOf == 'b');
        }
      };
      expectReplaced(await optimize(), count: 1, failed: 2);
      expect(record.stateOf('x'), PhotoState.backedUp);
    });

    test('an item refused alone is not recorded as done if it changed in the meantime', () async {
      putPhotos(['a']);
      putVideo('x');
      putPhotos(['b']);
      await backUp();
      photos.rejected.add('x');
      photos.onCall = (call) {
        if (call == 'add x') photos.change('x');
      };
      expectReplaced(await optimize(), count: 2, failed: 1);
      expect(record.stateOf('x'), PhotoState.backedUp);
    });

    test(
      'the original is not deleted if the new item is not in the list',
      () async {
        putPhotos(['a', 'b']);
        await backUp();
        var added = false;
        photos.onCall = (call) {
          if (call.startsWith('add')) added = true;
          if (call == 'list' && added) {
            added = false;
            photos.items.removeLast();
          }
        };
        expectReplaced(await optimize(), count: 1, failed: 1);
        expect(callsTo('delete'), ['delete a']);
        expect(record.stateOf('b'), PhotoState.backedUp);
      },
    );
  });

  group('space on the phone', () {
    test('discards prepared copies and measures again if less than 1 GB is free at the start', () async {
      putPhotos(['a', 'b']);
      await backUp();
      pc.onCall = (call, _) {
        if (call == 'registerCopies') throw PcUnreachable();
      };
      await expectLater(optimize(), throwsA(isA<PcUnreachable>()));
      pc.onCall = null;

      photos.free = _gb + 7;
      expectReplaced(await optimize(), count: 2);
      expect(
        photos.calls.where((c) => c == 'freeBytes' || c == 'discardCopies'),
        containsAllInOrder(['freeBytes', 'discardCopies', 'freeBytes']),
      );
    });

    test('does not start if that is still too little', () async {
      putPhotos(['a']);
      await backUp();
      photos.free = _gb - 1;
      expect(await optimize(), isA<LowSpace>());
      expect(callsTo('discardCopies'), hasLength(1));
      expect(asked, isEmpty);
      expect(await count(), (photos: 1, videos: 0, bursts: 0));
    });

    test('replaces only what is ready if space runs short, and the rest follows in the same order next time', () async {
      putPhotos(['k', 'a'], kept: {'k'});
      putVideo('v');
      putPhotos(['b', 'c', 'd']);
      final before = order();
      await backUp();
      photos.onCall = (call) {
        if (call == 'makeCopy b') photos.free = _gb;
      };
      expectReplaced(await optimize(), count: 2, keptAsIs: 2);
      expect(asked, ['start 5 1 0', 'partial 3 5', 'videos 1']);
      expect(callsTo('makeCopy'), hasLength(3));
      expect(order(), ['k', 'v', 'c', 'd', 'a', 'b']);
      expect(await count(), (photos: 2, videos: 0, bursts: 0));

      photos
        ..onCall = null
        ..free = 2 * _gb;
      expectReplaced(await optimize(), count: 2);
      expect(order().where((id) => id != 'v'), before.where((id) => id != 'v'));
      await expectNothingLeft();
    });

    test(
      'also asks about what is ready if making a copy fails for lack of space',
      () async {
        putPhotos(['a', 'x', 'b']);
        putVideo('v');
        putPhotos(['c', 'd']);
        await backUp();
        photos.failures['makeCopy x'] = PhotoUnavailable();
        photos.failures['makeCopy c'] = PlatformException(
          code: 'NSPOSIXErrorDomain 28',
        );
        expectReplaced(await optimize(), count: 3, keptAsIs: 1, failed: 1);
        expect(asked, ['start 5 1 0', 'partial 2 5']);
        expect(callsTo('add'), ['add a,b,v']);
        expect(callsTo('verify'), hasLength(5));
        expect(record.stateOf('c'), PhotoState.backedUp);
        expect(record.stateOf('d'), PhotoState.backedUp);
      },
    );

    test(
      'discards the copies and gives up if replacing only some is declined',
      () async {
        putPhotos(['a', 'b']);
        await backUp();
        photos.failures['makeCopy b'] = PlatformException(
          code: 'NSCocoaErrorDomain 640',
        );
        expect(await optimize(partial: false), isA<Cancelled>());
        expect(asked, ['start 2 0 0', 'partial 1 2']);
        expect(photos.calls.last, 'discardCopies');
        expect(callsTo('registerCopies'), isEmpty);
        expect(ids(), ['a', 'b']);
      },
    );

    test('does not ask if nothing is ready', () async {
      putVideo('v');
      putPhotos(['a']);
      await backUp();
      photos.failures['makeCopy a'] = PlatformException(
        code: 'PHPhotosErrorDomain 3305',
      );
      expect(await optimize(), isA<LowSpace>());
      expect(asked, ['start 1 1 0']);
      expect(photos.calls.last, 'discardCopies');
      expect(callsTo('add'), isEmpty);
    });

    test('1 GB must be left after the photos to add unchanged', () async {
      putPhotos(['front', 'a', 'kept', 'last'], kept: {'front', 'kept'});
      await backUp();
      photos.free = _gb + 7 + 4;
      expectReplaced(await optimize(), count: 3, keptAsIs: 2);
      expect(asked, ['start 4 0 0']);
    });

    test(
      'leaves out photos from the first one that is a single byte too large',
      () async {
        putPhotos(['front', 'a', 'kept', 'last'], kept: {'front', 'kept'});
        await backUp();
        photos.free = _gb + 7 + 4 - 1;
        expectReplaced(await optimize(), count: 1, keptAsIs: 1);
        expect(asked, ['start 4 0 0', 'partial 2 4']);
        expect(callsTo('add'), ['add a']);
        expect(record.stateOf('kept'), PhotoState.backedUp);
      },
    );

    group('with the videos added again', () {
      setUp(() async {
        putVideo('front');
        putPhotos(['a', 'k'], kept: {'k'});
        putVideo('v1');
        putPhotos(['b']);
        putVideo('v2');
        await backUp();
        photos.free = _gb + 14 + 1 + 4;
      });

      test('does not ask if 1 GB is left', () async {
        final before = order();
        expectReplaced(await optimize(), count: 5, keptAsIs: 4);
        expect(asked, ['start 3 3 0']);
        expect(order(), before);
      });

      test(
        'asks if less is left, and never moves the videos left in place',
        () async {
          photos.free--;
          expectReplaced(await optimize(), count: 3, keptAsIs: 4);
          expect(asked, ['start 3 3 0', 'videos 2']);
          expect(callsTo('add'), ['add a,k,b']);
          expect(order(), ['front', 'v1', 'v2', 'a', 'k', 'b']);
          await expectNothingLeft();

          photos.free = 2 * _gb;
          putPhotos(['next']);
          await backUp();
          expectReplaced(await optimize(), count: 1);
          expect(ids().take(3), ['front', 'v1', 'v2']);
        },
      );

      test('discards the copies and gives up if replacing only the photos is declined', () async {
        photos.free--;
        expect(await optimize(withoutVideos: false), isA<Cancelled>());
        expect(photos.calls.last, 'discardCopies');
        expect(callsTo('add'), isEmpty);
        expect(await count(), (photos: 3, videos: 3, bursts: 0));
      });
    });
  });

  group('deletion', () {
    test(
      'keeps both if refused, and the next run only deletes, without asking',
      () async {
        putPhotos(['a', 'k', 'b'], kept: {'k'});
        await backUp();
        photos.refusesDeletion = true;
        expect(
          await optimize(),
          isA<DeletionPending>().having((r) => r.count, 'count', 3),
        );
        expect(callsTo('discardCopies'), isEmpty);
        expect(order(), ['a', 'k', 'b', 'a', 'k', 'b']);
        expect(Optimize(photos, pc, record).pendingDeletion, 3);

        photos.refusesDeletion = false;
        putPhotos(['new']);
        await backUp();
        photos.free = 0;
        expectReplaced(await optimize(), count: 3);
        expect(asked, isEmpty);
        expect(photos.calls.where((c) => c != 'list'), [
          'requestFullAccess',
          'lastAdded',
          for (final content in ['A', 'K', 'B']) 'verify ${_hashOf(content)}',
          'check',
          'delete a,k,b',
          'existing a,k,b',
        ]);
        expect(progress, [
          (OptimizeStep.checking, 0, 3),
          (OptimizeStep.checking, 1, 3),
          (OptimizeStep.checking, 2, 3),
          (OptimizeStep.checking, 3, 3),
        ]);
        expect(Optimize(photos, pc, record).pendingDeletion, 0);
        expect(order(), ['a', 'k', 'b', 'new']);
        expect(await count(), (photos: 1, videos: 0, bursts: 0));
      },
    );

    test('also reports the items left out if refused', () async {
      putPhotos(['a', 'k', 'lost', 'x'], kept: {'k'});
      await backUp();
      fileOnPc('LOST').deleteSync();
      photos
        ..rejected.add('x')
        ..refusesDeletion = true;
      expect(
        await optimize(),
        isA<DeletionPending>()
            .having((r) => r.count, 'count', 2)
            .having((r) => r.keptAsIs, 'keptAsIs', 1)
            .having((r) => r.notVerified, 'notVerified', 1)
            .having((r) => r.failed, 'failed', 1),
      );
    });

    test(
      'counts an item added unchanged whose original stays only once',
      () async {
        putPhotos(['a', 'k', 'k2'], kept: {'k', 'k2'});
        await backUp();
        pc.onCall = (call, _) {
          if (call == 'check') fileOnPc('K').deleteSync();
        };
        expectReplaced(await optimize(), count: 2, keptAsIs: 1, notVerified: 1);
      },
    );

    test(
      'discards the copies after only deleting if no target is left',
      () async {
        putPhotos(['a']);
        await backUp();
        photos.refusesDeletion = true;
        await optimize();
        photos.refusesDeletion = false;
        expectReplaced(await optimize(), count: 1);
        expect(photos.calls.last, 'discardCopies');
        await expectNothingLeft();
      },
    );

    test(
      'an original still there after a reported deletion can be deleted again',
      () async {
        putPhotos(['a', 'b']);
        await backUp();
        FakeItem? kept;
        photos.onCall = (call) {
          if (call.startsWith('delete')) kept = photos.item('a');
          if (call.startsWith('existing')) photos.items.add(kept!);
        };
        expectReplaced(await optimize(), count: 1);
        expect(record.copied().keys, ['a']);
      },
    );

    Future<String> waiting() async {
      putPhotos(['a', 'b']);
      await backUp();
      photos.refusesDeletion = true;
      await optimize();
      photos.refusesDeletion = false;
      return copyOf('a').photo.id;
    }

    test('keeps a changed original and deletes the copy', () async {
      final copy = await waiting();
      photos.change('a', {_editedPhoto: 'AE'});
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('delete'), ['delete b,$copy']);
      expect(order(), ['a', 'b']);
      expect(record.copied(), isEmpty);
      expect((await backUp()).saved, 1);
      expect(await count(), (photos: 1, videos: 0, bursts: 0));
    });

    test('does not forget the pair of a copy that was not deleted', () async {
      final copy = await waiting();
      photos.change('a', {_editedPhoto: 'AE'});
      final kept = photos.items.singleWhere((item) => item.photo.id == copy);
      photos.onCall = (call) {
        if (call.startsWith('existing')) photos.items.add(kept);
      };
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(record.copied(), {'a': copy});
    });

    test('does not delete an original that verify rejects, even if check says it is stored', () async {
      final copy = await waiting();
      pc.mismatched.add(_hashOf('A'));
      expectReplaced(await optimize(), count: 1, notVerified: 1);
      expect(callsTo('delete'), ['delete b,$copy']);
    });

    test('does not link a deleted copy to its original again if the user restores it', () async {
      final copy = await waiting();
      photos.change('a', {_editedPhoto: 'AE'});
      await optimize();
      await backUp();
      photos.items.add(
        photos.deleted.singleWhere((item) => item.photo.id == copy),
      );
      expect(await settle(photos, record), isTrue);
      expect(record.copied(), isEmpty);
      expect(await optimize(start: false), isA<Cancelled>());
      expect(ids(), contains('a'));
    });

    test(
      'keeps an original restored during the choice and deletes the copy',
      () async {
        putPhotos(['a']);
        await backUp();
        photos.onCall = (call) {
          if (call.startsWith('existing')) throw StateError('stopped');
        };
        await expectLater(optimize(), throwsStateError);
        photos.onCall = null;
        final copy = copyOf('a').photo.id;
        pc.onCall = (call, _) {
          if (call == 'check') photos.items.add(photos.deleted.single);
        };
        expectReplaced(await optimize(), failed: 1);
        expect(callsTo('delete'), ['delete $copy']);
        expect(ids(), ['a']);
        expect(record.copied(), isEmpty);
      },
    );

    test(
      'keeps an original without files on the PC and deletes the copy',
      () async {
        final copy = await waiting();
        fileOnPc('A').deleteSync();
        expectReplaced(await optimize(), count: 1, notVerified: 1);
        expect(callsTo('delete'), ['delete b,$copy']);
        expect(ids().first, 'a');
        expect((await backUp()).saved, 1);
      },
    );

    test('keeps an original the PC calls a smaller copy', () async {
      putPhotos(['a']);
      await backUp();
      await store.registerCopies('p1', [_hashOf('A')]);
      expectReplaced(await optimize(), notVerified: 1);
      expect(ids(), ['a']);
    });

    test('keeps and resends an original whose file on the PC was damaged while waiting', () async {
      final copy = await waiting();
      corrupt(fileOnPc('A'));
      expectReplaced(await optimize(), count: 1, notVerified: 1);
      expect(callsTo('delete'), ['delete b,$copy']);
      expect(record.copied(), isEmpty);

      expect((await backUp()).saved, 1);
      expect(fileOnPc('A').existsSync(), isTrue);
      expectReplaced(await optimize(), count: 1);
      await expectNothingLeft();
    });

    test('keeps the original and deletes the copy if the PC answers its check with an unknown error', () async {
      final copy = await waiting();
      pc.onCall = (call, hashes) {
        if (call == 'verify' && hashes.contains(_hashOf('A'))) {
          throw UnexpectedStatus(500);
        }
      };
      putPhotos(['new']);
      await backUp();
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('delete'), ['delete b,$copy']);
      expect(record.copied(), isEmpty);

      await backUp();
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('add'), ['add new']);
      expect(order(), ['a', 'b', 'new']);
    });

    test('stops at three in a row and deletes nothing', () async {
      putPhotos(['c']);
      await waiting();
      pc.onCall = (call, _) {
        if (call == 'verify') throw UnexpectedStatus(500);
      };
      await expectLater(optimize(), throwsA(isA<UnexpectedStatus>()));
      expect(callsTo('verify'), hasLength(3));
      expect(callsTo('delete'), isEmpty);
      expect(record.copied(), hasLength(3));
    });

    test(
      'keeps an original that disappears from the PC while others are checked',
      () async {
        final copy = await waiting();
        pc.onCall = (call, hashes) {
          if (call == 'verify' && hashes.contains(_hashOf('B'))) {
            fileOnPc('A').deleteSync();
          }
        };
        expectReplaced(await optimize(), count: 1, notVerified: 1);
        expect(callsTo('delete'), ['delete b,$copy']);
      },
    );

    test('deletes nothing if the PC disconnects during the check', () async {
      await waiting();
      pc.onCall = (call, hashes) {
        if (hashes.contains(_hashOf('B'))) throw PcUnreachable();
      };
      await expectLater(optimize(), throwsA(isA<PcUnreachable>()));
      expect(callsTo('delete'), isEmpty);
      expect(record.copied().keys, ['a', 'b']);
    });

    test('keeps the original if even one of its files is missing', () async {
      photos.put('a', {_photo: 'A', _video: 'AV'});
      await backUp();
      pc.onCall = (call, _) {
        if (call == 'check') fileOnPc('AV').deleteSync();
      };
      expectReplaced(await optimize(), notVerified: 1);
      expect(ids(), ['a']);
    });

    test('keeps both if the original and the copy changed', () async {
      final copy = await waiting();
      photos
        ..change('a')
        ..change(copy);
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('delete'), ['delete b']);
      expect(ids(), contains('a'));
      expect(ids(), contains(copy));
      expect(record.copied(), isEmpty);
    });

    test('also keeps both if the original changes after the changed copy is backed up', () async {
      final copy = await waiting();
      photos.change(copy, {_editedPhoto: 'edited'});
      await backUp();
      photos.change('a');
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('delete'), ['delete b']);
      expect(ids(), containsAll(['a', copy]));
    });

    test('does not delete an original without recorded files, even if it has a copy', () async {
      putPhotos(['a', 'a2']);
      record
        ..setBackedUp(photos.photo('a'), const [])
        ..setCopied({'a': photos.photo('a2')});
      expectReplaced(await optimize(), notVerified: 1);
      expect(callsTo('delete'), ['delete a2']);
      expect(ids(), ['a']);
    });

    test(
      'deletes the original of a changed copy, which is still a copy',
      () async {
        final copy = await waiting();
        photos.change(copy, {_editedPhoto: 'edited'});
        expectReplaced(await optimize(), count: 2);
        expect(ids(), contains(copy));
        expect((await backUp()).saved, 1);
      },
    );

    test(
      'keeps an original without a copy, and it becomes a target again',
      () async {
        final copy = await waiting();
        photos.items.removeWhere((item) => item.photo.id == copy);
        expectReplaced(await optimize(), count: 1, failed: 1);
        expect(callsTo('delete'), ['delete b']);
        expect(record.stateOf('a'), isNull);
        await backUp();
        expect(await count(), (photos: 1, videos: 0, bursts: 0));
      },
    );

    test('forgets an original that is already gone', () async {
      await waiting();
      photos.items.removeWhere((item) => item.photo.id == 'a');
      expectReplaced(await optimize(), count: 1);
      expect(callsTo('delete'), ['delete b']);
      expect(order(), ['a', 'b']);
      await expectNothingLeft();
    });

    test('also keeps an original that changes while the PC is asked', () async {
      final copy = await waiting();
      pc.onCall = (call, hashes) {
        if (hashes.contains(_hashOf('B'))) photos.change('a');
      };
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('delete'), ['delete b,$copy']);
    });

    test('deletes the copy next time if that was refused too', () async {
      final copy = await waiting();
      photos
        ..change('a')
        ..refusesDeletion = true;
      expect(await optimize(), isA<DeletionPending>());
      expect(record.copied().keys, ['a', 'b']);
      photos.refusesDeletion = false;
      expectReplaced(await optimize(), count: 1, failed: 1);
      expect(callsTo('delete'), ['delete b,$copy']);
    });

    test('continues next time if it stops right after the deletion', () async {
      putPhotos(['a', 'b']);
      await backUp();
      photos.onCall = (call) {
        if (call.startsWith('existing')) throw StateError('stopped');
      };
      await expectLater(optimize(), throwsStateError);
      photos.onCall = null;
      expectReplaced(await optimize());
      expect(callsTo('delete'), isEmpty);
      expect(order(), ['a', 'b']);
      await expectNothingLeft();
    });
  });

  group('random', () {
    for (var seed = 0; seed < _seeds; seed++) {
      test('seed $seed', () async {
        final random = Random(seed);
        bool chance(double p) => random.nextDouble() < p;
        T pick<T>(List<T> from) => from[random.nextInt(from.length)];

        final calm = seed.isEven;

        final taken = <String, Map<PhotoFileKind, String>>{};

        final excluded = <String>{};

        final touched = <String>{};

        final unanswered = <String>{};

        final lost = <String>{};

        var listed = (<String>{}, <String>{});

        final refused = <String, int>{};
        int added() => [
          ...photos.items,
          ...photos.deleted,
        ].where((item) => item.copyOf != null).length;
        void excludeRefused() {
          excluded.addAll(refused.keys.where((id) => refused[id]! < added()));
          refused.clear();
        }

        var refusing = false;

        final mayStayTwice = <String>{};

        final onlyOnPc = <String>{};

        final violations = <String>[];
        final log = <String>[];
        var troubled = true, restarted = true;
        String story(String what) => '$what\n${log.join('\n')}';

        void take() {
          String put(
            Map<PhotoFileKind, String> Function(String id) filesOf, {
            bool isVideo = false,
            String? burstId,
          }) {
            final id = 'p${taken.length}';
            taken[id] = filesOf(id);
            if (taken[id]!.values.any(lost.contains)) excluded.add(id);
            photos.put(id, taken[id]!, isVideo: isVideo, burstId: burstId);
            return id;
          }

          Map<PhotoFileKind, String> photo(String id) => {_photo: '$id photo'};
          switch (random.nextInt(11)) {
            case < 4:
              put(photo);
            case < 6:
              photos.unshrinkable.add(put(photo));
            case < 8:
              put((id) => {_video: '$id video'}, isVideo: true);
            case 8:
              put((id) => {...photo(id), _video: '$id video'});
            case 9:
              final burst = 'burst ${taken.length}';
              for (var i = 0; i < 2; i++) {
                excluded.add(put(photo, burstId: burst));
              }
            default:
              if (taken.isEmpty) return;
              final same = pick(taken.keys.toList());
              final id = put(
                (_) => taken[same]!,
                isVideo: !taken[same]!.containsKey(_photo),
              );
              if (photos.unshrinkable.contains(same)) {
                photos.unshrinkable.add(id);
              }
          }
        }

        Iterable<FakeItem> itemsWith(Iterable<String> ids) =>
            photos.items.where((item) => ids.contains(item.photo.id));

        Iterable<FakeItem> itemsFrom(String origin) =>
            photos.items.where((item) => item.origin == origin);

        void excludeContent(bool Function(String content) test) =>
            excluded.addAll([
              for (final item in photos.items)
                if (item.files.values.any(test)) item.origin,
            ]);

        void change() {
          final item = pick(photos.items);
          log.add('changed ${item.photo.id}');
          photos.change(
            item.photo.id,
            chance(0.5)
                ? {_editedPhoto: 'edit ${log.length} ${item.photo.id}'}
                : const {},
          );
          touched.add(item.photo.id);
          excluded.add(item.origin);
          if (itemsWith([?item.copyOf]).isNotEmpty) {
            mayStayTwice.add(item.origin);
          }
        }

        void lose({bool corrupted = false}) {
          final content = pick(pick(photos.items).files.values.toList());
          if (onlyOnPc.contains(content)) return;
          final file = onPc()
              .where((file) => file.readAsStringSync() == content)
              .firstOrNull;
          if (file == null) return;
          log.add('lost on the PC $content $corrupted');
          corrupted ? corrupt(file) : file.deleteSync();
          lost.add(content);
          excludeContent((other) => other == content);
        }

        void removeCopy() {
          final item = pick(photos.items);
          if (itemsWith([?item.copyOf]).isEmpty) return;
          log.add('deleted by the user ${item.photo.id}');
          photos
            ..items.remove(item)
            ..deleted.add(item);
          excluded.add(item.origin);
        }

        void restore() {
          if (photos.deleted.isEmpty) return;
          final item = pick(photos.deleted);
          log.add('restored ${item.photo.id}');
          photos
            ..deleted.remove(item)
            ..items.insert(random.nextInt(photos.items.length + 1), item);
          excluded.add(item.origin);
          mayStayTwice.add(item.origin);
        }

        void expectSafe(List<String> ids) {
          final stored = {for (final file in onPc()) file.readAsStringSync()};
          final staying = [
            for (final item in photos.items)
              if (!ids.contains(item.photo.id)) item,
          ];
          bool isOnPc(FakeItem item) => stored.containsAll(item.files.values);
          for (final item in itemsWith(ids).toList()) {
            final id = item.photo.id;
            final asOriginal =
                isOnPc(item) &&
                staying.any(
                  (copy) =>
                      copy.copyOf == id && mapEquals(copy.madeFrom, item.files),
                );
            final asCopy = staying.any(
              (original) =>
                  original.photo.id == item.copyOf &&
                  (touched.contains(original.photo.id) ||
                      !listed.$1.contains(original.photo.id) ||
                      !isOnPc(original) ||
                      original.files.values.any(
                        (content) => unanswered.contains(_hashOf(content)),
                      )),
            );
            if (asOriginal && !photos.refusesDeletion) {
              onlyOnPc.addAll(item.files.values);
            }
            expect(
              (item.photo.burstId, touched.contains(id), asOriginal || asCopy),
              (null, false, true),
              reason: story('(burst, changed, may be deleted) $id'),
            );
          }
        }

        void expectNothingLost() {
          final stored = {for (final file in onPc()) file.readAsStringSync()};
          expect(
            onlyOnPc.difference(stored),
            isEmpty,
            reason: story('file deleted from the phone but not on the PC'),
          );
          expect(
            order().toSet(),
            taken.keys.toSet(),
            reason: story('missing item'),
          );
          expect(violations, isEmpty, reason: story('add'));
        }

        void disturb(String call) {
          final justAdded = log.isNotEmpty && log.last.startsWith('add ');
          log.add(call);
          final [name, ...rest] = call.split(' ');
          final ids = rest.join(' ').split(',');
          if (name == 'delete') expectSafe(ids);
          if (name == 'add') {
            violations.addAll([
              for (final item in itemsWith(ids))
                if (item.photo.burstId != null) item.photo.id,
            ]);
            touched.removeAll(ids);
          }
          if (!troubled || {'delete', 'files', 'export'}.contains(name)) return;
          if (name == 'existing') {
            if (chance(0.1)) throw _Stopped();
            return;
          }
          if (chance(0.03)) take();
          if (!calm) {
            if (chance(0.04) && !justAdded) change();
            if (chance(0.02)) removeCopy();
            if (chance(0.02)) restore();
          }
          if (name == 'makeCopy') {
            if (!calm && chance(0.05)) {
              excluded.addAll(itemsWith(ids).map((item) => item.origin));
              throw PlatformException(code: 'NSOSStatusErrorDomain -50');
            }
            if (chance(0.03)) {
              throw PlatformException(code: 'NSPOSIXErrorDomain 28');
            }
          } else if (name == 'add') {
            if (chance(0.1)) {
              throw PlatformException(code: 'PHPhotosErrorDomain 3305');
            }
            if (chance(0.03)) refusing = true;
            final refuse = refusing || chance(0.1);
            if (ids.length == 1 &&
                (refuse || photos.rejected.contains(ids.single))) {
              for (final item in itemsWith(ids)) {
                refused[item.origin] = added();
              }
            }
            if (refuse) {
              throw PlatformException(code: 'PHPhotosErrorDomain -1');
            }
          } else if (chance(0.03)) {
            throw _Stopped();
          }
        }

        photos.onCall = (call) {
          disturb(call);
          if (call == 'list') listed = (listed.$2, ids().toSet());
        };

        pc.onCall = (call, hashes) {
          log.add('PC $call');
          if (!troubled) return;
          if (!calm) {
            if (chance(0.05)) lose();
            if (chance(0.03)) change();
          }
          if (!chance(0.04)) return;
          final error = pick<Exception>([
            PcUnreachable(),
            PcStoreMissing(),
            if (!calm || call != 'verify') UnexpectedStatus(500),
          ]);
          if (call == 'verify' && error is UnexpectedStatus) {
            unanswered.addAll(hashes);
            excludeContent((content) => hashes.contains(_hashOf(content)));
          }
          log.add('$error');
          throw error;
        };

        Future<void> step() async {
          unanswered.clear();
          final BackupResult backup;
          final before = record.copied().keys.toSet();
          try {
            if (restarted) await settle(photos, record);
            restarted = false;
            backup = await backUp();
          } finally {
            final linked = record.copied().keys.toSet().difference(before);
            mayStayTwice.addAll(itemsWith(linked).map((item) => item.origin));
          }
          if (backup.skipped.isNotEmpty) return;
          log.add('--- optimg');
          await Future.any<Object?>([
            optimize(
              liveVideo: pick(LiveVideo.values),
              partial: chance(0.8),
              withoutVideos: chance(0.7),
              batchSize: 1 + random.nextInt(4),
            ),
            ?photos.dying?.future.then((_) => restarted = true),
          ]);
        }

        for (var i = 0; i < 6; i++) {
          take();
        }
        for (var round = 0; round < 12; round++) {
          if (chance(0.5)) take();
          if (!calm) {
            if (chance(0.3)) lose(corrupted: chance(0.5));
            if (chance(0.2)) change();
            if (chance(0.2)) restore();
          }
          photos
            ..free = chance(0.3) ? _gb + random.nextInt(60) : 100 * _gb
            ..refusesDeletion = chance(0.3)
            ..dying = chance(0.2) ? Completer() : null;
          photos.rejected.clear();
          photos.notAddable.clear();
          refusing = chance(0.1);
          if (chance(0.2)) {
            photos.rejected.add(pick(photos.items).photo.id);
          }
          if (!calm && chance(0.1)) {
            final item = pick(photos.items);
            photos.notAddable.add(item.photo.id);
            excluded.add(item.origin);
          }
          log.add('=== ${ids()} free ${photos.free - _gb}');
          asked.clear();
          try {
            await step();
          } on _Stopped {
            log.add('stopped');
          } on PcUnreachable {
            log.add('stopped: the PC is off');
          } on PcStoreMissing {
            log.add('stopped: no storage folder');
          } on UnexpectedStatus {
            log.add('stopped: unknown error');
          } on PlatformException catch (e) {
            if (e.code != 'PHPhotosErrorDomain 3305') rethrow;
            log.add('stopped: the phone is full');
          }
          excludeRefused();
          if (asked.any((question) => question.startsWith('videos'))) {
            excluded.addAll([
              for (final item in photos.items)
                if (item.photo.isVideo) item.origin,
            ]);
          }
          expectNothingLost();
        }

        troubled = false;
        photos
          ..free = 100 * _gb
          ..refusesDeletion = false
          ..dying = null;
        photos.rejected.clear();
        photos.notAddable.clear();
        for (var i = 0; ; i++) {
          expect(i, lessThan(8), reason: story('does not end'));
          log.add('=== final runs ${ids()}');
          await step();
          expectNothingLost();
          if (asked.isEmpty && !photos.calls.contains('check')) break;
        }

        expect(
          taken.keys.where((id) => itemsFrom(id).length > 1),
          everyElement(isIn(mayStayTwice.intersection(excluded))),
          reason: story('items present twice'),
        );
        bool isCompared(String id) => !excluded.contains(id);
        final compared = taken.keys.where(isCompared);
        expect(order().where(isCompared), compared, reason: story('order'));
        await expectNothingLeft();
      });
    }
  });
}

class _Stopped implements Exception {}

class _Pc extends PcClient {
  _Pc(
    this._calls, {
    required super.pc,
    required super.host,
    required super.port,
  });

  final List<String> _calls;
  void Function(String call, List<String> hashes)? onCall;

  final mismatched = <String>{};

  @override
  Future<Map<String, FileStatus>> check(List<String> hashes) async {
    _calls.add('check');
    onCall?.call('check', hashes);
    return super.check(hashes);
  }

  @override
  Future<Map<String, bool>> verify(List<String> hashes) async {
    _calls.add('verify ${hashes.join(',')}');
    onCall?.call('verify', hashes);
    return {
      ...await super.verify(hashes),
      for (final hash in hashes)
        if (mismatched.contains(hash)) hash: false,
    };
  }

  @override
  Future<void> registerCopies(List<String> hashes) async {
    _calls.add('registerCopies');
    onCall?.call('registerCopies', hashes);
    return super.registerCopies(hashes);
  }
}

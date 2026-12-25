import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:optimg_mobile/photos.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('optimg/photos');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final photos = ChannelPhotos();
  late List<MethodCall> calls;

  void answer(Object? Function(MethodCall) reply) {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply(call);
    });
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  const modifiedAt = 1798073855380054;
  const photoMap = {
    'id': 'A/L0/001',
    'modifiedAt': modifiedAt,
    'takenAt': 1580000000000000,
    'isVideo': false,
    'burstId': 'burst',
  };
  const copyMap = {
    'photoId': 'A/L0/001',
    'path': '/copies/a/photo.HEIC',
    'sha256': 'aa',
    'videoPath': '/copies/a/video.MOV',
    'videoSha256': 'bb',
    'photoModifiedAt': modifiedAt,
  };

  test('times go back to the phone exactly as they came', () async {
    answer((call) => call.method == 'list' ? [photoMap] : copyMap);
    final photo = (await photos.list()).single;
    expect(photo.id, 'A/L0/001');
    expect(photo.isVideo, isFalse);
    expect(photo.burstId, 'burst');
    expect(photo.modifiedAt.microsecondsSinceEpoch, modifiedAt);
    expect(
      photo.takenAt,
      DateTime.fromMicrosecondsSinceEpoch(1580000000000000),
    );

    final copy = await photos.makeCopy(photo, LiveVideo.drop);
    expect(copy!.photoModifiedAt, photo.modifiedAt);
    expect(calls.last.arguments, {'photo': photoMap, 'liveVideo': 'drop'});

    answer((_) => {'A/L0/001': 'B/L0/001'});
    final added = await photos.add([photo], {photo.id: copy});
    expect(added, {'A/L0/001': 'B/L0/001'});
    expect(calls.single.arguments, {
      'photos': [photoMap],
      'copies': {'A/L0/001': copyMap},
    });
  });

  test('is null if there is nothing to shrink', () async {
    answer((call) => call.method == 'list' ? [photoMap] : null);
    final photo = (await photos.list()).single;
    expect(await photos.makeCopy(photo, LiveVideo.shrink), isNull);
  });

  test('file kinds and exported files', () async {
    answer(
      (call) => call.method == 'files'
          ? [
              {'kind': 'photo', 'name': 'IMG_1.HEIC'},
              {'kind': 'editedVideo', 'name': 'FullSizeRender.mov'},
            ]
          : {'path': '/tmp/x', 'sha256': 'cc', 'size': 5000000000},
    );
    final files = await photos.files('A/L0/001');
    expect(files.map((f) => f.kind), [
      PhotoFileKind.photo,
      PhotoFileKind.editedVideo,
    ]);
    expect(files.first.name, 'IMG_1.HEIC');
    final file = await photos.export('A/L0/001', files.last.kind);
    expect((file.path, file.sha256, file.size), ('/tmp/x', 'cc', 5000000000));
    expect(calls.last.arguments, {'id': 'A/L0/001', 'kind': 'editedVideo'});
  });

  test('the other calls', () async {
    answer(
      (call) => switch (call.method) {
        'existing' => ['a'],
        'freeBytes' => 7,
        'lastAdded' => {'a': 'b'},
        'discardCopies' => null,
        _ => false,
      },
    );
    expect(await photos.requestFullAccess(), isFalse);
    expect(await photos.existing({'a', 'b'}), {'a'});
    expect(calls.last.arguments, ['a', 'b']);
    expect(await photos.delete(['a']), isFalse);
    expect(calls.last.arguments, ['a']);
    expect(await photos.freeBytes(), 7);
    expect(await photos.lastAdded(), {'a': 'b'});
    await photos.discardCopies();
    expect(calls.last.method, 'discardCopies');
  });

  test('only an unavailable photo is PhotoUnavailable, other errors arrive as they are', () async {
    answer((_) => throw PlatformException(code: 'PhotoUnavailable'));
    await expectLater(
      photos.export('a', PhotoFileKind.photo),
      throwsA(isA<PhotoUnavailable>()),
    );
    answer((_) => throw PlatformException(code: 'PHPhotosErrorDomain -1'));
    await expectLater(
      photos.delete(['a']),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'PHPhotosErrorDomain -1',
        ),
      ),
    );
  });
}

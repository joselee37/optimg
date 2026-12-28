import 'dart:async';
import 'dart:io';

import 'package:file/memory.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:optimg_core/optimg_core.dart';
import 'package:optimg_mobile/main.dart';
import 'package:optimg_mobile/messages.dart';
import 'package:optimg_mobile/optimize.dart';
import 'package:optimg_mobile/pc_connection.dart';
import 'package:optimg_mobile/phone.dart';
import 'package:optimg_mobile/phone_record.dart';
import 'package:optimg_mobile/photos.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;

import 'fakes.dart';

const _photo = PhotoFileKind.photo;
const _video = PhotoFileKind.video;
const _gb = 1000000000;

const _confirmation = 'confirmation';
const _checkingLast = 'Checking the last run…';
const _again = 'There are more photos to optimize. Tap optimg again.';
const _unreachable =
    "Can't find the PC. Open optimg there, use the same Wi-Fi, and allow "
    'Local Network for optimg in Settings.';
const _phoneFull =
    'This iPhone is out of space. Empty Recently Deleted in Photos.';
const _leftApp =
    'The connection was lost when you left the app. Start again to continue.';

String _pending(int originals) =>
    'The copies were added, but this iPhone still has $originals originals. Tap Delete originals.';

void main() {
  late Directory temp;
  late FakePhotos photos;
  late PhoneRecord record;
  late FakePc pc;
  late FakeConnection connection;

  late List<bool> screenOn;
  late int settingsOpened;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('optimg_home_');
    IOOverrides.global = _FilesInMemory();
    photos = FakePhotos(Directory('/phone'));
    record = PhoneRecord.open(':memory:');
    pc = FakePc();
    connection = FakeConnection(pc)
      ..paired = FakeConnection.pcNamed('Living room PC');
    FlutterSecureStorage.setMockInitialValues({});
    screenOn = [];
    settingsOpened = 0;
  });

  tearDown(() {
    record.close();
    IOOverrides.global = null;
    temp.deleteSync(recursive: true);
  });

  Future<void> wait(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> waitFor(WidgetTester tester, String text) async {
    final watch = Stopwatch()..start();
    while (!tester.any(find.text(text)) &&
        watch.elapsed < const Duration(minutes: 1)) {
      await wait(tester);
    }
    expect(find.text(text), findsOneWidget);
  }

  Future<void> launch(WidgetTester tester, {bool settled = true}) async {
    await tester.pumpWidget(
      OptimgApp(
        key: UniqueKey(),
        photos: photos,
        openRecord: () async => record,
        connection: connection,
        scanner: (onScan) => TextButton(
          onPressed: () => onScan('Study PC'),
          child: const Text('Camera'),
        ),
        keepScreenOn: (on) async => screenOn.add(on),
        openSettings: () async => settingsOpened++,
      ),
    );
    if (settled) await wait(tester);
  }

  Finder button(String name) => find.widgetWithText(FilledButton, name);

  bool enabled(WidgetTester tester, String name) =>
      tester.widget<FilledButton>(button(name)).onPressed != null;

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await wait(tester);
  }

  Future<void> tapText(WidgetTester tester, String text) =>
      tap(tester, tester.any(button(text)) ? button(text) : find.text(text));

  void putPhotos(int count) {
    for (var i = 0; i < count; i++) {
      photos.put('p$i', {_photo: 'photo $i'});
    }
  }

  Future<void> backedUp(WidgetTester tester) async {
    await launch(tester);
    await tapText(tester, 'backup');
    await launch(tester);
  }

  Set<String> ids() => {for (final item in photos.items) item.photo.id};

  group('start', () {
    testWidgets(
      'shows the QR screen without a saved PC, and the home screen after a scan',
      (tester) async {
        connection.paired = null;
        await launch(tester);
        expect(button('backup'), findsNothing);
        await tapText(tester, 'Camera');
        expect(connection.scanned, ['Study PC']);
        expect(button('backup'), findsOneWidget);
        expect(button('optimg'), findsOneWidget);
        expect(find.text('PC: Study PC'), findsOneWidget);
      },
    );

    testWidgets('shows the home screen with a saved PC', (tester) async {
      await launch(tester);
      expect(enabled(tester, 'backup'), isTrue);
      expect(enabled(tester, 'optimg'), isTrue);
      expect(find.text('Camera'), findsNothing);
    });

    testWidgets('both buttons are off until the last run is checked', (
      tester,
    ) async {
      final slow = _SlowPhotos(photos.folder);
      photos = slow;
      await launch(tester);
      expect(find.text(_checkingLast), findsOneWidget);
      expect(enabled(tester, 'backup'), isFalse);
      expect(enabled(tester, 'optimg'), isFalse);
      slow.settled.complete();
      await wait(tester);
      expect(find.text(_checkingLast), findsNothing);
      expect(enabled(tester, 'backup'), isTrue);
      expect(enabled(tester, 'optimg'), isTrue);
    });

    testWidgets('asks for access to all photos and checks again on return', (
      tester,
    ) async {
      photos.fullAccess = false;
      await launch(tester);
      expect(
        find.text('optimg needs access to all your photos.'),
        findsOneWidget,
      );
      expect(enabled(tester, 'backup'), isFalse);
      expect(enabled(tester, 'optimg'), isFalse);
      await tapText(tester, 'Open Settings');
      expect(settingsOpened, 1);

      photos.fullAccess = true;
      tester.binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await wait(tester);
      expect(
        find.text('optimg needs access to all your photos.'),
        findsNothing,
      );
      expect(enabled(tester, 'backup'), isTrue);
    });

    testWidgets('reports an error during the check and leaves the buttons on', (
      tester,
    ) async {
      photos.failures['lastAdded'] = PlatformException(code: 'strange error 7');
      await launch(tester);
      expect(find.text('An unexpected error occurred.'), findsOneWidget);
      expect(find.text('strange error 7'), findsOneWidget);
      expect(enabled(tester, 'backup'), isTrue);
    });

    testWidgets('reports a record that cannot be opened and can try again', (
      tester,
    ) async {
      var broken = true;
      await tester.pumpWidget(
        OptimgApp(
          photos: photos,
          openRecord: () async =>
              broken ? throw StateError('cannot open') : record,
          connection: connection,
          scanner: (_) => const SizedBox(),
          keepScreenOn: (_) async {},
          openSettings: () async {},
        ),
      );
      await wait(tester);
      expect(find.text('An unexpected error occurred.'), findsOneWidget);
      broken = false;
      await tapText(tester, 'Try again');
      expect(enabled(tester, 'backup'), isTrue);
    });

    testWidgets(
      'opens the record only once even if the saved connection cannot be read',
      (tester) async {
        var opened = 0;
        connection.savedFailure = PlatformException(code: 'keychain error');
        await tester.pumpWidget(
          OptimgApp(
            photos: photos,
            openRecord: () async {
              opened++;
              return record;
            },
            connection: connection,
            scanner: (_) => const Text('Camera'),
            keepScreenOn: (_) async {},
            openSettings: () async {},
          ),
        );
        await wait(tester);
        expect(find.text('keychain error'), findsOneWidget);
        connection
          ..savedFailure = null
          ..savedWait = Completer();
        await tapText(tester, 'Try again');
        expect(find.text('Camera'), findsNothing);
        connection.savedWait!.complete();
        await wait(tester);
        expect(enabled(tester, 'backup'), isTrue);
        expect(opened, 1);
      },
    );
  });

  group('connection screen', () {
    for (final (error, text) in [
      (
        PairingRefused(),
        'This QR code was already used. Scan the new one on the PC.',
      ),
      (NotOurQrCode(), "This isn't a QR code from optimg."),
      (PcUnreachable(), _unreachable),
      (
        UnexpectedStatus(500),
        'An error occurred on the PC. Restart optimg there.',
      ),
    ]) {
      testWidgets('reports ${error.runtimeType} and can scan again', (
        tester,
      ) async {
        connection
          ..paired = null
          ..pairFailure = error;
        await launch(tester);
        await tapText(tester, 'Camera');
        expect(find.text(text), findsOneWidget);
        connection.pairFailure = null;
        await tapText(tester, 'Scan again');
        await tapText(tester, 'Camera');
        expect(button('backup'), findsOneWidget);
      });
    }

    testWidgets('cannot scan again or leave while connecting', (tester) async {
      await launch(tester);
      await tap(tester, find.byTooltip('Menu'));
      await tapText(tester, 'Connect another PC');
      connection.pairWait = Completer();
      await tapText(tester, 'Camera');
      expect(find.text('Camera'), findsNothing);
      expect(find.textContaining('Connecting…'), findsOneWidget);
      await tap(tester, find.byTooltip('Back'));
      expect(find.textContaining('Connecting…'), findsOneWidget);
      connection.pairWait!.complete();
      await wait(tester);
      expect(find.text('PC: Study PC'), findsOneWidget);
    });

    testWidgets('keeps the current PC if connecting another one is given up', (
      tester,
    ) async {
      await launch(tester);
      await tap(tester, find.byTooltip('Menu'));
      await tapText(tester, 'Connect another PC');
      connection.pairFailure = PairingRefused();
      await tapText(tester, 'Camera');
      await tap(tester, find.byTooltip('Back'));
      expect(find.text('PC: Living room PC'), findsOneWidget);
      expect(connection.paired?.pcName, 'Living room PC');
    });
  });

  group('[backup]', () {
    testWidgets('reports the number saved, and nothing new when tapped again', (
      tester,
    ) async {
      putPhotos(1234);
      await launch(tester);
      await tapText(tester, 'backup');
      await waitFor(tester, 'Saved 1,234 items to the PC.');
      expect(screenOn, [true, false]);
      expect(pc.closed, isTrue);

      await tapText(tester, 'backup');
      await waitFor(tester, 'Nothing new to back up.');
    });

    testWidgets('reports the number of skipped photos for each reason', (
      tester,
    ) async {
      putPhotos(4);
      photos.failures
        ..['files p0'] = PhotoUnavailable()
        ..['files p1'] = PlatformException(code: 'NSCocoaErrorDomain 640')
        ..['files p2'] = PhotoUnavailable();
      await launch(tester);
      await tapText(tester, 'backup');
      expect(find.text('Saved 1 item to the PC.'), findsOneWidget);
      expect(find.text("3 items couldn't be backed up."), findsOneWidget);
      expect(
        find.text('Changed or not downloaded from iCloud: 2'),
        findsOneWidget,
      );
      expect(find.text('Not enough space on this iPhone: 1'), findsOneWidget);
      expect(find.textContaining('Not readable on this iPhone'), findsNothing);
      expect(find.text('Nothing new to back up.'), findsNothing);
    });

    testWidgets(
      'during a run the buttons and the menu are off and the step and numbers are shown',
      (tester) async {
        putPhotos(3);
        connection.connectWait = Completer();
        await launch(tester);
        await tapText(tester, 'backup');
        expect(find.text('Looking for the PC…'), findsOneWidget);
        expect(find.text("Keep optimg open until it's done."), findsOneWidget);
        expect(enabled(tester, 'backup'), isFalse);
        expect(enabled(tester, 'optimg'), isFalse);
        expect(
          tester
              .widget<PopupMenuButton<void>>(find.byType(PopupMenuButton<void>))
              .enabled,
          isFalse,
        );
        expect(screenOn, [true]);

        pc.waits['send'] = Completer();
        connection.connectWait!.complete();
        await wait(tester);
        expect(find.text('Backing up…'), findsOneWidget);
        expect(find.text('0 / 3'), findsOneWidget);
        pc.waits.remove('send')!.complete();
        await wait(tester);
        expect(screenOn, [true, false]);
        expect(enabled(tester, 'backup'), isTrue);
      },
    );

    testWidgets('shows how much of a large file was sent until it is saved', (
      tester,
    ) async {
      photos = _LargePhotos(photos.folder);
      final slow = _SlowPc();
      connection = FakeConnection(slow)..paired = connection.paired;
      putPhotos(1);
      await launch(tester);
      await tapText(tester, 'backup');
      expect(find.text('0 / 1'), findsOneWidget);
      expect(find.text('This file: 0 MB of 7.0 GB'), findsOneWidget);
      slow.saved.complete();
      await wait(tester);
      expect(find.textContaining('This file'), findsNothing);
      expect(find.text('Saved 1 item to the PC.'), findsOneWidget);
    });

    testWidgets('shows what it is doing before the first number arrives', (
      tester,
    ) async {
      putPhotos(1);
      await launch(tester);
      await tapText(tester, 'backup');
      pc.waits['check'] = Completer();
      await tapText(tester, 'backup');
      expect(find.text('Checking photos…'), findsOneWidget);
      expect(find.textContaining(' / '), findsNothing);
      pc.waits.remove('check')!.complete();
      await wait(tester);
    });

    testWidgets('asks for access if it is lost during a run', (tester) async {
      await launch(tester);
      photos.fullAccess = false;
      await tapText(tester, 'backup');
      expect(
        find.text('optimg needs access to all your photos.'),
        findsOneWidget,
      );
      expect(enabled(tester, 'backup'), isFalse);
    });
  });

  group('when tapped again before the screen changes', () {
    Future<void> tapBoth(WidgetTester tester, Finder a, Finder b) async {
      await tester.tap(a);
      await tester.tap(b, warnIfMissed: false);
      await wait(tester);
    }

    int settled() => photos.calls.where((call) => call == 'lastAdded').length;

    for (final (first, second) in [
      ('backup', 'optimg'),
      ('optimg', 'backup'),
      ('backup', 'backup'),
      ('optimg', 'optimg'),
    ]) {
      testWidgets('[$second] after [$first] does nothing', (tester) async {
        putPhotos(2);
        await backedUp(tester);
        photos.calls.clear();
        screenOn.clear();
        connection.connectWait = Completer();
        await tapBoth(tester, button(first), button(second));
        connection.connectWait!.complete();
        await wait(tester);
        final asks = first == 'optimg';
        expect(find.byType(AlertDialog), asks ? findsOneWidget : findsNothing);
        expect(settled(), 1);
        expect(screenOn, asks ? [true] : [true, false]);
        if (!asks) return;
        await tapText(tester, 'Optimize');
        expect(find.textContaining('Optimized 2 items.'), findsOneWidget);
        expect(screenOn, [true, false]);
      });
    }

    testWidgets(
      'of a run and the QR screen, only the first one tapped starts',
      (tester) async {
        connection.connectFailure = PcNotTrusted();
        await launch(tester);
        await tapText(tester, 'backup');
        final scan = button('Scan QR code');
        connection.connectWait = Completer();
        await tapBoth(tester, button('backup'), scan);
        expect(find.text('Camera'), findsNothing);
        connection.connectWait!.complete();
        await wait(tester);

        screenOn.clear();
        await tapBoth(tester, scan, button('backup'));
        expect(find.text('Camera'), findsOneWidget);
        expect(screenOn, isEmpty);
      },
    );

    testWidgets('only one QR screen opens', (tester) async {
      connection.connectFailure = PcNotTrusted();
      await launch(tester);
      await tapText(tester, 'backup');
      final scan = button('Scan QR code');
      await tapBoth(tester, scan, scan);
      await tapText(tester, 'Camera');
      expect(find.text('PC: Study PC'), findsOneWidget);
    });

    testWidgets('tapping [Stop] twice is the same as once', (tester) async {
      connection.connectWait = Completer();
      await launch(tester);
      await tapText(tester, 'backup');
      await tapBoth(tester, find.text('Stop'), find.text('Stop'));
      expect(tester.takeException(), isNull);
      expect(find.text('Stopped.'), findsOneWidget);
      connection.connectWait!.complete();
      await wait(tester);
    });
  });

  group('[Stop]', () {
    testWidgets(
      'stops at once while looking for the PC and closes a connection found later',
      (tester) async {
        connection.connectWait = Completer();
        await launch(tester);
        await tapText(tester, 'backup');
        await tapText(tester, 'Stop');
        expect(find.text('Stopped.'), findsOneWidget);
        expect(find.text(_unreachable), findsNothing);
        expect(enabled(tester, 'backup'), isTrue);
        expect(screenOn, [true, false]);
        connection.connectWait!.complete();
        await wait(tester);
        expect(pc.closed, isTrue);
      },
    );

    testWidgets('stops at once while waiting for an answer from the PC', (
      tester,
    ) async {
      putPhotos(2);
      pc.waits['send'] = Completer();
      await launch(tester);
      await tapText(tester, 'backup');
      await tapText(tester, 'Stop');
      expect(find.text('Stopped.'), findsOneWidget);
      expect(find.text(_unreachable), findsNothing);
      expect(pc.stored, isEmpty);
    });

    testWidgets('says it is stopping if it cannot stop at once', (
      tester,
    ) async {
      putPhotos(2);
      final slow = _SlowPhotos(photos.folder)..items.addAll(photos.items);
      slow.settled.complete();
      photos = slow;
      await backedUp(tester);
      slow.adding = Completer();
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
      expect(find.text('Adding the copies…'), findsOneWidget);
      await tester.tap(find.text('Stop'));
      await tester.pump();
      expect(find.text('Stopping…'), findsOneWidget);
      expect(find.text('Stop'), findsNothing);
      slow.adding!.complete();
      await wait(tester);
      expect(find.text('Stopped.'), findsOneWidget);
      expect(ids(), containsAll(['p0', 'p1']));
      expect(button('Delete originals'), findsOneWidget);
      expect(find.text(_pending(2)), findsOneWidget);
    });

    testWidgets('stops without asking if tapped before the confirmation', (
      tester,
    ) async {
      putPhotos(1);
      final slow = _SlowPhotos(photos.folder)..items.addAll(photos.items);
      slow.settled.complete();
      photos = slow;
      await backedUp(tester);
      slow.settled = Completer();
      await tapText(tester, 'optimg');
      await tapText(tester, 'Stop');
      slow.settled.complete();
      await wait(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Stopped.'), findsOneWidget);
      expect(ids(), {'p0'});
    });
  });

  group('[optimg] $_confirmation', () {
    testWidgets('names everything, and nothing happens on cancel', (
      tester,
    ) async {
      putPhotos(1);
      photos
        ..put('v', {_video: 'video'}, isVideo: true)
        ..put('b1', {_photo: 'burst 1'}, burstId: 'b')
        ..put('b2', {_photo: 'burst 2'}, burstId: 'b');
      await backedUp(tester);
      final before = ids();
      await tapText(tester, 'optimg');
      for (final text in [
        'Optimize 1 photo and 1 video?',
        "Videos aren't made smaller, only added again to keep the order in Recents.",
        'Live Photo videos: Make smaller',
        "2 burst photos won't change.",
        'The originals will be deleted from this iPhone. The only copy will be on the PC, so make another copy.',
        "If iCloud Photos is on, they'll also be deleted from iCloud and your other Apple devices. optimg hasn't been tested with it.",
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      await tester.tapAt(const Offset(5, 5));
      await wait(tester);
      expect(find.byType(AlertDialog), findsOneWidget);

      await tapText(tester, 'Cancel');
      expect(find.byType(AlertDialog), findsNothing);
      expect(ids(), before);
      expect(enabled(tester, 'optimg'), isTrue);
      expect(find.text('Stopped.'), findsNothing);
      expect(pc.copies, isEmpty);
    });

    testWidgets('names both counts in its title', (tester) async {
      putPhotos(1849);
      for (var i = 0; i < 82; i++) {
        photos.put('v$i', {_video: 'video $i'}, isVideo: true);
      }
      for (final item in photos.items) {
        record.setBackedUp(item.photo, const []);
      }
      await launch(tester);
      await tapText(tester, 'optimg');
      expect(find.text('Optimize 1,849 photos and 82 videos?'), findsOneWidget);
    });

    testWidgets('has no line for videos and bursts if there are none', (
      tester,
    ) async {
      putPhotos(1);
      await backedUp(tester);
      await tapText(tester, 'optimg');
      expect(find.textContaining('Live Photo videos: '), findsOneWidget);
      expect(find.text('Optimize 1 photo?'), findsOneWidget);
      expect(find.textContaining('only added again'), findsNothing);
      expect(find.textContaining('burst'), findsNothing);
    });

    testWidgets('asks about videos if only videos are left', (tester) async {
      photos.put('v', {_video: 'video'}, isVideo: true);
      await backedUp(tester);
      await tapText(tester, 'optimg');
      expect(find.text('Add 1 video again?'), findsOneWidget);
      expect(find.text('Add again'), findsOneWidget);
      expect(find.textContaining('Live Photo videos: '), findsNothing);
      expect(find.textContaining('0 photos'), findsNothing);
    });

    testWidgets(
      'asks whether to optimize only some if space is short, and then says some are left',
      (tester) async {
        putPhotos(3);
        await backedUp(tester);
        photos.onCall = (call) {
          if (call == 'makeCopy p1') photos.free = _gb ~/ 2;
        };
        await tapText(tester, 'optimg');
        await tapText(tester, 'Optimize');
        expect(
          find.text(
            'This iPhone only has space for 2 of 3 photos. Optimize now?',
          ),
          findsOneWidget,
        );
        photos.onCall = null;
        await tapText(tester, 'Optimize');
        expect(find.textContaining('Optimized 2 items.'), findsOneWidget);
        expect(find.text(_again), findsOneWidget);
      },
    );

    testWidgets(
      'asks whether to optimize only the photos if there is no space for the videos',
      (tester) async {
        putPhotos(1);
        photos.put('v', {_video: 'video' * 1000}, isVideo: true);
        await backedUp(tester);
        photos.free = _gb + 1000;
        await tapText(tester, 'optimg');
        await tapText(tester, 'Optimize');
        expect(
          find.text(
            "Optimize only the photos? There's no space to add the videos again, "
            "so they'll move ahead of the photos in Recents.",
          ),
          findsOneWidget,
        );
        await tapText(tester, 'Cancel');
        expect(ids(), {'p0', 'v'});
      },
    );
  });

  group('Live Photo videos', () {
    testWidgets(
      'are made smaller at first, and the choice survives a restart',
      (tester) async {
        putPhotos(1);
        await launch(tester);
        LiveVideo chosen() => tester
            .widget<RadioGroup<LiveVideo>>(find.byType(RadioGroup<LiveVideo>))
            .groupValue!;
        expect(chosen(), LiveVideo.shrink);
        await tapText(tester, 'Keep as is');
        expect(chosen(), LiveVideo.keep);
        await tapText(tester, 'Remove');
        await launch(tester);
        expect(chosen(), LiveVideo.drop);

        await tapText(tester, 'backup');
        await tapText(tester, 'optimg');
        expect(find.text('Live Photo videos: Remove'), findsOneWidget);
      },
    );

    testWidgets('are treated as chosen', (tester) async {
      photos.put('live', {_photo: 'photo', _video: 'video'});
      await backedUp(tester);
      await tapText(tester, 'Remove');
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
      expect(photos.items.single.files.keys, [_photo]);
    });
  });

  group('result of [optimg]', () {
    testWidgets('reports how many were replaced and how many kept their size', (
      tester,
    ) async {
      putPhotos(3);
      photos.unshrinkable.add('p0');
      await backedUp(tester);
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
      expect(
        find.text(
          'Optimized 2 items. Empty Recently Deleted in Photos to free up the '
          'space. Check it first: other photos you deleted are in there too.',
        ),
        findsOneWidget,
      );
      expect(find.text('1 item stayed the same size.'), findsOneWidget);
      expect(find.text(_again), findsNothing);
      expect(screenOn.last, isFalse);
    });

    testWidgets(
      'reports unconfirmed and failed items separately and does not say to tap again after a failure',
      (tester) async {
        putPhotos(3);
        await backedUp(tester);
        pc.stored.remove(record.hashesOf('p0').single);
        photos.failures['makeCopy p1'] = PlatformException(
          code: 'cannot shrink',
        );
        await tapText(tester, 'optimg');
        await tapText(tester, 'Optimize');
        expect(find.textContaining('Optimized 1 item.'), findsOneWidget);
        expect(
          find.text(
            "The PC doesn't have a good copy of 1 item, so it wasn't replaced. Tap backup to save it again.",
          ),
          findsOneWidget,
        );
        expect(find.text("1 item couldn't be optimized."), findsOneWidget);
        expect(find.text(_again), findsNothing);
      },
    );

    testWidgets(
      'reports the result even if the rest cannot be counted afterwards',
      (tester) async {
        putPhotos(1);
        await backedUp(tester);
        photos.onCall = (call) {
          if (call.startsWith('delete')) {
            photos.failures['list'] = PlatformException(code: 'cannot read');
          }
        };
        await tapText(tester, 'optimg');
        await tapText(tester, 'Optimize');
        expect(find.textContaining('Optimized 1 item.'), findsOneWidget);
        expect(find.text('An unexpected error occurred.'), findsNothing);
      },
    );

    testWidgets('says so without asking if there is nothing to optimize', (
      tester,
    ) async {
      await launch(tester);
      await tapText(tester, 'optimg');
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        find.text('Nothing to optimize. For new photos, tap backup first.'),
        findsOneWidget,
      );
    });

    testWidgets('says to empty Recently Deleted if less than 1 GB is free', (
      tester,
    ) async {
      putPhotos(1);
      await backedUp(tester);
      photos.free = _gb - 1;
      await tapText(tester, 'optimg');
      expect(
        find.text(
          'This iPhone has less than 1 GB free. Empty Recently Deleted in Photos.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('shows a different text for each step', (tester) async {
      putPhotos(2);
      final slow = _SlowPhotos(photos.folder)..items.addAll(photos.items);
      slow.settled.complete();
      photos = slow;
      await backedUp(tester);
      pc.waits['verify'] = Completer();
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
      expect(find.text('Making smaller copies…'), findsOneWidget);
      expect(find.text('0 / 2'), findsOneWidget);

      slow.adding = Completer();
      pc.waits.remove('verify')!.complete();
      await wait(tester);
      expect(find.text('Adding the copies…'), findsOneWidget);
      expect(find.textContaining(' / '), findsNothing);

      pc.waits['check'] = Completer();
      slow.adding!.complete();
      await wait(tester);
      expect(find.text('Deleting the originals…'), findsOneWidget);
      pc.waits.remove('check')!.complete();
      await wait(tester);
      expect(find.textContaining('Optimized 2 items.'), findsOneWidget);
    });
  });

  group('[Delete originals]', () {
    Future<void> refused(WidgetTester tester) async {
      await backedUp(tester);
      photos.refusesDeletion = true;
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
    }

    testWidgets(
      "is offered after refusing in iOS's dialog, also after a restart",
      (tester) async {
        putPhotos(2);
        await refused(tester);
        expect(find.text(_pending(2)), findsOneWidget);
        expect(button('optimg'), findsNothing);
        await launch(tester);
        expect(button('Delete originals'), findsOneWidget);
        expect(button('optimg'), findsNothing);

        photos.refusesDeletion = false;
        pc.waits['verify'] = Completer();
        await tapText(tester, 'Delete originals');
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('Checking the originals on the PC…'), findsOneWidget);
        expect(find.text('0 / 2'), findsOneWidget);
        pc.waits.remove('verify')!.complete();
        await wait(tester);
        expect(find.textContaining('Optimized 2 items.'), findsOneWidget);
        expect(find.text(_again), findsNothing);
        expect(button('optimg'), findsOneWidget);
      },
    );

    testWidgets(
      'says to tap [optimg] again if there are more photos to optimize',
      (tester) async {
        putPhotos(1);
        await refused(tester);
        photos
          ..refusesDeletion = false
          ..put('new', {_photo: 'new'});
        await tapText(tester, 'backup');
        await tapText(tester, 'Delete originals');
        expect(find.textContaining('Optimized 1 item.'), findsOneWidget);
        expect(find.text(_again), findsOneWidget);
      },
    );

    testWidgets('does not add up refused and failed items', (tester) async {
      putPhotos(3);
      await backedUp(tester);
      photos
        ..refusesDeletion = true
        ..failures['makeCopy p0'] = PlatformException(code: 'cannot shrink');
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
      expect(find.textContaining('still has 2 originals'), findsOneWidget);
      expect(find.text("1 item couldn't be optimized."), findsOneWidget);
    });
  });

  group('errors', () {
    for (final (error, text) in [
      (PcUnreachable(), _unreachable),
      (
        PcNotTrusted(),
        "This iPhone and the PC don't recognize each other. Scan the QR code on the PC.",
      ),
      (
        PcStoreMissing(),
        "The PC can't find the storage folder. If it's on an external disk, connect the disk.",
      ),
      (DiskFull(), 'The disk with the storage folder is full.'),
      (
        UnexpectedStatus(500),
        'An error occurred on the PC. Restart optimg there.',
      ),
      (const FormatException(), 'An unexpected error occurred.'),
    ]) {
      testWidgets('${error.runtimeType}', (tester) async {
        connection.connectFailure = error;
        await launch(tester);
        await tapText(tester, 'backup');
        expect(find.text(text), findsOneWidget);
        expect(enabled(tester, 'backup'), isTrue);
        expect(screenOn, [true, false]);
      });
    }

    testWidgets('an unexpected error has its code below', (tester) async {
      putPhotos(1);
      await launch(tester);
      photos.failures['list'] = PlatformException(
        code: 'PHPhotosErrorDomain -1',
      );
      await tapText(tester, 'backup');
      expect(find.text('PHPhotosErrorDomain -1'), findsOneWidget);
    });

    for (final (name, error) in [
      for (final code in [
        'PHPhotosErrorDomain 3305',
        'NSCocoaErrorDomain 640',
        'NSPOSIXErrorDomain 28',
      ])
        (code, PlatformException(code: code)),
      ('SQLite 13', SqliteException(extendedResultCode: 13, message: 'full')),
    ]) {
      testWidgets(
        'says to empty Recently Deleted if the phone is full: $name',
        (tester) async {
          await launch(tester);
          photos.failures['list'] = error;
          await tapText(tester, 'backup');
          expect(find.text(_phoneFull), findsOneWidget);
          expect(find.text(name), findsNothing);
        },
      );
    }

    testWidgets(
      'says the originals are left if the PC disconnects after adding the copies',
      (tester) async {
        putPhotos(2);
        await backedUp(tester);
        photos.onCall = (call) {
          if (call.startsWith('add')) pc.close();
        };
        await tapText(tester, 'optimg');
        await tapText(tester, 'Optimize');
        expect(find.text(_unreachable), findsOneWidget);
        expect(find.text(_pending(2)), findsOneWidget);
        expect(button('Delete originals'), findsOneWidget);
      },
    );

    testWidgets(
      'says the originals are left after any other error once the copies are added',
      (tester) async {
        putPhotos(2);
        await backedUp(tester);
        photos.onCall = (call) {
          if (call.startsWith('delete')) {
            throw PlatformException(code: 'PHPhotosErrorDomain -1');
          }
        };
        await tapText(tester, 'optimg');
        await tapText(tester, 'Optimize');
        expect(find.text('An unexpected error occurred.'), findsOneWidget);
        expect(find.text('PHPhotosErrorDomain -1'), findsOneWidget);
        expect(find.text(_pending(2)), findsOneWidget);
      },
    );

    group(
      'the run ends and the buttons work even if the record becomes unreadable',
      () {
        late String path;

        setUp(() {
          record.close();
          path = '${temp.path}/record.db';
          record = PhoneRecord.open(path);
        });

        void breakRecord() => sqlite3.open(path)
          ..execute('ALTER TABLE photo RENAME TO away')
          ..close();

        void repairRecord() => sqlite3.open(path)
          ..execute('ALTER TABLE away RENAME TO photo')
          ..close();

        void expectEnded(WidgetTester tester, String text) {
          expect(tester.takeException(), isNull);
          expect(find.text(text), findsOneWidget);
          expect(find.text('Stop'), findsNothing);
          expect(enabled(tester, 'backup'), isTrue);
          expect(screenOn, [true, false]);
        }

        for (final (error, text) in [
          (PcUnreachable(), _unreachable),
          (PlatformException(code: 'strange error 7'), 'strange error 7'),
        ]) {
          testWidgets('${error.runtimeType}', (tester) async {
            putPhotos(1);
            await launch(tester);
            photos.onCall = (call) {
              if (call != 'list') return;
              breakRecord();
              throw error;
            };
            await tapText(tester, 'backup');
            expectEnded(tester, text);
            expect(enabled(tester, 'optimg'), isTrue);

            photos.onCall = null;
            repairRecord();
            await tapText(tester, 'backup');
            expect(find.text('Saved 1 item to the PC.'), findsOneWidget);
          });
        }

        testWidgets(
          'the originals left are still deleted with [Delete originals]',
          (tester) async {
            putPhotos(2);
            await backedUp(tester);
            photos.refusesDeletion = true;
            await tapText(tester, 'optimg');
            await tapText(tester, 'Optimize');
            photos
              ..refusesDeletion = false
              ..onCall = (call) {
                if (!call.startsWith('delete')) return;
                breakRecord();
                throw PlatformException(code: 'strange error 7');
              };
            screenOn.clear();
            await tapText(tester, 'Delete originals');
            expectEnded(tester, 'strange error 7');
            expect(enabled(tester, 'Delete originals'), isTrue);

            photos.onCall = null;
            repairRecord();
            await tapText(tester, 'Delete originals');
            expect(find.textContaining('Optimized 2 items.'), findsOneWidget);
            expect(ids().intersection({'p0', 'p1'}), isEmpty);
          },
        );
      },
    );

    testWidgets('a file that changed while being sent is not on the PC', (
      tester,
    ) async {
      putPhotos(1);
      pc.failures['send'] = HashMismatch();
      await launch(tester);
      await tapText(tester, 'backup');
      expect(find.text('Changed while being sent: 1'), findsOneWidget);
    });

    testWidgets(
      'opens the QR screen right there if the PC does not know the phone',
      (tester) async {
        connection.connectFailure = PcNotTrusted();
        await launch(tester);
        await tapText(tester, 'backup');
        await tapText(tester, 'Scan QR code');
        await tapText(tester, 'Camera');
        expect(find.text('PC: Study PC'), findsOneWidget);
        expect(find.textContaining('recognize each other'), findsNothing);
      },
    );
  });

  group('when the app is left during a run', () {
    void go(WidgetTester tester, List<AppLifecycleState> states) =>
        states.forEach(tester.binding.handleAppLifecycleStateChanged);

    const away = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    const back = [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ];

    Future<void> sending(WidgetTester tester) async {
      putPhotos(2);
      pc.waits['send'] = Completer();
      await launch(tester);
      await tapText(tester, 'backup');
    }

    testWidgets('does not blame the PC for the lost connection', (
      tester,
    ) async {
      await sending(tester);
      go(tester, [...away, ...back]);
      pc.close();
      await waitFor(tester, _leftApp);
      expect(find.text(_unreachable), findsNothing);

      await tapText(tester, 'backup');
      pc.close();
      await waitFor(tester, _unreachable);
    });

    testWidgets('also says the originals are left if the copies were added', (
      tester,
    ) async {
      putPhotos(2);
      await backedUp(tester);
      photos.onCall = (call) {
        if (!call.startsWith('add')) return;
        go(tester, [...away, ...back]);
        pc.close();
      };
      await tapText(tester, 'optimg');
      await tapText(tester, 'Optimize');
      expect(find.text(_leftApp), findsOneWidget);
      expect(find.text(_pending(2)), findsOneWidget);
    });

    testWidgets('[Stop] is still a stop', (tester) async {
      await sending(tester);
      go(tester, [...away, ...back]);
      await tapText(tester, 'Stop');
      expect(find.text('Stopped.'), findsOneWidget);
      expect(find.text(_leftApp), findsNothing);
    });

    testWidgets('an app that was only covered was not left', (tester) async {
      await sending(tester);
      go(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
      pc.close();
      await waitFor(tester, _unreachable);
    });
  });

  group('on Android', () {
    setUp(() => isAndroid = true);
    tearDown(() => isAndroid = false);

    testWidgets('there is only [backup]', (tester) async {
      putPhotos(2);
      await launch(tester);
      expect(button('optimg'), findsNothing);
      expect(find.text('Live Photo videos'), findsNothing);
      await tapText(tester, 'backup');
      expect(find.text('Saved 2 items to the PC.'), findsOneWidget);
    });

    testWidgets(
      'the privacy policy opens from the menu and before a PC is connected',
      (tester) async {
        final calls = <String>[];
        const channel = MethodChannel('optimg/photos');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            calls.add(call.method);
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        await launch(tester);
        await tap(tester, find.byTooltip('Menu'));
        await tapText(tester, 'Privacy policy');
        expect(calls, ['openPrivacyPolicy']);

        connection.paired = null;
        await launch(tester);
        await tapText(tester, 'Privacy policy');
        expect(calls, ['openPrivacyPolicy', 'openPrivacyPolicy']);
      },
    );

    testWidgets('no text on the screens names an iPhone or its settings', (
      tester,
    ) async {
      final iPhoneOnly = find.textContaining(
        RegExp('iPhone|iCloud|Local Network|Recently Deleted|Live Photo'),
      );
      photos.fullAccess = false;
      await launch(tester);
      expect(
        find.text('optimg needs access to all your photos and videos.'),
        findsOneWidget,
      );
      expect(iPhoneOnly, findsNothing);

      photos.fullAccess = true;
      putPhotos(3);
      photos.failures
        ..['files p0'] = PhotoUnavailable()
        ..['files p1'] = PlatformException(code: 'ENOSPC')
        ..['files p2'] = PlatformException(code: 'IOException');
      await launch(tester);
      await tapText(tester, 'backup');
      expect(find.text('Changed or deleted: 1'), findsOneWidget);
      expect(find.text('Not enough space on this phone: 1'), findsOneWidget);
      expect(find.text('Not readable on this phone: 1'), findsOneWidget);
      expect(iPhoneOnly, findsNothing);

      connection
        ..paired = null
        ..pairWait = Completer();
      await launch(tester);
      await tapText(tester, 'Camera');
      expect(find.text('Connecting…'), findsOneWidget);
      connection.pairWait!.complete();
      await wait(tester);
    });

    test('errors have texts for this phone', () {
      List<String> lines(Object error) => errorMessage(error).lines;
      expect(lines(PcUnreachable()), [
        "Can't find the PC. Open optimg there and use the same Wi-Fi.",
      ]);
      expect(lines(PcNotTrusted()), [
        "This phone and the PC don't recognize each other. Scan the QR code on "
            'the PC.',
      ]);
      for (final code in ['ENOSPC', 'SQLite 13']) {
        final error = code == 'ENOSPC'
            ? PlatformException(code: code)
            : SqliteException(extendedResultCode: 13, message: 'full');
        expect(lines(error), [
          'This phone is out of space. Free up some space.',
        ]);
      }
    });
  });

  testWidgets("Flutter's own names are English in any language of the phone", (
    tester,
  ) async {
    tester.platformDispatcher.localesTestValue = const [Locale('ko', 'KR')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await launch(tester);
    final context = tester.element(button('backup'));
    expect(Localizations.localeOf(context), const Locale('en', 'US'));
    expect(MaterialLocalizations.of(context).alertDialogLabel, 'Alert');
  });

  test('counts of one and of several read right', () {
    List<String> lines(int n) =>
        replacedMessage(Replaced(notVerified: n), left: 0).lines;
    expect(lines(1), [
      "The PC doesn't have a good copy of 1 item, so it wasn't replaced. Tap backup to save it again.",
    ]);
    expect(lines(2), [
      "The PC doesn't have a good copy of 2 items, so they weren't replaced. Tap backup to save them again.",
    ]);
  });

  test('only large files have their own progress', () {
    expect(fileProgress(50000000, 99999999), isNull);
    expect(fileProgress(0, 100000000), 'This file: 0 MB of 100 MB');
    expect(fileProgress(999999999, 7010000000), 'This file: 999 MB of 7.0 GB');
    expect(fileProgress(3290000000, 7010000000), 'This file: 3.2 GB of 7.0 GB');
  });

  test('ignores barcodes that are not QR codes', () {
    const product = Barcode(format: BarcodeFormat.ean13, rawValue: '880');
    const qr = Barcode(format: BarcodeFormat.qrCode, rawValue: 'optimg');
    expect(qrText(const BarcodeCapture(barcodes: [product])), isNull);
    expect(qrText(const BarcodeCapture(barcodes: [product, qr])), 'optimg');
  });

  testWidgets('nothing overflows with the largest text on a small screen', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1125, 2436)
      ..devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = 3.1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    putPhotos(1);
    photos
      ..put('v', {_video: 'video'}, isVideo: true)
      ..put('b', {_photo: 'burst'}, burstId: 'b');
    await launch(tester);
    connection.connectWait = Completer();
    await tapText(tester, 'backup');
    connection.connectWait!.complete();
    await wait(tester);
    await tapText(tester, 'optimg');
    await tapText(tester, 'Optimize');
    await tap(tester, find.byTooltip('Menu'));
    await tapText(tester, 'Connect another PC');
    connection.pairFailure = PcUnreachable();
    await tapText(tester, 'Camera');
    expect(find.text('Scan again'), findsOneWidget);
  });
}

base class _FilesInMemory extends IOOverrides {
  final _files = MemoryFileSystem();

  @override
  File createFile(String path) => _files.file(path);

  @override
  Directory createDirectory(String path) => _files.directory(path);
}

class _LargePhotos extends FakePhotos {
  _LargePhotos(super.folder);

  @override
  Future<ExportedFile> export(String id, PhotoFileKind kind) async {
    final file = await super.export(id, kind);
    return ExportedFile(path: file.path, sha256: file.sha256, size: 7010000000);
  }
}

class _SlowPc extends FakePc {
  final saved = Completer<void>();

  @override
  Future<void> send(FileInfo info, Stream<List<int>> Function() open) async {
    await open().drain<void>();
    await saved.future;
    await super.send(info, open);
  }
}

class _SlowPhotos extends FakePhotos {
  _SlowPhotos(super.folder);

  Completer<void> settled = Completer();
  Completer<void>? adding;

  @override
  Future<Map<String, String>> lastAdded() async {
    await settled.future;
    return super.lastAdded();
  }

  @override
  Future<Map<String, String>> add(
    List<PhonePhoto> photos,
    Map<String, PhotoCopy> copies,
  ) async {
    await adding?.future;
    return super.add(photos, copies);
  }
}

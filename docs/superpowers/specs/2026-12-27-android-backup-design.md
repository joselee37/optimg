# Android: back up originals

## Goal

The app runs on Android 11 or later and saves the originals of all photos and videos to the present PC program. The first
phone it is meant for is a Galaxy S26. It is tried there only after everything passes on the emulator.

Success means:

- The file on the PC has the same bytes as the file on the phone, including the GPS position and the video inside a motion
  photo.
- A photo that was edited after its backup is sent again.
- Without access to all photos and videos, or without access to their locations, no backup starts.

## Not included

- Smaller copies and the deletion of originals. The app only reads the photo library on Android. Both need a design of their
  own, after the backup has been tried on a real phone.
- Google Play. The app is built and installed from a computer, like the iPhone app.
- Changes to the PC program, to the protocol, or to what the iPhone app does.

## Reading the photo library

The Kotlin code answers the calls of the channel `optimg/photos`, which the Dart code already uses on the iPhone. The package
`photo_manager` was looked at and not chosen: on Android 11 and later its `originFile` returns a path without asking for the
original, `getOriginBytes` holds a whole file in memory, and it only gives the modification time in seconds.

| Call | Answer on Android |
| --- | --- |
| `requestFullAccess` | `true` only if every permission below is granted |
| `list` | Every photo and video in MediaStore, on all volumes. MediaStore leaves out unfinished files and the trash |
| `files` | Always one file. A motion photo is one file, and so is each photo of a burst |
| `export` | Copies the original to a temporary file and calculates its hash meanwhile |
| `lastAdded` | Empty, because the app never adds anything |
| `appFolder`, `openSettings`, `testQr` | The same as on the iPhone |
| All others | Not implemented |

**Original bytes.** `export` asks for the file with `MediaStore.setRequireOriginal`, and from Android 12 also with
`EXTRA_ACCEPT_ORIGINAL_MEDIA_FORMAT`, so that Android neither removes the position nor converts a video. If Android can't give
the original, the photo is skipped and counted. A changed file is never saved as an original.

**Noticing changes.** `DATE_MODIFIED` counts seconds and can be set by other apps. So `modifiedAt` carries
`GENERATION_MODIFIED`, a number that MediaStore raises with every change. It is read in `list`, before the export: a photo that
changes meanwhile is looked at again next time.

MediaStore itself only looks at a file's size and its time in seconds. It misses a change that keeps both, for example two edits
within one second that give files of the same size. That is acceptable while nothing is deleted. Before originals may be
deleted on Android, their files have to be read and compared again.

**Ids.** MediaStore can start over, and then its ids and generations may belong to other photos. So an id is
`<volume>/<version of the volume>/<number>`. After a new start every photo has a new id and is read again. Files that the PC
already has aren't sent again.

## Permissions

- Android 13 and later: `READ_MEDIA_IMAGES`, `READ_MEDIA_VIDEO` and `ACCESS_MEDIA_LOCATION`.
- Android 11 and 12: `READ_EXTERNAL_STORAGE` and `ACCESS_MEDIA_LOCATION`.
- From Android 14 the user can choose only some photos. `READ_MEDIA_VISUAL_USER_SELECTED` is declared so that this choice can
  be recognized, and it counts as no access.
- The app asks once each time it is started. Asking pauses and resumes the app even if Android shows nothing, and the app checks
  the access whenever it is resumed, so asking every time would never end.

The app targets Android 16 (API 36). From API 37 on, finding the PC needs `ACCESS_LOCAL_NETWORK`.

## The app's own data

The record of the backed-up photos is kept in `noBackupFilesDir`, and Android's backup and the transfer to another phone are
turned off for the whole app. On a second phone the PC would take both for one, and the record would describe other photos.

## Screens

On Android the home screen has only [backup], and the texts say "phone" instead of "iPhone". Steps that exist only on an iPhone
aren't mentioned. The iPhone's screens don't change.

## Tests

1. `flutter test`: the Android home screen and texts.
2. `mise run test-android` borrows an emulator with `emu`, whose photo library is empty, and runs
   - the Kotlin tests: the position in a photo and a video, a motion photo, edits, the trash, unfinished files, ids, a large
     video, missing and partial access. The test photos are put there with the shell, because Android gives an app the
     original bytes of its own files in any case.
   - the whole app against the Python program: connect, back up, compare the hashes on both sides, back up again, edit, back up.
     The emulator can't see the PC on the network, so the test announces the PC inside the emulator and passes the connection
     on.

Only the Galaxy S26 can show: files of Samsung's camera, finding the PC on real Wi-Fi, and scanning the QR code.

## Order of work

1. Add the Android project → `flutter build apk --debug` works.
2. Write the Kotlin tests and the Kotlin code → the tests pass on the emulator.
3. Change the screens and texts → `mise run test` passes, with the iPhone's tests unchanged.
4. Write the test of the whole app → `mise run test-android` passes.
5. Update `README.md`, `CLAUDE.md` and `docs/design.md` → `mise run lint` and `mise run test` pass.
